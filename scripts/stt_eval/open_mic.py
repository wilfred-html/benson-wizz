#!/usr/bin/env python3
"""The open mic while something plays, and the live words in the bar: before and after (the speech tests).

Reads the records `OpenMicRigTests` wrote, one <group>.jsonl per speech group, from two folders:

    python3 scripts/stt_eval/open_mic.py <before dir> <after dir> [--misses]

"Reached the model" counts a clip whose words were handed over as a command or sent as an early draft. A local command
("pause") that Benson runs itself does not reach the model.
"""

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import score  # noqa: E402

# What the open mic hands to the model today when it is a single word (JarvisOrchestrator.explicitOnlySingleWordTier0).
MODEL_WHEN_OPEN = {"pause", "play", "mute", "unmute", "stop", "captions"}
# Prompts the owner misread (the speech tests): left out of the word error rates.
SLIPS = {"owner:o01", "owner:o23"}
BAR_WORDS = 7


def load(folder, group):
    path = Path(folder) / f"{group}.jsonl"
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()] if path.exists() else []


def percentile(values, p):
    values = sorted(values)
    return values[min(len(values) - 1, int(round(p * (len(values) - 1))))] if values else None


def norm(text):
    return score.strip_wake(score.words(text))


def plain(text):
    return " ".join("".join(c for c in w if c.isalnum()) for w in text.lower().replace("-", " ").split())


def is_local(record, command):
    """The command runs on this Mac: one of the rig's local phrases, said to Benson or long enough for the open mic."""
    text = plain(command["text"])
    if record["group"] != "local":
        return False
    return not (command["openMic"] and text in MODEL_WHEN_OPEN)


def handled(record):
    """A command was handed over, or Benson scrolled along with it (the log says so; nothing is handed over then)."""
    return bool(record["commands"]) or any("Live scrolled" in line for line in record["log"])


def reached_model(record):
    return bool(record["drafts"] or record["steering"] or any(not is_local(record, c) for c in record["commands"]))


def shown(record):
    """The caption timeline without the empty start and the half-updated states Combine reports."""
    out = []
    for c in record["captions"]:
        if out and abs(c["at"] - out[-1]["at"]) < 0.004:
            out[-1] = c
        else:
            out.append(c)
    return out


def best_segment_errors(hyp, ref):
    """Fewest word errors of `hyp` against any stretch of `ref` (the bar shows the newest words, not all)."""
    previous = [0] * (len(ref) + 1)
    for i, h in enumerate(hyp, 1):
        row = [i]
        for j, r in enumerate(ref, 1):
            row.append(min(previous[j - 1] + (h != r), previous[j] + 1, row[j - 1] + 1))
        previous = row
    return min(previous)


def preview_stats(records):
    wrong = total = wrong_plain = total_plain = changed = compared = 0.0
    last_errors = last_words = 0
    first_word_at, covered, speech, rewrites = [], 0.0, 0.0, 0
    n = 0
    for r in records:
        if r["clip"] in SLIPS:
            continue
        n += 1
        ref = norm(r["ref"])
        final_text = norm(" ".join(c["text"] for c in r["commands"]))
        line = shown(r)
        end = r["commands"][0]["at"] if r["commands"] else r["speechEnd"] + 0.6
        end = min(end, r["speechEnd"] + 1.0)
        t = r["speechStart"]
        speech += r["speechEnd"] - r["speechStart"]
        first = None
        before = []
        for c in line:
            now = norm(c["confirmed"] + " " + c["uncertain"])
            if c["at"] < end and now and before:
                keep = sum(1 for a, b in zip(before, now) if a == b)
                # Words taken back or changed, not words added (nor words pushed out on the left).
                if len(before) < BAR_WORDS:
                    rewrites += max(0, len(before) - keep)
            before = now or before
        while t < end:
            current = None
            for c in line:
                if c["at"] <= t:
                    current = c
            if current:
                plain_words, tail = norm(current["confirmed"]), norm(current["uncertain"])
                both = plain_words + tail
                if both:
                    if first is None:
                        first = t - r["speechStart"]
                    if t <= r["speechEnd"]:
                        covered += 0.05
                    wrong += best_segment_errors(both, ref)
                    total += len(both)
                    if final_text:
                        changed += best_segment_errors(both, final_text)
                        compared += len(both)
                if plain_words:
                    wrong_plain += best_segment_errors(plain_words, ref)
                    total_plain += len(plain_words)
            t += 0.05
        final = [c for c in line if c["at"] < end and (c["confirmed"] or c["uncertain"])]
        tail_ref = ref[-BAR_WORDS:]
        last = norm(final[-1]["confirmed"] + " " + final[-1]["uncertain"]) if final else []
        last_errors += score.edit_distance(last, tail_ref)
        last_words += len(tail_ref)
        if first is not None:
            first_word_at.append(first)
    return {
        "clips": n,
        "words on screen that are wrong": f"{100 * wrong / total:.1f}%" if total else "nothing shown",
        "words on screen that differ from the final text": f"{100 * changed / compared:.1f}%" if compared else "",
        "wrong among the words shown plainly": f"{100 * wrong_plain / total_plain:.1f}%" if total_plain else "none shown",
        "last words shown, WER": f"{100 * last_errors / last_words:.1f}%" if last_words else "",
        "words rewritten per command": f"{rewrites / max(1, n):.1f}",
        "first words after": f"{1000 * (percentile(first_word_at, 0.5) or 0):.0f} ms" if first_word_at else "",
        "share of speech with words shown": f"{100 * covered / speech:.0f}%" if speech else "",
    }


def text_wer(records):
    errors = words = exact = 0
    for r in records:
        if r["clip"] in SLIPS:
            continue
        ref = norm(r["ref"])
        hyp = norm(" ".join(c["text"] for c in r["commands"]))
        errors += score.edit_distance(hyp, ref)
        words += len(ref)
        exact += hyp == ref
    return f"{100 * errors / words:.1f}%" if words else "", exact


def final_times(records):
    return [1000 * (r["commands"][0]["at"] - r["speechEnd"]) for r in records
            if len(r["commands"]) == 1 and r["commands"][0]["at"] > r["speechEnd"] - 0.1]


def main(argv):
    folders = [a for a in argv if not a.startswith("--")]
    before, after = folders[0], folders[1]
    groups = [("video", "Video through the speakers, no wake word"),
              ("late", "Owner's command, then a video starts talking"),
              ("reopen", "The mic open, then a long video starts, noticed late"),
              ("followup", "Owner's follow-ups, nothing playing"),
              ("headphones", "Owner's follow-ups, something in headphones"),
              ("held", "Owner's follow-ups over music, no wake word"),
              ("wakemusic", "\"Benson, ...\" over music"),
              ("wakevideo", "\"Benson, ...\" over a talking video"),
              ("local", "\"Pause\", \"volume up\", ... over music"),
              ("wake", "\"Benson, ...\" while dormant")]
    print("| Speech | Clips | | Reached the model | Command handed over | WER | Exactly right | Early drafts | Screen warm-ups | Cloud | Words shown |")
    print("|---|---|---|---|---|---|---|---|---|---|---|")
    for key, title in groups:
        for label, folder in (("before", before), ("after", after)):
            rs = load(folder, key)
            if not rs:
                continue
            wer, exact = ("", "") if key == "video" else text_wer(rs)
            print(f"| {title} | {len(rs)} | {label} | {sum(map(reached_model, rs))} | {sum(map(handled, rs))} "
                  f"| {wer} | {exact} | {sum(1 for r in rs if r['drafts'])} | {sum(1 for r in rs if r['warmups'])} "
                  f"| {sum(1 for r in rs if r['cloudCalls'])} "
                  f"| {sum(1 for r in rs if any(c['confirmed'] or c['uncertain'] for c in r['captions']))} |")
    print()
    owner = lambda rs: [r for r in rs if r["clip"].startswith("owner:")]
    voices = lambda rs: [r for r in rs if not r["clip"].startswith("owner:")]
    for title, pick in (("Owner", lambda f: load(f, "followup") + owner(load(f, "wake"))), ("System voices", lambda f: voices(load(f, "wake")))):
        rows = [(label, pick(folder)) for label, folder in (("before", before), ("after", after))]
        rows = [(label, rs) for label, rs in rows if rs]
        if not rows:
            continue
        common = set.intersection(*({(r["group"], r["clip"]) for r in rs} for _, rs in rows))
        rows = [(label, [r for r in rs if (r["group"], r["clip"]) in common]) for label, rs in rows]
        stats = [(label, preview_stats(rs)) for label, rs in rows]
        print(f"**{title}**\n")
        print("| | " + " | ".join(label for label, _ in stats) + " |\n|---|" + "---|" * len(stats))
        for key in stats[0][1]:
            print(f"| {key} | " + " | ".join(str(s[key]) for _, s in stats) + " |")
        # Only the clips both runs have, so an unfinished run is compared with its own clips.
        times = [final_times(rs) for _, rs in rows]
        print("| end of speech to the command, median / p90 | " + " | ".join(
            f"{percentile(t, 0.5):.0f} / {percentile(t, 0.9):.0f} ms ({len(t)})" for t in times) + " |")
        print("| CPU per second of listening | " + " | ".join(
            f"{sum(r['cpuMs'] for r in rs) / sum(r['seconds'] for r in rs):.0f} ms" for _, rs in rows) + " |")
        wers = [text_wer(rs) for _, rs in rows]
        print("| final text, WER (exactly right) | " + " | ".join(f"{w} ({e})" for w, e in wers) + " |")
        print()
    if "--misses" in argv:
        for key, _ in groups:
            for r in load(after, key):
                expected = key not in ("video", "held")
                if handled(r) != expected or (key == "local" and handled(r) and r["commands"] and [plain(c["text"]) for c in r["commands"]] != [r["ref"]]):
                    print(key, r["clip"], "|", r["ref"], "->", [c["text"] for c in r["commands"]], [d["text"] for d in r["drafts"]], r["log"][:4])


if __name__ == "__main__":
    main(sys.argv[1:])
