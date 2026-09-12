import { chromium } from "playwright";
import { mkdir } from "node:fs/promises";
import { join } from "node:path";
import process from "node:process";
import { z } from "zod";

const raspbianRoot = process.env.RASPBIAN_ROOT;
if (raspbianRoot === undefined) throw new Error("RASPBIAN_ROOT is required");
const baseURL = process.env.AUDIOFX_URL;
if (baseURL === undefined) throw new Error("AUDIOFX_URL is required");
const expectedNativeLimit = z.coerce.number().positive().parse(process.env.AUDIOFX_NATIVE_RATE_LIMIT ?? "192000");
const artifacts = join(raspbianRoot, ".work", "reports", "browser", new URL(baseURL).hostname);
await mkdir(artifacts, { recursive: true });
const browser = await chromium.launchPersistentContext(join(artifacts, "profile"), { headless: true, viewport: { width: 1440, height: 1000 }, downloadsPath: artifacts, tracesDir: artifacts });
try {
    const page = browser.pages()[0] ?? await browser.newPage();
    const errors: string[] = [];
    page.on("pageerror", error => errors.push(error.message));
    await page.goto(baseURL, { waitUntil: "domcontentloaded" });
    await page.getByRole("heading", { name: "Levels", exact: true }).waitFor();
    await page.screenshot({ path: join(artifacts, "levels.png"), fullPage: true });
    for (const name of ["Audio I/O", "Parametric EQ", "Processing Order", "Sidechains", "Appearance", "Configuration"]) {
        await page.getByRole("button", { name, exact: true }).click();
        await page.getByRole("heading", { name, exact: true }).waitFor();
    }
    const configResponse = await page.request.get(new URL("api/config", baseURL).href);
    if (!configResponse.ok()) throw new Error(`Configuration request failed: ${configResponse.status()}`);
    const initial = z.object({ source: z.string(), config: z.object({ device: z.object({ sample_rate: z.number() }) }), routing: z.object({ input: z.string(), output: z.string() }) }).parse(await configResponse.json());
    if (!/^plughw:CARD=(vc4hdmi[01]?|Headphones|bcm2835Headphones),DEV=0$/.test(initial.routing.output)) throw new Error("Rate verification requires a native output route");
    const initialState = await page.request.get(new URL("api/state", baseURL).href);
    if (!initialState.ok()) throw new Error(`Runtime request failed: ${initialState.status()}`);
    const wasRunning = z.object({ running: z.boolean() }).parse(await initialState.json()).running;
    const applied = page.waitForResponse(response => response.url().endsWith("/api/import"));
    await page.getByRole("button", { name: "Apply draft", exact: true }).click();
    if (!(await applied).ok()) throw new Error("The original TOML did not reload");
    await page.getByRole("button", { name: "Audio I/O", exact: true }).click();
    const rate = page.getByRole("spinbutton", { name: "Sample Rate", exact: true });
    const nativeRate = Math.min(initial.config.device.sample_rate, expectedNativeLimit);
    if (Number(await rate.inputValue()) !== nativeRate) throw new Error("Native sample rate was not capped");
    const stopped = page.waitForResponse(response => response.url().endsWith("/api/stop"));
    await page.getByRole("button", { name: "Stop", exact: true }).click();
    if (!(await stopped).ok()) throw new Error("Audio did not stop for route verification");
    let externalRate: number | null = null;
    try {
        const external = page.getByRole("button", { name: "USB return output", exact: true });
        if (await external.count() > 0) {
            const routed = page.waitForResponse(response => response.url().endsWith("/api/routing"));
            await external.click();
            if (!(await routed).ok()) throw new Error("The external output route failed");
            await page.waitForFunction(expected => document.querySelector<HTMLInputElement>('input[aria-label="Sample Rate"]')?.value === String(expected), initial.config.device.sample_rate);
            externalRate = Number(await rate.inputValue());
        }
    } finally {
        await page.getByRole("textbox", { name: "ALSA input", exact: true }).fill(initial.routing.input);
        await page.getByRole("textbox", { name: "ALSA output", exact: true }).fill(initial.routing.output);
        const restored = page.waitForResponse(response => response.url().endsWith("/api/routing"));
        await page.getByRole("button", { name: "Apply routing", exact: true }).click();
        if (!(await restored).ok()) throw new Error("The original route did not restore");
        await page.waitForFunction(expected => document.querySelector<HTMLInputElement>('input[aria-label="Sample Rate"]')?.value === String(expected), nativeRate);
        if (wasRunning) {
            const started = page.waitForResponse(response => response.url().endsWith("/api/start"));
            await page.getByRole("button", { name: "Start", exact: true }).click();
            if (!(await started).ok()) throw new Error("Audio did not restart");
        }
    }
    await page.getByRole("button", { name: "Levels", exact: true }).click();
    await page.getByRole("heading", { name: "Levels", exact: true }).waitFor();
    await page.waitForFunction(running => {
        const status = document.querySelector("#runtime-status")?.textContent ?? "";
        return running ? status.startsWith("Running") || status.startsWith("Monitoring") : status.startsWith("Stopped");
    }, wasRunning);
    await page.screenshot({ path: join(artifacts, "levels.png"), fullPage: true });
    const exported = await page.request.get(new URL("api/export", baseURL).href);
    if (!exported.ok() || await exported.text() !== initial.source) throw new Error("Routing changed the portable TOML");
    const notice = await page.locator("#notice").innerText();
    if (errors.length > 0 || notice.length > 0) throw new Error(JSON.stringify({ errors, notice }));
    process.stdout.write(JSON.stringify({ url: baseURL, pages: 7, requestedRate: initial.config.device.sample_rate, nativeRate, externalRate, portableTomlPreserved: true, javascriptErrors: errors, screenshot: join(artifacts, "levels.png") }) + "\n");
} finally {
    await browser.close();
}
