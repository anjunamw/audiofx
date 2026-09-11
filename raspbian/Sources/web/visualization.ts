type Frame = readonly [number, number];
type Settings = Readonly<Record<string, unknown>>;
interface Signal { sample_rate: number; before: readonly Frame[]; after: readonly Frame[] }
interface SpectrumHistory { levels: number[]; peaks: number[] }
const histories = new WeakMap<HTMLCanvasElement, SpectrumHistory>();
const holds = new Map<string, { values: number[]; until: number[]; previous: number }>();

function number(settings: Settings, key: string, fallback: number, minimum: number, maximum: number): number {
    const value = settings[key];
    return typeof value === "number" && Number.isFinite(value) ? Math.min(maximum, Math.max(minimum, value)) : fallback;
}

function color(settings: Settings, key: string, fallback: string): string {
    const value = settings[key];
    return typeof value === "string" && /^#[\da-f]{6}$/i.test(value) ? value : fallback;
}

function shade(value: string, factor: number): string {
    return `#${[1, 3, 5].map(offset => Math.round(Number.parseInt(value.slice(offset, offset + 2), 16) * factor).toString(16).padStart(2, "0")).join("")}`;
}

export function applyAppearance(settings: Settings): void {
    const style = document.documentElement.style;
    const charcoal = color(settings, "accent_charcoal", "#263238");
    style.setProperty("--bg", shade(charcoal, 0.35));
    style.setProperty("--panel", shade(charcoal, 0.55));
    style.setProperty("--text", color(settings, "accent_off_white", "#e6edf5"));
    style.setProperty("--accent", color(settings, "accent_teal", "#3be0bd"));
    style.setProperty("--hot", color(settings, "accent_coral", "#ff745f"));
    style.setProperty("--meter-gradient", `linear-gradient(90deg,${color(settings, "multiband_meter_low", "#2979ff")},${color(settings, "multiband_meter_mid", "#00e5ff")} 65%,${color(settings, "multiband_meter_high", "#ff5252")})`);
    const width = document.getElementById("page")?.clientWidth ?? 900;
    const columns = Math.min(number(settings, "columns", 4, 1, 16), Math.max(1, Math.floor(width / 220)));
    style.setProperty("--columns", String(columns));
}

export function heldPeaks(key: string, values: readonly number[], milliseconds: number): readonly number[] {
    const now = performance.now();
    const held = holds.get(key) ?? { values: [...values], until: values.map(() => now + milliseconds), previous: now };
    values.forEach((value, index) => {
        const previous = held.values[index] ?? -120;
        if (value >= previous || milliseconds <= 0) { held.values[index] = value; held.until[index] = now + milliseconds; }
        else if (now >= (held.until[index] ?? 0)) held.values[index] = Math.max(value, previous - 20 * (now - held.previous) / 1000);
    });
    held.previous = now;
    holds.set(key, held);
    return held.values;
}

function transform(real: Float64Array, imaginary: Float64Array): void {
    const count = real.length;
    let reverse = 0;
    for (let index = 1; index < count; index++) {
        let bit = count >> 1;
        while ((reverse & bit) !== 0) { reverse ^= bit; bit >>= 1; }
        reverse ^= bit;
        if (index < reverse) {
            const r = real[index] ?? 0; const i = imaginary[index] ?? 0;
            real[index] = real[reverse] ?? 0; imaginary[index] = imaginary[reverse] ?? 0;
            real[reverse] = r; imaginary[reverse] = i;
        }
    }
    for (let length = 2; length <= count; length *= 2) {
        const stepReal = Math.cos(-2 * Math.PI / length), stepImaginary = Math.sin(-2 * Math.PI / length);
        for (let start = 0; start < count; start += length) {
            let wr = 1, wi = 0;
            for (let offset = 0; offset < length / 2; offset++) {
                const left = start + offset, right = left + length / 2;
                const rr = real[right] ?? 0, ri = imaginary[right] ?? 0;
                const tr = wr * rr - wi * ri, ti = wr * ri + wi * rr;
                real[right] = (real[left] ?? 0) - tr; imaginary[right] = (imaginary[left] ?? 0) - ti;
                real[left] = (real[left] ?? 0) + tr; imaginary[left] = (imaginary[left] ?? 0) + ti;
                const next = wr * stepReal - wi * stepImaginary;
                wi = wr * stepImaginary + wi * stepReal; wr = next;
            }
        }
    }
}

function spectrum(frames: readonly Frame[], sampleRate: number, bars: number): number[] {
    if (frames.length < 16) return Array.from({ length: bars }, () => -120);
    const count = 2 ** Math.floor(Math.log2(frames.length));
    const power = new Float64Array(count / 2);
    for (const channel of [0, 1]) {
        const real = new Float64Array(count), imaginary = new Float64Array(count);
        for (let index = 0; index < count; index++) real[index] = (frames[frames.length - count + index]?.[channel] ?? 0) * (0.5 - 0.5 * Math.cos(2 * Math.PI * index / (count - 1)));
        transform(real, imaginary);
        for (let index = 0; index < power.length; index++) power[index] = (power[index] ?? 0) + ((real[index] ?? 0) ** 2 + (imaginary[index] ?? 0) ** 2) / 2;
    }
    const highest = Math.min(20000, sampleRate * 0.49);
    return Array.from(new Array<number>(bars).keys(), index => {
        const low = 20 * (highest / 20) ** (index / bars), high = 20 * (highest / 20) ** ((index + 1) / bars);
        const first = Math.max(0, Math.floor(low * count / sampleRate)), last = Math.min(power.length - 1, Math.ceil(high * count / sampleRate));
        let maximum = 0;
        for (let bin = first; bin <= last; bin++) maximum = Math.max(maximum, power[bin] ?? 0);
        return 20 * Math.log10(Math.max(1e-6, Math.sqrt(maximum) * 4 / count));
    });
}

function drawSpectrum(canvas: HTMLCanvasElement, signal: Signal, settings: Settings): void {
    const context = canvas.getContext("2d");
    if (context === null) return;
    const bars = Math.round(number(settings, "vfd_bars", 64, 8, 120));
    const pre = spectrum(signal.before, signal.sample_rate, bars), post = spectrum(signal.after, signal.sample_rate, bars);
    const history = histories.get(canvas) ?? { levels: [...post], peaks: [...post] };
    const decay = number(settings, "spectrum_decay_db", 2.2, 0.01, 48), peakDecay = number(settings, "spectrum_peak_decay_db", 0.35, 0.005, 24);
    history.levels = post.map((value, index) => Math.max(value, (history.levels[index] ?? -120) - decay));
    history.peaks = history.levels.map((value, index) => Math.max(value, (history.peaks[index] ?? -120) - peakDecay));
    histories.set(canvas, history);
    context.clearRect(0, 0, canvas.width, canvas.height);
    context.strokeStyle = "#273442"; context.lineWidth = 1;
    for (const level of [0, -24, -48, -72]) { const y = -level / 96 * canvas.height; context.beginPath(); context.moveTo(0, y); context.lineTo(canvas.width, y); context.stroke(); }
    const width = canvas.width / bars;
    context.fillStyle = color(settings, "vfd_bar_color", "#7cffc8");
    history.levels.forEach((value, index) => { const height = Math.max(0, Math.min(canvas.height, (value + 96) / 96 * canvas.height)); context.globalAlpha = 0.25; context.fillRect(index * width + 1, canvas.height - height, Math.max(1, width - 2), height); });
    context.globalAlpha = 1;
    context.fillStyle = color(settings, "vfd_peak_color", "#fd5d28");
    history.peaks.forEach((value, index) => context.fillRect(index * width + 1, Math.max(0, -value / 96 * canvas.height), Math.max(1, width - 2), 2));
    for (const [values, stroke] of [[pre, color(settings, "accent_yellow", "#8295ab")], [history.levels, color(settings, "accent_teal", "#3be0bd")]] as const) {
        context.strokeStyle = stroke; context.lineWidth = 1.5; context.beginPath();
        values.forEach((value, index) => { const x = (index + 0.5) * width, y = Math.min(canvas.height, Math.max(0, -value / 96 * canvas.height)); if (index === 0) context.moveTo(x, y); else context.lineTo(x, y); }); context.stroke();
    }
    context.fillStyle = "#8295ab"; context.font = "11px system-ui"; context.fillText("20 Hz", 8, canvas.height - 8); context.fillText("20 kHz", canvas.width - 52, canvas.height - 8);
}

function drawScope(canvas: HTMLCanvasElement, signal: Signal, settings: Settings): void {
    const context = canvas.getContext("2d");
    if (context === null) return;
    const decay = number(settings, "xy_decay", 0.88, 0.05, 0.999);
    context.globalAlpha = 1 - decay; context.fillStyle = "#080e14"; context.fillRect(0, 0, canvas.width, canvas.height); context.globalAlpha = 1;
    context.strokeStyle = "#263646"; context.lineWidth = 0.5; context.beginPath(); context.moveTo(canvas.width / 2, 0); context.lineTo(canvas.width / 2, canvas.height); context.moveTo(0, canvas.height / 2); context.lineTo(canvas.width, canvas.height / 2); context.stroke();
    const samples = signal.after.slice(-Math.round(number(settings, "xy_samples", 2048, 16, 8192)));
    const peak = Math.max(0.01, ...samples.flatMap(frame => frame.map(Math.abs)));
    const gain = settings.xy_auto_gain === true ? Math.min(64, 0.9 / peak) : number(settings, "xy_gain", 1, 0.05, 64);
    const width = number(settings, "xy_beam", 1.6, 0.15, 32), intensity = number(settings, "xy_intensity", 0.35, 0.001, 16), fade = number(settings, "xy_beam_fade", 0.02, 0.000001, 1);
    const connected = settings.xy_connect === true;
    context.lineWidth = width;
    const segment = Math.max(1, Math.ceil(samples.length / 32));
    for (let start = 0; start < samples.length; start += segment) {
        context.globalAlpha = Math.min(1, intensity * Math.exp(-(1 - start / samples.length) * fade * 32));
        const beam = start + segment >= samples.length;
        context.strokeStyle = color(settings, beam ? "xy_beam_color" : "xy_trail_color", beam ? "#4d9fff" : "#3dff6a"); context.fillStyle = context.strokeStyle; context.beginPath();
        for (let index = start; index < Math.min(samples.length, start + segment + 1); index++) {
            const frame = samples[index]; if (frame === undefined) continue;
            const x = canvas.width / 2 + (frame[0] - frame[1]) * gain * canvas.width * 0.25, y = canvas.height / 2 - (frame[0] + frame[1]) * gain * canvas.height * 0.25;
            if (connected) { if (index === start) context.moveTo(x, y); else context.lineTo(x, y); } else context.fillRect(x, y, width, width);
        }
        if (connected) context.stroke();
    }
    context.globalAlpha = 1;
}

export function drawVisualization(signal: Signal, settings: Settings): void {
    const scope = document.getElementById("xy"), spectrum = document.getElementById("spectrum");
    if (scope instanceof HTMLCanvasElement) drawScope(scope, signal, settings);
    if (spectrum instanceof HTMLCanvasElement) drawSpectrum(spectrum, signal, settings);
}
