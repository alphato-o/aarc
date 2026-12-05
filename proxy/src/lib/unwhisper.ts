/// Removes quiet-delivery direction from v4 audio tags before synthesis.
/// Whispered and hushed reads are inaudible over a run (founder, 4 Dec 2026).
/// 5 Dec: no snorts, and nothing that drops the energy (sighs, weary, flat, slow):
/// "every line needs to be loud and clear".
const QUIET = /whisper|hush|quiet|soft|\blow(er|ered)?\b|under (his|her|my|their|the) breath|murmur|mutter|mumbl|conspirator|breathy|breathless|sotto|intimate|confid|secretiv|barely audible|to (him|her)self|aside|gentl|tender|purr|sultry|husky|seductive|dreamy|sleepy|faint|subdued|muted|snort|sigh|exhal|weary|tired|\bflat\b|\bslow(ly)?\b|unhurried|yawn|deflat|resigned|trailing off/i;

export function unwhisper(text: string): string {
    return text
        .replace(/\[([^\]\n]{1,80})\]/g, (_m, inner: string) => {
            const kept = inner
                .split(/,|;|\band\b/)
                .map((p) => p.trim())
                .map((p) => p.replace(/^(soft|quiet|low|gentle|small|little)\s+(chuckle|laugh|sigh|snort|scoff|exhale|groan)/i, "$2"))
                .filter((p) => p && !QUIET.test(p));
            return kept.length ? `[${kept.join(", ")}]` : "";
        })
        .replace(/[ \t]{2,}/g, " ")
        .replace(/^\s+/, "");
}
