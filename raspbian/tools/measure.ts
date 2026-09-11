import { writeFile } from "node:fs/promises";
import { setTimeout } from "node:timers/promises";
import process from "node:process";
import { z } from "zod";

const base = process.env.AUDIOFX_URL;
const destination = process.env.AUDIOFX_MEASUREMENT;
if (base === undefined || destination === undefined) throw new Error("AUDIOFX_URL and AUDIOFX_MEASUREMENT are required");
const levels = z.object({ peak_db: z.tuple([z.number(), z.number()]), rms_db: z.tuple([z.number(), z.number()]) });
const schema = z.object({ running: z.boolean(), error: z.string().nullable(), monitoring_only: z.boolean(), snapshot: z.object({ sample_rate: z.number(), frames_processed: z.number(), processing_load: z.number(), output_clips: z.number(), input: levels, output: levels, stages: z.array(z.object({ id: z.string() })) }) });
const records: { elapsed_seconds: number; request_ms: number; state: z.infer<typeof schema> }[] = [];
const started = performance.now();
const end = started + 60000;
let selected = false;
while (performance.now() < end) {
    const requested = performance.now();
    const response = await fetch(new URL("api/state", base), { signal: AbortSignal.timeout(8000) });
    if (!response.ok) throw new Error(`Runtime status failed: ${response.status}`);
    const state = schema.parse(await response.json());
    records.push({ elapsed_seconds: (performance.now() - started) / 1000, request_ms: performance.now() - requested, state });
    if (!selected) {
        const analysis = await fetch(new URL("api/analysis", base), { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ id: state.snapshot.stages.at(-1)?.id ?? null }), signal: AbortSignal.timeout(8000) });
        if (!analysis.ok) throw new Error(`Analysis selection failed: ${analysis.status}`);
        selected = true;
    }
    await setTimeout(Math.max(0, 200 - (performance.now() - requested)));
}
const active = records.filter(record => Math.max(...record.state.snapshot.input.peak_db) > -90);
const loads = active.map(record => record.state.snapshot.processing_load).sort((a, b) => a - b);
const latency = active.map(record => record.request_ms).sort((a, b) => a - b);
const first = active[0];
const last = active.at(-1);
const summary = {
    url: base,
    observations: records.length,
    active_observations: active.length,
    sample_rate: last?.state.snapshot.sample_rate ?? null,
    mean_dsp_load: loads.length > 0 ? loads.reduce((sum, value) => sum + value, 0) / loads.length : null,
    p95_dsp_load: loads[Math.min(loads.length - 1, Math.floor(loads.length * 0.95))] ?? null,
    maximum_dsp_load: loads.at(-1) ?? null,
    p95_response_ms: latency[Math.min(latency.length - 1, Math.floor(latency.length * 0.95))] ?? null,
    processed_audio_seconds: first !== undefined && last !== undefined ? (last.state.snapshot.frames_processed - first.state.snapshot.frames_processed) / last.state.snapshot.sample_rate : null,
    observed_seconds: first !== undefined && last !== undefined ? last.elapsed_seconds - first.elapsed_seconds : null,
    output_clips: last?.state.snapshot.output_clips ?? null,
    runtime_errors: records.flatMap(record => record.state.error === null ? [] : [record.state.error]),
    stopped_observations: records.filter(record => !record.state.running).length,
};
await writeFile(destination, JSON.stringify({ summary, records }, null, 2) + "\n", "utf8");
process.stdout.write(JSON.stringify(summary) + "\n");
if (active.length === 0 || summary.runtime_errors.length > 0 || summary.stopped_observations > 0) throw new Error("The audio run did not remain active with a real input signal");
