#!/usr/bin/env python3
"""Benson before and after the speech fixes, on the same clips (the speech tests, "After the fixes").

Inputs, all in TestData/stt-eval/results/:
    before/pipeline.jsonl, before/pipeline-ultra.jsonl   VoicePipelineDiagnosisTests on the old code ("Benson today")
    before/apple-speech-matched-context.jsonl            for your reading-slip check (as score.py)
    pipeline-fixed.jsonl                                 FixedVoicePipelineTests on this branch

"Before" timing: the old endpoint's commit plus Ultra with screen words (53 ms median, measured in the same
eval), because the old refine started at the commit for most commands. "After": measured in the run, the final
pass starting 150 ms into the last pause and reused at the commit.

Usage: python3 scripts/stt_eval/compare_fixed.py [--out TestData/stt-eval/results/fixed-summary.md]
"""

import json
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import score  # noqa: E402

DATA = score.DATA
RESULTS = DATA / "results"
ULTRA_SCREEN_MS = 53


def percentile(values, p):
    if not values:
        return None
    values = sorted(values)
    return values[min(len(values) - 1, int(round(p * (len(values) - 1))))]


def main(argv):
    out_path = RESULTS / "fixed-summary.md"
    if "--out" in argv:
        out_path = Path(argv[argv.index("--out") + 1])
    manifest = {c["id"]: c for c in json.loads((DATA / "manifest.json").read_text())["clips"]}
    before_dir = RESULTS / "before"
    before = [r for r in score.load_jsonl(before_dir / "pipeline.jsonl") if not r.get("error")]
    ultra = {(u["clip"], u["scenario"]): u for u in score.load_jsonl(before_dir / "pipeline-ultra.jsonl")}
    for r in before:
        u = ultra.get((r["clip"], r["scenario"]))
        if u:
            r["stages"].update(u["stages"])
    apple = {}
    for r in score.load_jsonl(before_dir / "apple-speech-matched-context.jsonl"):
        if r.get("type") != "summary" and r.get("condition") == "clean":
            apple[(r["clip"], r["config"])] = r
    fixed = score.load_jsonl(RESULTS / "pipeline-fixed.jsonl")
    after = {(r["clip"], r["scenario"]): r for r in fixed if not r.get("error")}
    errors = [r for r in fixed if r.get("error")]

    # Your reading slips, decided exactly as score.py does (recipes agree with each other, not the prompt).
    flagged = {}
    for r in before:
        clip = manifest.get(r["clip"])
        if not clip or clip["source"] != "owner":
            continue
        wants_wake = clip["ref"].lower().startswith("benson")
        if (r["scenario"] == "wake") != wants_wake or r["scenario"] not in ("wake", "followup"):
            continue
        texts = {}
        if "ultraFinalNext" in r["stages"]:
            texts["today"] = r["stages"]["ultraFinalNext"]
        if "recipe" in r["stages"]:
            texts["recipe"] = r["stages"]["recipe"]
        a = apple.get((r["clip"], "matched+context"))
        if a and not a.get("error"):
            texts["apple"] = a["hyp"]
        if len(texts) < 3:
            continue
        hyps = {k: score.strip_wake(score.words(v)) for k, v in texts.items()}
        prompt = score.strip_wake(score.words(clip["ref"]))
        keys = list(hyps)

        def dist(a, b):
            return score.edit_distance(a, b) / max(1, len(a), len(b))
        need = max(2, 0.2 * len(prompt))
        flag_keys = None
        if all(dist(hyps[a], hyps[b]) <= 0.2 for i, a in enumerate(keys) for b in keys[i + 1:]):
            flag_keys = keys
        else:
            for third in keys:
                pair = [k for k in keys if k != third]
                if dist(hyps[pair[0]], hyps[pair[1]]) <= 0.2:
                    t = hyps[third]
                    if t and score.edit_distance(t, hyps[pair[0]][:len(t)]) <= 1 and len(t) < len(hyps[pair[0]]):
                        flag_keys = pair
        if flag_keys and all(score.edit_distance(prompt, hyps[k]) >= need for k in flag_keys):
            trimmed = r["stages"].get("trimAtWakeEndClean")
            if trimmed is not None and score.edit_distance(prompt, score.words(trimmed)) <= 1:
                continue
            medoid = min(flag_keys, key=lambda k: sum(score.edit_distance(hyps[k], hyps[o]) for o in flag_keys))
            flagged[r["clip"]] = " ".join(hyps[medoid])

    def ref_for(r):
        return flagged.get(r["clip"], r["ref"])

    def group_of(r):
        clip = manifest[r["clip"]]
        scen = r["scenario"]
        if scen.startswith("reply"):
            return "Right after a spoken reply (200 ms later)"
        if clip["source"] == "owner":
            return "Owner"
        if clip["source"] == "voices":
            return "System voices, wake word"
        return "EdAcc, open-mic follow-up (conversation)"

    pairs = defaultdict(list)
    for r in before:
        clip = manifest.get(r["clip"])
        if not clip:
            continue
        scen = r["scenario"]
        if scen == "replyfix200":
            continue
        if clip["source"] == "owner" and scen in ("wake", "followup"):
            if (scen == "wake") != clip["ref"].lower().startswith("benson"):
                continue
        a = after.get((r["clip"], scen))
        if not a or "ultraFinalNext" not in r["stages"]:
            continue
        pairs[group_of(r)].append((r, a))

    lines = []

    def emit(s=""):
        lines.append(s)

    emit("## Benson before and after the fixes\n")
    emit("Same clips, scenarios and endpoint simulation. Before: Ultra with screen words, Earlybird rule, gain")
    emit("control, mic muted for 360 ms after a reply (the stt-eval run). After: this branch. Owner reading slips are")
    emit("scored against the recipes' consensus, as in the report.\n")
    emit("| Speech | Utterances | WER before | WER after | First word wrong | Names missed | Exactly right |")
    emit("|---|---|---|---|---|---|---|")
    order = ["Owner", "System voices, wake word", "Right after a spoken reply (200 ms later)",
             "EdAcc, open-mic follow-up (conversation)"]
    totals = {}
    for g in order:
        if g not in pairs:
            continue
        tb, ta = score.Tally(), score.Tally()
        for r, a in pairs[g]:
            names = manifest[r["clip"]].get("names", [])
            tb.add(ref_for(r), r["stages"]["ultraFinalNext"], names)
            ta.add(ref_for(r), a["final"], names)
        totals[g] = (tb, ta)
        nm = (f"{tb.name_miss}/{tb.names} -> {ta.name_miss}/{ta.names}") if tb.names else "-"
        emit(f"| {g} | {tb.n} | {tb.wer():.1f}% | {ta.wer():.1f}% | {tb.first_err} -> {ta.first_err} | {nm} | "
             f"{tb.exact} -> {ta.exact} |")
    emit()

    emit("### Time from the end of speech to the final text\n")
    emit("| Speech | Median before | Median after | 90th percentile before | 90th percentile after |")
    emit("|---|---|---|---|---|")
    for g in order:
        if g not in pairs:
            continue
        tb = [int((r["commitAt"] - r["speechEnd"]) * 1000) + ULTRA_SCREEN_MS for r, _ in pairs[g] if r.get("commitAt")]
        ta = [a["endToFinalMs"] for _, a in pairs[g] if a.get("endToFinalMs") is not None]
        emit(f"| {g} | {percentile(tb, 0.5)} ms | {percentile(ta, 0.5)} ms | {percentile(tb, 0.9)} ms | {percentile(ta, 0.9)} ms |")
    emit()
    emit("A negative value: the final text was ready before the speech ended, because the endpoint cut the")
    emit("command short (the rest of it was lost).\n")

    emit("### Where the words went\n")
    emit("| Speech | Cut short (> 0.3 s of speech after the window) before | after | Joined continuations | First word lost after a reply (onset lost, median) |")
    emit("|---|---|---|---|---|")
    for g in order:
        if g not in pairs:
            continue
        cb = sum(1 for r, _ in pairs[g] if r.get("tailLostMs", 0) > 300)
        ca = sum(1 for _, a in pairs[g] if a.get("tailLostMs", 0) > 300)
        merged = sum(1 for _, a in pairs[g] if a.get("merged", 0) > 0)
        lost_b = percentile([r.get("onsetLostMs", 0) for r, _ in pairs[g]], 0.5)
        lost_a = percentile([a.get("onsetLostMs", 0) for _, a in pairs[g]], 0.5)
        emit(f"| {g} | {cb}/{len(pairs[g])} | {ca}/{len(pairs[g])} | {merged} | {lost_b} ms -> {lost_a} ms |")
    emit()

    hybrid = [a for g in pairs for _, a in pairs[g] if a.get("minConf") is not None and g != "EdAcc, open-mic follow-up (conversation)"]
    if hybrid:
        sent = sum(1 for a in hybrid if a["minConf"] < 0.70)
        emit(f"Hybrid would send {sent} of {len(hybrid)} commands ({100 * sent / len(hybrid):.0f}%) to the cloud "
             "(lowest token confidence of the final pass below 0.70; conversation left out).\n")

    owner = sorted(pairs.get("Owner", []), key=lambda p: p[0]["clip"])
    if owner:
        emit("### Your own recordings, clip by clip (prompt / before / after)\n")
        for r, a in owner:
            cid = r["clip"].split(":")[-1]
            slip = " (reading slip, scored against what was said)" if r["clip"] in flagged else ""
            join = f" [joined {a['merged']}]" if a.get("merged") else ""
            emit(f"- {cid}{slip}: \"{manifest[r['clip']]['ref']}\" / {r['stages']['ultraFinalNext']} / {a['final']}{join}")
        emit()
    if errors:
        emit(f"{len(errors)} utterances had no result after the fixes: "
             + ", ".join(sorted({e['error'] for e in errors})) + ".\n")

    enhancer = score.load_jsonl(RESULTS / "enhancer.jsonl")
    if enhancer:
        emit("### Echo cancellation (LocalVQE) and recognition\n")
        emit(f"{len(enhancer)} system-voice commands, Parakeet v2. The far end is another voice's sentence playing through")
        emit("the speakers (30 and 45 ms late at the microphone, at half and a quarter of its level).\n")
        emit("| Audio handed to Parakeet | WER | First word wrong | Exactly right |")
        emit("|---|---|---|---|")
        for key, label in [("clean", "The command alone"),
                           ("echoRaw", "With the far end playing, unprocessed"),
                           ("echoEnhanced", "With the far end playing, through LocalVQE (what Benson uses then)"),
                           ("cleanEnhanced", "The command alone through LocalVQE (never done: it is bypassed)")]:
            t = score.Tally()
            for r in enhancer:
                t.add(r["ref"], r.get(key, ""))
            emit(f"| {label} | {t.wer():.1f}% | {t.first_err}/{t.n} | {t.exact}/{t.n} |")
        emit()

    text = "\n".join(lines)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(text)
    print(text)


if __name__ == "__main__":
    main(sys.argv[1:])
