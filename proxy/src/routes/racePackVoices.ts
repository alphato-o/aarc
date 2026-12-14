import { z } from "zod";
import { softStrings } from "../schemas";
import { systemPromptFor } from "../lib/personalities";
import { finalizeSpoken } from "../lib/englishOnly";
import { HOME_BASE_SYSTEM } from "../lib/homeBase";
import { courseById, courseScriptBlock, Course, RACE, raceLastKm, isHalf } from "../lib/course";
import { RACE_FUEL, fuelPlanBlock, withFuelCue } from "../lib/fuelPlan";
import { callLLMJSON, LLMOutputError, describeUpstreamError, LLMEnv } from "../lib/llm";
import { captureMessage, SentryEnv } from "../lib/sentry";
import { fetchBriefing, ordersBlock, loreBlock, BriefingEnv } from "../lib/briefing";

export type Env = LLMEnv & SentryEnv & BriefingEnv;

/// The race pack's other two voices (founder, 2026-10-19: "your pack should
/// include jess, and you yourself"). Built at home the night before with the
/// Ricky script, so the no-signal first half hour still has all three.
/// No courseId = a training race (founder, 2026-10-21): the same pack on his
/// own plan, so race day's offline path is rehearsed for real.
const RequestSchema = z.object({
    courseId: z.string().min(1).optional(),
    distanceKm: z.number().min(1).max(46).optional(),
    personalNotes: softStrings(24, 400),
});

const LineSchema = z.object({ km: z.number().int().min(0).max(46), text: z.string().min(4).max(400) });
const OutputSchema = z.object({ lines: z.array(LineSchema).min(5).max(60) });
type Line = z.infer<typeof LineSchema>;

export async function racePackVoicesHandler(request: Request, env: Env): Promise<Response> {
    let body: unknown;
    try {
        body = await request.json();
    } catch {
        return json({ ok: false, error: "invalid json" }, { status: 400 });
    }
    const parsed = RequestSchema.safeParse(body);
    if (!parsed.success) {
        return json({ ok: false, error: "invalid request", details: parsed.error.format() }, { status: 400 });
    }
    const jessicaSystem = systemPromptFor("jessica", "react_medium");
    if (!jessicaSystem) return json({ ok: false, error: "no jessica prompt" }, { status: 500 });
    const notes = parsed.data.personalNotes ?? [];
    let prompts: { jessica: string; home: string };
    if (parsed.data.courseId) {
        const course = courseById(parsed.data.courseId);
        if (!course) return json({ ok: false, error: "unknown course" }, { status: 400 });
        prompts = { jessica: jessicaPrompt(course, notes), home: homePrompt(course) };
    } else {
        const km = Math.round(parsed.data.distanceKm ?? 0);
        if (km < 1) return json({ ok: false, error: "distanceKm required without a course" }, { status: 400 });
        prompts = { jessica: jessicaTrainingPrompt(km, notes), home: homeTrainingPrompt(km) };
    }

    // Today's standing orders (heat, injury, finish-only) bind the pack too.
    const board = await fetchBriefing(env).catch(() => []);
    const orders = [...ordersBlock(board), ...loreBlock(board, true)].join("\n");
    if (orders) prompts = { jessica: `${prompts.jessica}\n${orders}`, home: `${prompts.home}\n${orders}` };

    try {
        const [jessica, home] = await Promise.all([
            generate(env, jessicaSystem, prompts.jessica),
            generate(env, HOME_BASE_SYSTEM, prompts.home),
        ]);
        const spoken = (ls: Line[], v: "jessica" | "home") => ls.map((l) => ({ ...l, text: finalizeSpoken(l.text, v) }));
        // The marathon pack's fuel cues are mechanical: present even if the model dropped one.
        const homeOut = parsed.data.courseId ? spoken(home, "home").map((l) => ({ ...l, text: withFuelCue(l.text, l.km) })) : spoken(home, "home");
        return json({ ok: true, jessica: spoken(jessica, "jessica"), home: homeOut });
    } catch (e) {
        if (e instanceof LLMOutputError) {
            await captureMessage(env, `race-pack-voices rejected after retry: ${e.detail}`, "error", { route: "/race-pack-voices" });
            return json({ ok: false, error: "model output failed schema validation" }, { status: 502 });
        }
        const desc = describeUpstreamError(e);
        return json({ ok: false, error: "upstream", detail: desc.message }, { status: desc.httpStatus });
    }
}

async function generate(env: Env, systemPrompt: string, userPrompt: string): Promise<Line[]> {
    const out = await callLLMJSON(
        { purpose: "script", systemPrompt, userPrompt, maxTokens: 8000, cacheSystem: true },
        env,
        (raw) => {
            const v = OutputSchema.safeParse(JSON.parse(stripCodeFences(raw)));
            if (!v.success) throw new Error("failed schema: " + JSON.stringify(v.error.issues.slice(0, 2)));
            return v.data.lines;
        },
    );
    return out.data;
}

function jessicaPrompt(course: Course, notes: string[]): string {
    const lines: string[] = [];
    lines.push(`This is the night before ${RACE.what}, on ${RACE.day}. Write your lines for the race now: they are cached on his phone and played while the phone has no signal, so nothing live reaches you. Each is tied to a kilometre and fires somewhere in that kilometre, in between Ricky and the music.`);
    lines.push("");
    lines.push("RACE DAY: you are exactly the same Jessica, same character, same energy, same appetite. Only less explicit: hint, don't spell it out. Innuendo, double meaning, a knowing pause; let him fill in the rest. Nothing a broadcast would have to bleep.");
    for (const l of courseScriptBlock(course)) lines.push(l);
    if (notes.length) {
        lines.push("");
        lines.push("PERSONAL FUEL, facts not phrases; a different one (or none) per line:");
        for (const n of notes) lines.push(`- ${n}`);
    }
    lines.push("");
    lines.push("RULES:");
    lines.push(isHalf
        ? "1. 19 lines. Sparse early, dense late: about 4 across km 1-7, 6 across km 8-14, 9 across km 15-21. Never two on the same km."
        : "1. 36 lines. Sparse early, dense late: about 8 across km 1-14, 12 across km 15-28, 16 across km 29-42. Never two on the same km.");
    lines.push("2. Most lines hang on the place at their km (a street, a landmark, the river, a station); the rest on the state of him at that point of the race. Never state his pace, heart rate or time: you cannot see them.");
    lines.push("3. One to three sentences, at most ~260 characters. Every line a different angle, image and opening.");
    lines.push("4. Most lines carry one ElevenLabs v4 tag before the phrase it colours: a sound ([laughs] [scoffs]), an emotion ([teasing] [amused] [delighted]) or a short delivery direction ([crisp, mocking] [pause, savouring it]). Vary them. He hears you over a race: never a whisper, a sigh, or anything low, soft or slow.");
    lines.push(isHalf
        ? "5. Follow your run arc by km: pure contempt early; from about km 12 still cruel but grudging; past km 16 warmer under the ice, the reward feeling closer."
        : "5. Follow your run arc by km: pure contempt early; from about km 25 still cruel but grudging; past km 32 warmer under the ice, the reward feeling closer.");
    lines.push("6. No em-dashes.");
    lines.push("");
    lines.push('Return ONLY JSON: {"lines": [{"km": 3, "text": "..."}, ...]}');
    return lines.join("\n");
}

function homePrompt(course: Course): string {
    const lines: string[] = [];
    lines.push(`This is the night before the race. Write your kilometre readouts now, one for every kilometre from 1 to ${raceLastKm}. They are cached on his phone for the stretches with no signal, where you cannot see his numbers: so no pace, no heart rate, no time, no comparisons. Ricky announces the kilometre itself; you brief the ground.`);
    for (const l of courseScriptBlock(course)) lines.push(l);
    lines.push("");
    for (const l of fuelPlanBlock()) lines.push(l);
    lines.push("");
    lines.push("RULES:");
    lines.push(`0. The lines for km ${RACE_FUEL.map((s) => s.km).join(", ")} each carry their fuel cue from the plan as one plain sentence: which gel or tablet, at which station. Say it clearly; it is the one thing in the line he must not miss.`);
    lines.push(`1. One line per km, km 1 to ${raceLastKm}, ${raceLastKm} lines. Each says where he is and what is next on the course: the water or the medical point coming, the turn, the bridge, the story at that point. He carries no bottle: when a station is inside the next kilometre, name it and what it has (water, sponges, mist, sports drink).`);
    lines.push("2. One or two short sentences, at most ~200 characters. The kilometre number may appear; no other number that is not in the course file.");
    lines.push("3. Change the shape every kilometre; never open two the same way. Close on a fact or the name of what is coming.");
    lines.push(`4. The km ${raceLastKm} line plays ${RACE.totalM - raceLastKm * 1000} m before the finish line: he has NOT finished. Never say done, finished or made it; point him at the line.`);
    lines.push("5. No em-dashes.");
    lines.push("");
    lines.push('Return ONLY JSON: {"lines": [{"km": 1, "text": "..."}, ...]}');
    return lines.join("\n");
}

function jessicaTrainingPrompt(km: number, notes: string[]): string {
    const count = Math.max(6, Math.round(km * 0.85));
    const lines: string[] = [];
    lines.push(`This is the night before his last long run before the race: a ${km} km training race, run exactly as race day will be (corral, gate, pack), before ${RACE.what}, on ${RACE.day}. Write your lines for it now: they are cached on his phone and played while the phone has no signal, so nothing live reaches you. Each is tied to a kilometre and fires somewhere in that kilometre, in between Ricky and the music.`);
    lines.push("");
    lines.push("RACE MODE: you are exactly the same Jessica, same character, same energy, same appetite. Only less explicit: hint, don't spell it out. Nothing a broadcast would have to bleep.");
    lines.push("There is no course file: you do not know his streets. Hang lines on the rehearsal itself, Sunday's race, the state of him at that point of the run. The lines play DURING the run: speak in the present, 'today' and 'now', never 'tomorrow'.");
    if (notes.length) {
        lines.push("");
        lines.push("PERSONAL FUEL, facts not phrases; a different one (or none) per line:");
        for (const n of notes) lines.push(`- ${n}`);
    }
    lines.push("");
    lines.push("RULES:");
    lines.push(`1. ${count} lines across km 1-${km}, denser in the second half. Never two on the same km.`);
    lines.push("2. Never state his pace, heart rate or time: you cannot see them.");
    lines.push("3. One to three sentences, at most ~260 characters. Every line a different angle, image and opening.");
    lines.push("4. Most lines carry one ElevenLabs v4 tag before the phrase it colours: a sound ([laughs] [scoffs]), an emotion ([teasing] [amused] [delighted]) or a short delivery direction ([crisp, mocking] [pause, savouring it]). Vary them. He hears you over a race: never a whisper, a sigh, or anything low, soft or slow.");
    lines.push("5. Contempt early, grudging past halfway, warmer under the ice in the last quarter.");
    lines.push("6. No em-dashes.");
    lines.push("");
    lines.push('Return ONLY JSON: {"lines": [{"km": 3, "text": "..."}, ...]}');
    return lines.join("\n");
}

function homeTrainingPrompt(km: number): string {
    const lines: string[] = [];
    lines.push(`This is the night before his final rehearsal: a ${km} km training race, run with the race-day flow, before ${RACE.what}, on ${RACE.day}. Write your kilometre lines now, one for every kilometre from 1 to ${km}. They are cached on his phone for stretches with no signal, where you cannot see his numbers: so no pace, no heart rate, no time, no comparisons. Ricky announces the kilometre itself.`);
    lines.push("There is no course file. Brief the rehearsal instead: what this kilometre is for in the plan (settle, find the pace, first fuel, check form, the second-half test, finish), and what the same kilometre will feel like on Sunday. The lines play DURING the run: speak in the present, 'today' and 'now', never 'tomorrow'.");
    lines.push("");
    lines.push("RULES:");
    lines.push(`1. One line per km, km 1 to ${km}, ${km} lines.`);
    lines.push("2. One or two short sentences, at most ~200 characters. The kilometre number may appear; no other invented numbers.");
    lines.push("3. Change the shape every kilometre; never open two the same way.");
    lines.push("4. No em-dashes.");
    lines.push("");
    lines.push('Return ONLY JSON: {"lines": [{"km": 1, "text": "..."}, ...]}');
    return lines.join("\n");
}

function stripCodeFences(text: string): string {
    const t = text.trim();
    return t.startsWith("```") ? t.replace(/^```(?:json)?\s*\n?/, "").replace(/\n?```\s*$/, "").trim() : t;
}

function json(data: unknown, init: ResponseInit = {}): Response {
    return new Response(JSON.stringify(data), { ...init, headers: { "content-type": "application/json", ...(init.headers ?? {}) } });
}
