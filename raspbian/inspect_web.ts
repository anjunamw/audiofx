import { chromium } from "playwright";
import { mkdir } from "node:fs/promises";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import process from "node:process";
import { z } from "zod";

const root = dirname(fileURLToPath(import.meta.url));
const baseURL = process.env.AUDIOFX_URL;
if (baseURL === undefined) throw new Error("AUDIOFX_URL is required");
const artifacts = join(root, ".work", "browser");
await mkdir(artifacts, { recursive: true });
const browser = await chromium.launchPersistentContext(join(artifacts, "profile"), { channel: "chrome", headless: true, viewport: { width: 1440, height: 1000 }, downloadsPath: artifacts, tracesDir: artifacts });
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
    if (!initial.routing.output.includes("vc4hdmi0")) throw new Error("Rate verification requires the deployed HDMI 0 route");
    const applied = page.waitForResponse(response => response.url().endsWith("/api/import"));
    await page.getByRole("button", { name: "Apply draft", exact: true }).click();
    if (!(await applied).ok()) throw new Error("The original TOML did not reload");
    await page.getByRole("button", { name: "Audio I/O", exact: true }).click();
    const rate = page.getByRole("spinbutton", { name: "Sample Rate", exact: true });
    const nativeRate = Math.min(initial.config.device.sample_rate, 192000);
    if (Number(await rate.inputValue()) !== nativeRate) throw new Error("Native sample rate was not capped");
    const stopped = page.waitForResponse(response => response.url().endsWith("/api/stop"));
    await page.getByRole("button", { name: "Stop", exact: true }).click();
    if (!(await stopped).ok()) throw new Error("Audio did not stop for route verification");
    try {
        const routed = page.waitForResponse(response => response.url().endsWith("/api/routing"));
        await page.getByRole("button", { name: "USB return output", exact: true }).click();
        if (!(await routed).ok()) throw new Error("The external output route failed");
        await page.waitForFunction(expected => document.querySelector<HTMLInputElement>('input[aria-label="Sample Rate"]')?.value === String(expected), initial.config.device.sample_rate);
    } finally {
        const restored = page.waitForResponse(response => response.url().endsWith("/api/routing"));
        await page.getByRole("button", { name: "HDMI 0 output", exact: true }).click();
        if (!(await restored).ok()) throw new Error("The HDMI route did not restore");
        await page.waitForFunction(expected => document.querySelector<HTMLInputElement>('input[aria-label="Sample Rate"]')?.value === String(expected), nativeRate);
        const started = page.waitForResponse(response => response.url().endsWith("/api/start"));
        await page.getByRole("button", { name: "Start", exact: true }).click();
        if (!(await started).ok()) throw new Error("Audio did not restart");
    }
    await page.getByRole("button", { name: "Levels", exact: true }).click();
    await page.getByRole("heading", { name: "Levels", exact: true }).waitFor();
    await page.screenshot({ path: join(artifacts, "levels.png"), fullPage: true });
    const exported = await page.request.get(new URL("api/export", baseURL).href);
    if (!exported.ok() || await exported.text() !== initial.source) throw new Error("Routing changed the portable TOML");
    const notice = await page.locator("#notice").innerText();
    if (errors.length > 0 || notice.length > 0) throw new Error(JSON.stringify({ errors, notice }));
    process.stdout.write(JSON.stringify({ url: baseURL, pages: 7, requestedRate: initial.config.device.sample_rate, nativeRate, externalRate: initial.config.device.sample_rate, portableTomlPreserved: true, javascriptErrors: errors, screenshot: join(artifacts, "levels.png") }) + "\n");
} finally {
    await browser.close();
}
