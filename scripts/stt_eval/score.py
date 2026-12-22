#!/usr/bin/env python3
"""Scores the speech recognition runs behind the speech tests and prints Markdown tables.

Inputs, all in TestData/stt-eval/:
    manifest.json                      the clips (scripts/stt_eval/prepare_data.py)
    results/pipeline.jsonl             VoicePipelineDiagnosisTests (BENSON_DIAG_MODEL=both)
    results/apple-speech-*.jsonl       SpeechEngineEvalTests runs (optional)
    results/parakeet-*.jsonl           SpeechEngineEvalTests runs (optional, for speed and memory)

Usage: python3 scripts/stt_eval/score.py [--out TestData/stt-eval/results/summary.md]
"""

import json
import re
import sys
import unicodedata
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DATA = ROOT / "TestData" / "stt-eval"
RESULTS = DATA / "results"

NUMBER_WORDS = {
    "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
    "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
    "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20, "thirty": 30,
    "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
}
ORDINALS = {"1st": "first", "2nd": "second", "3rd": "third", "4th": "fourth", "5th": "fifth",
            "6th": "sixth", "7th": "seventh", "8th": "eighth", "9th": "ninth", "10th": "tenth"}
CONTRACTIONS = {
    "i'm": "i am", "what's": "what is", "it's": "it is", "that's": "that is", "don't": "do not",
    "i'll": "i will", "you're": "you are", "we're": "we are", "can't": "can not", "cannot": "can not",
    "won't": "will not", "let's": "let us", "i've": "i have", "isn't": "is not", "there's": "there is",
    "he's": "he is", "she's": "she is", "i'd": "i would", "didn't": "did not", "doesn't": "does not",
}
SPELLING = {"colour": "color", "favourite": "favorite", "centre": "center", "theatre": "theater",
            "organise": "organize", "realise": "realize", "summarise": "summarize", "okay": "ok",
            "lo": "lo", "e-mail": "email", "programme": "program", "grey": "gray", "travelling": "traveling"}
WAKE_FORMS = {"benson", "bensen", "bensin", "bentson", "benson's", "vincent", "venson", "penson"}


def words(text):
    """Lowercase words, punctuation removed, numbers as digits, contractions expanded."""
    t = unicodedata.normalize("NFKC", text or "").lower()
    t = t.replace("’", "'")
    t = re.sub(r"\$(\d+)", r"\1 dollars", t)
    t = t.replace("%", " percent")
    t = re.sub(r"(\d+)(st|nd|rd|th)\b", lambda m: ORDINALS.get(m.group(0), m.group(1)), t)
    # twenty-five -> twenty five; other hyphens join ("lo-fi" -> "lofi").
    t = re.sub(r"\b(twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)-(\w+)", r"\1 \2", t)
    t = t.replace("-", "")
    t = re.sub(r"[^\w' ]+", " ", t)
    out = []
    for w in t.split():
        w = w.strip("'")
        if not w:
            continue
        w = SPELLING.get(w, w)
        if w == "dollar":
            w = "dollars"
        out += CONTRACTIONS.get(w, w).split()
    # Spelled numbers to digits: "twenty five" -> 25, "ten" -> 10.
    merged, i = [], 0
    while i < len(out):
        w = out[i]
        if w in NUMBER_WORDS:
            value = NUMBER_WORDS[w]
            if value >= 20 and i + 1 < len(out) and out[i + 1] in NUMBER_WORDS and NUMBER_WORDS[out[i + 1]] < 10:
                value += NUMBER_WORDS[out[i + 1]]
                i += 1
            merged.append(str(value))
        elif w == "hundred" and merged and merged[-1].isdigit():
            merged[-1] = str(int(merged[-1]) * 100)
        else:
            merged.append(w)
        i += 1
    return merged


def edit_distance(a, b):
    if not a:
        return len(b)
    if not b:
        return len(a)
    prev = list(range(len(b) + 1))
    for i in range(1, len(a) + 1):
        cur = [i] + [0] * len(b)
        for j in range(1, len(b) + 1):
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] != b[j - 1]))
        prev = cur
    return prev[-1]


def strip_wake(tokens):
    return tokens[1:] if tokens and tokens[0] in WAKE_FORMS else tokens


class Tally:
    def __init__(self):
        self.errors = self.words = self.n = self.exact = self.first_err = self.names = self.name_miss = 0

    def add(self, ref, hyp, names=()):
        r, h = words(ref), words(hyp)
        if not r or r[0] not in WAKE_FORMS:
            names = [n for n in names if n.lower() != "benson" or "benson" in r]
        e = edit_distance(r, h)
        self.errors += e
        self.words += len(r)
        self.n += 1
        self.exact += e == 0
        if r and (not h or h[0] != r[0]):
            self.first_err += 1
        for name in names:
            parts = words(name)
            if not parts:
                continue
            self.names += 1
            joined = " ".join(h)
            if " ".join(parts) not in joined and "".join(parts) not in "".join(h):
                self.name_miss += 1

    def wer(self):
        return 100.0 * self.errors / max(1, self.words)

    def row(self):
        names = f"{self.name_miss}/{self.names}" if self.names else "-"
        return f"{self.wer():.1f}% | {self.first_err}/{self.n} | {names} | {self.exact}/{self.n}"


def load_jsonl(path):
    rows = []
    if not path.exists():
        return rows
    for line in path.read_text().splitlines():
        if line.strip():
            rows.append(json.loads(line))
    return rows


def quick_pass(manifest):
    """The clips cloud_eval.py sends (without your)."""
    out = []
    for c in manifest.values():
        if c["lang"] != "en":
            continue
        sid = c["id"].split(":")[-1]
        if c["source"] == "voices" and c.get("core") and ((sid.startswith("o") and not sid.startswith("om")) or sid.startswith("c")):
            out.append(c)
        elif c["source"] == "edacc":
            out.append(c)
    return out


def region_group(clip):
    if clip["source"] == "voices":
        return f"Voices {clip['region']}"
    if clip["source"] == "edacc":
        return clip["group"]
    return clip["group"]


def main(argv):
    out_path = RESULTS / "summary.md"
    if "--out" in argv:
        out_path = Path(argv[argv.index("--out") + 1])
    manifest = {c["id"]: c for c in json.loads((DATA / "manifest.json").read_text())["clips"]}
    pipeline_path = Path(argv[argv.index("--pipeline") + 1]) if "--pipeline" in argv else RESULTS / "pipeline.jsonl"
    pipeline = [r for r in load_jsonl(pipeline_path) if not r.get("error")]
    # The Ultra pass of BENSON_DIAG_MODEL=both lands in a second file; merge its stages in.
    ultra_path = pipeline_path.with_name(pipeline_path.stem + "-ultra.jsonl")
    ultra = {(u["clip"], u["scenario"]): u for u in load_jsonl(ultra_path)}
    for r in pipeline:
        u = ultra.get((r["clip"], r["scenario"]))
        if u:
            r["stages"].update(u["stages"])
    apple = {}
    for p in sorted(RESULTS.glob("apple-speech*.jsonl")):
        for r in load_jsonl(p):
            if r.get("type") == "summary" or r.get("condition") != "clean":
                continue
            apple[(r["clip"], r["config"])] = r
    lines = []

    def emit(s=""):
        lines.append(s)

    # Benson's main path per clip: hands-free with the wake word for system voices and for owner clips
    # that start with "Benson"; an open-session follow-up for everything else.
    main_records = {}
    for r in pipeline:
        clip = manifest.get(r["clip"])
        if not clip:
            continue
        wants_wake = clip["source"] == "voices" or clip["ref"].lower().startswith("benson")
        if (wants_wake and r["scenario"] == "wake") or (not wants_wake and r["scenario"] == "followup"):
            main_records[r["clip"]] = r

    def full_ref(clip):
        return clip["ref"]

    def recipe_texts(r, clip):
        """The three recipes, each with the reference it should be scored against."""
        out = {}
        command_ref = r["ref"]
        # Benson today: Ultra with screen words, the Earlybird-first rule on `next`.
        if "ultraFinalNext" in r["stages"]:
            out["Benson today (Ultra, Earlybird rule)"] = (command_ref, r["stages"]["ultraFinalNext"])
        # The dictation recipe hears what was said, wake word included when there was one.
        bare_ref = full_ref(clip) if clip["source"] != "voices" else clip["ref"]
        if "recipe" in r["stages"]:
            out["Dictation recipe (v2, whole utterance)"] = (bare_ref, r["stages"]["recipe"])
        a = apple.get((r["clip"], "matched+context"))
        if a and not a.get("error"):
            out["Apple SpeechTranscriber (region locale, screen words)"] = (bare_ref, a["hyp"])
        return out

    # ---------------------------------------------------------- misreads (owner)
    flagged = {}
    cleared = {}
    for cid, r in main_records.items():
        clip = manifest[cid]
        if clip["source"] != "owner":
            continue
        texts = recipe_texts(r, clip)
        if len(texts) < 3:
            continue
        hyps = {k: strip_wake(words(v[1])) for k, v in texts.items()}
        prompt = strip_wake(words(clip["ref"]))
        keys = list(hyps)
        # A reading slip: the recipes agree with each other (within a fifth of the words) and all differ
        # from the prompt by at least two words and a fifth of it. Two agreeing are enough when the third
        # is the same text cut short (Benson's endpoint ending an aside). A single shared word ("get
        # status", a name) is more likely the same recognition error everywhere and is not flagged, and
        # nor is a wake-word clip whose audio, cut after "Benson", matches the prompt: then all three
        # shared one mistake (an imperative after a name heard as past tense, "Benson switched").
        def dist(a, b):
            return edit_distance(a, b) / max(1, len(a), len(b))
        need = max(2, 0.2 * len(prompt))
        flag_keys = None
        if all(dist(hyps[a], hyps[b]) <= 0.2 for i, a in enumerate(keys) for b in keys[i + 1:]):
            flag_keys = keys
        else:
            for third in keys:
                pair = [k for k in keys if k != third]
                if dist(hyps[pair[0]], hyps[pair[1]]) <= 0.2:
                    t = hyps[third]
                    if t and edit_distance(t, hyps[pair[0]][:len(t)]) <= 1 and len(t) < len(hyps[pair[0]]):
                        flag_keys = pair
        if flag_keys and all(edit_distance(prompt, hyps[k]) >= need for k in flag_keys):
            trimmed = r["stages"].get("trimAtWakeEndClean")
            if trimmed is not None and edit_distance(strip_wake(words(clip["ref"])), words(trimmed)) <= 1:
                cleared[cid] = trimmed
                continue
            medoid = min(flag_keys, key=lambda k: sum(edit_distance(hyps[k], hyps[o]) for o in flag_keys))
            flagged[cid] = (" ".join(prompt), " ".join(hyps[medoid]), texts[medoid][1])

    # ---------------------------------------------------------- headline: three recipes
    emit("## Three recipes, English\n")
    emit("Word error rate, first-word errors, names missed and sentences exactly right. Benson's path is the")
    emit("wake-word scenario for system voices and owner clips that start with \"Benson\", and an open-session")
    emit("follow-up for everything else. Owner reading slips are scored against the recipes' consensus.\n")
    groups = defaultdict(lambda: defaultdict(Tally))
    for cid, r in main_records.items():
        clip = manifest[cid]
        g = "Owner" if clip["source"] == "owner" else ("System voices (all regions)" if clip["source"] == "voices" else "EdAcc (accented humans)")
        for name, (ref, hyp) in recipe_texts(r, clip).items():
            if cid in flagged:
                ref = flagged[cid][1] if not ref.lower().startswith("benson") else "benson " + flagged[cid][1]
                if name.startswith("Benson today"):
                    ref = flagged[cid][1]
            groups[g][name].add(ref, hyp, clip.get("names", []))
    for g in ["System voices (all regions)", "EdAcc (accented humans)", "Owner"]:
        if g not in groups:
            continue
        emit(f"**{g}**\n")
        emit("| Recipe | WER | First word wrong | Names missed | Exactly right |")
        emit("|---|---|---|---|---|")
        for name, t in groups[g].items():
            emit(f"| {name} | {t.row()} |")
        emit()

    # ---------------------------------------------------------- per region / accent
    emit("## By region and accent (WER)\n")
    by = defaultdict(lambda: defaultdict(Tally))
    for cid, r in main_records.items():
        clip = manifest[cid]
        if clip["source"] == "owner":
            continue
        for name, (ref, hyp) in recipe_texts(r, clip).items():
            by[region_group(clip)][name].add(ref, hyp, clip.get("names", []))
    names = ["Benson today (Ultra, Earlybird rule)", "Dictation recipe (v2, whole utterance)",
             "Apple SpeechTranscriber (region locale, screen words)"]
    emit("| Group | Clips | Benson today | Dictation recipe | Apple |")
    emit("|---|---|---|---|---|")
    for g in sorted(by):
        cells = [f"{by[g][n].wer():.1f}%" if by[g][n].n else "-" for n in names]
        n = max(by[g][x].n for x in names if by[g][x].n) if any(by[g][x].n for x in names) else 0
        emit(f"| {g} | {n} | " + " | ".join(cells) + " |")
    emit()

    # ---------------------------------------------------------- engines alone, every English clip
    engine_runs = {}
    summaries = {}
    for p in sorted(RESULTS.glob("parakeet-*.jsonl")) + sorted(RESULTS.glob("apple-speech*.jsonl")) + sorted(RESULTS.glob("cloud-*.jsonl")):
        for r in load_jsonl(p):
            if r.get("type") == "summary":
                summaries[(r["engine"], r.get("config", ""))] = r
                continue
            if r.get("condition") != "clean" or r.get("error"):
                continue
            engine_runs[(r["engine"], r["config"], r["clip"])] = r
    configs = [("parakeet-v2", "plain", "Parakeet v2"), ("parakeet-ultra", "plain", "Ultra"),
               ("parakeet-ultra", "screen", "Ultra + screen words"), ("apple-speech", "matched+context", "Apple, region + screen words")]
    for engine in sorted({e for e, _, _ in engine_runs if e.startswith("cloud:")}):
        config = next(c for e, c, _ in engine_runs if e == engine)
        configs.append((engine, config, f"Cloud {engine[6:]}"))
    def engine_table(title, labels, note):
        """WER per group on the clips every listed engine has (so the columns compare like with like)."""
        have = defaultdict(set)
        for (engine, config, cid), r in engine_runs.items():
            label = next((l for e, c, l in configs if e == engine and c == config), None)
            if label in labels:
                have[label].add(cid)
        if not have:
            return
        common = set.intersection(*(have[l] for l in labels if l in have))
        common = {c for c in common if c in manifest and manifest[c]["lang"] == "en"}
        if not common:
            return
        by_group = defaultdict(lambda: defaultdict(Tally))
        for (engine, config, cid), r in engine_runs.items():
            label = next((l for e, c, l in configs if e == engine and c == config), None)
            if label not in labels or cid not in common:
                continue
            clip = manifest[cid]
            if clip["source"] == "voices":
                g = f"Voices {clip['region']}" + ("" if clip.get("core") else " (other installed voices)")
            elif clip["source"] == "edacc":
                g = "EdAcc, all accents"
            else:
                g = "Owner"
            ref = clip["ref"]
            if cid in flagged:
                ref = ("benson " if clip["ref"].lower().startswith("benson") else "") + flagged[cid][1]
            for key in (g, "All"):
                by_group[key][label].add(ref, r["hyp"], clip.get("names", []))
        emit(f"### {title}\n")
        emit(note + f" {len(common)} clips.\n")
        emit("| Group | " + " | ".join(labels) + " |")
        emit("|---|" + "---|" * len(labels))
        for g in sorted(by_group, key=lambda x: (x == "All", x)):
            emit(f"| {g} | " + " | ".join(f"{by_group[g][l].wer():.1f}%" if by_group[g][l].n else "-" for l in labels) + " |")
        emit()
        emit("| Engine (all clips above) | WER | First word wrong | Names missed | Exactly right |")
        emit("|---|---|---|---|---|")
        for l in labels:
            t = by_group["All"][l]
            if t.n:
                emit(f"| {l} | {t.row()} |")
        emit()

    if engine_runs:
        emit("## Engines alone on whole clips (no Benson pipeline)\n")
        local_labels = ["Parakeet v2", "Ultra", "Ultra + screen words", "Apple, region + screen words"]
        engine_table("Local engines, every English clip", local_labels,
                     "All installed English system voices, the EdAcc clips and your own recordings.")
        cloud_labels = [l for e, c, l in configs if e.startswith("cloud:")]
        quick = {c["id"] for c in quick_pass(manifest)}
        cloud_full = [l for l in cloud_labels
                      if len({cid for (e, c, cid) in engine_runs if f"Cloud {e[6:]}" == l and cid in quick}) >= 0.9 * len(quick)]
        if cloud_full:
            engine_table("Local and cloud engines, the quick-pass clips", local_labels + cloud_full,
                         "Six core system voices on commands.json and the corpus 'complete' sentences, and the EdAcc clips.")

        emit("Speed and memory (per clip, after the endpoint; memory of this process and of the whole Mac):\n")
        emit("| Engine | Median ms | p90 ms | CPU ms median | App footprint added (peak) | Wired memory added, whole Mac (peak) | Download |")
        emit("|---|---|---|---|---|---|---|")
        for engine, config, label in configs:
            ms = sorted(r["ms"] for (e, c, _), r in engine_runs.items() if e == engine and c == config)
            cpu = sorted(r["cpuMs"] for (e, c, _), r in engine_runs.items() if e == engine and c == config)
            if not ms:
                continue
            summ = summaries.get((engine, "" if engine.startswith("parakeet") else config), {})
            foot = wired = None
            if "footprintBeforeMB" in summ:
                foot = summ.get("footprintPeakMB", summ.get("footprintAfterMB", 0)) - summ["footprintBeforeMB"]
            if "wiredBeforeMB" in summ:
                wired = summ.get("wiredPeakMB", summ.get("wiredLoadedMB", 0)) - summ["wiredBeforeMB"]
            dl = summ.get("downloadMB")
            emit(f"| {label} | {ms[len(ms) // 2]} | {ms[int(len(ms) * 0.9)]} | {cpu[len(cpu) // 2]} | "
                 f"{f'{foot:+.0f} MB' if foot is not None else '-'} | {f'{wired:+.0f} MB' if wired is not None else '-'} | {f'{dl:.0f} MB' if dl else 'system'} |")
        emit()

    # ---------------------------------------------------------- where words get lost
    emit("## Where words get lost (same audio, stage by stage)\n")
    stage_names = [
        ("recipe", "Dictation recipe: v2, key-down to key-up, FluidAudio resampler", "bare"),
        ("appCapture", "Same span through Benson's tap converter and 85 Hz high-pass", "bare"),
        ("appCaptureAGC", "+ Benson's gain control (pcm16ToFloat)", "bare"),
        ("windowClean", "+ Benson's window (wake, pre-roll, endpoint) and wake-word text strip, v2", "cmd"),
        ("finalNext", "+ Earlybird-first rule (next), v2", "cmd"),
        ("ultraWindowClean", "Benson's window with Ultra + screen words", "cmd"),
        ("ultraFinalNext", "+ Earlybird-first rule (next) = Benson today", "cmd"),
        ("ultraFinalGate96", "+ the >= 0.96 Earlybird gate (benson-fast-accurate) instead", "cmd"),
        ("earlybird", "Earlybird alone", "cmd"),
    ]
    labels_src = {"voices": "System voices", "edacc": "EdAcc speakers", "owner": "Owner"}
    for scen, src in [("wake", "voices"), ("wake", "owner"), ("followup", "owner"), ("followup", "edacc")]:
        recs = [r for r in pipeline if r["scenario"] == scen and r["clip"] in manifest and r["clip"] not in flagged
                and manifest[r["clip"]]["source"] == src]
        if not recs:
            continue
        what = "with the wake word" if scen == "wake" else "open-session follow-up, no wake word"
        emit(f"**{labels_src[src]}, {what}** ({len(recs)} utterances)\n")
        emit("| Stage | WER | First word wrong | Names missed | Exactly right |")
        emit("|---|---|---|---|---|")
        for key, label, which in stage_names:
            t = Tally()
            for r in recs:
                if key not in r["stages"]:
                    continue
                clip = manifest[r["clip"]]
                ref = r["ref"] if which == "cmd" else (clip["ref"] if clip["source"] != "voices" else clip["ref"])
                t.add(ref, r["stages"][key], clip.get("names", []))
            if t.n:
                emit(f"| {label} | {t.row()} |")
        emit()

    # ---------------------------------------------------------- the Earlybird gates
    emit("## Earlybird-only finals\n")
    emit("| Rule | Commands where Parakeet was skipped | ... and Earlybird's text was wrong | Share of all commands shipped wrong by the skip |")
    emit("|---|---|---|---|")
    for rule, label in [("next", "next: skip only short commands at >= 0.98"), ("gate96", "benson-fast-accurate: skip at >= 0.96 without name risk")]:
        recs = [r for r in pipeline if r["scenario"] in ("wake", "followup") and r["clip"] in manifest and r["clip"] not in flagged]
        skipped = [r for r in recs if r["refined"].get(rule) is False]
        wrong = [r for r in skipped if edit_distance(words(r["ref"]), words(r["stages"].get("earlybird", ""))) > 0]
        emit(f"| {label} | {len(skipped)}/{len(recs)} | {len(wrong)}/{len(skipped) or 1} | {100.0 * len(wrong) / max(1, len(recs)):.1f}% |")
    emit()
    examples = [r for r in pipeline if r["refined"].get("gate96") is False and r["scenario"] in ("wake", "followup")
                and edit_distance(words(r["ref"]), words(r["stages"].get("earlybird", ""))) > 0][:12]
    if examples:
        emit("Examples the 0.96 gate would ship (said -> Earlybird final):\n")
        for r in examples:
            emit(f"- \"{r['ref']}\" -> \"{r['stages'].get('earlybird', '')}\" (Earlybird min confidence {r.get('earlybirdMinConf') or 0:.2f})")
        emit()

    # ---------------------------------------------------------- endpoint cuts
    emit("## Commands ended at a pause (Smart Turn and the silence timers)\n")
    emit("| Speech | Utterances | Window ends > 0.3 s before the speech | Median audio cut when it does |")
    emit("|---|---|---|---|")
    for scen, src in [("wake", "voices"), ("wake", "owner"), ("followup", "owner"), ("followup", "edacc")]:
        recs = [r for r in pipeline if r["scenario"] == scen and r["clip"] in manifest and manifest[r["clip"]]["source"] == src]
        if not recs:
            continue
        cut = sorted(r["tailLostMs"] for r in recs if r["tailLostMs"] > 300)
        med = f"{cut[len(cut) // 2] / 1000:.1f} s" if cut else "-"
        emit(f"| {labels_src[src]}, {scen} | {len(recs)} | {len(cut)} ({100 * len(cut) / len(recs):.0f}%) | {med} |")
    emit()
    cuts = [r for r in pipeline if r["tailLostMs"] > 1000 and r["scenario"] in ("wake", "followup")]
    if cuts:
        emit("Examples (said -> what Benson acted on, the rest arrives as a second command):\n")
        for r in sorted(cuts, key=lambda r: (manifest[r["clip"]]["source"] != "owner", r["clip"]))[:8]:
            emit(f"- \"{r['ref']}\" -> \"{r['stages'].get('ultraFinalNext', '')}\" ({r['commitReason']})")
        emit()

    # ---------------------------------------------------------- clipped onsets after a reply
    emit("## Speaking right after Benson's spoken reply\n")
    emit("The microphone stays muted until 360 ms after a reply's audio ends. `reply200` = the user starts 200 ms after")
    emit("the reply; `replyfix200` = the same, with the ring buffer kept recording through the echo tail.\n")
    emit("| Scenario | Utterances | Onset lost (median ms) | WER Benson today | First word wrong, Benson today | WER v2 always | First word wrong, v2 always |")
    emit("|---|---|---|---|---|---|---|")
    for scen in sorted({r["scenario"] for r in pipeline if r["scenario"].startswith("reply")}):
        recs = [r for r in pipeline if r["scenario"] == scen and r["clip"] not in flagged]
        if not recs:
            continue
        lost = sorted(r["onsetLostMs"] for r in recs)
        t_today, t_v2 = Tally(), Tally()
        for r in recs:
            t_today.add(r["ref"], r["stages"].get("ultraFinalNext", ""))
            t_v2.add(r["ref"], r["stages"].get("finalAlways", ""))
        emit(f"| {scen} | {len(recs)} | {lost[len(lost) // 2]} | {t_today.wer():.1f}% | {t_today.first_err}/{t_today.n} | "
             f"{t_v2.wer():.1f}% | {t_v2.first_err}/{t_v2.n} |")
    emit()

    # ---------------------------------------------------------- wake-word trimming
    trims = [r for r in pipeline if r["scenario"] == "wake" and "trimAtWakeEndClean" in r["stages"] and r["clip"] not in flagged]
    if trims:
        emit("## Wake-word trimming (v2, wake scenario)\n")
        emit("| Text handed on | WER | First word wrong |")
        emit("|---|---|---|")
        for key, label in [("windowClean", "Whole window, wake word stripped from the text (today)"),
                           ("trimAtWakeEndClean", "Audio cut where Parakeet's timings end the wake word"),
                           ("trimEarly120Clean", "Audio cut 120 ms early (inside the wake word)"),
                           ("trimLate150Clean", "Audio cut 150 ms late (into the command)")]:
            t = Tally()
            for r in trims:
                t.add(r["ref"], r["stages"].get(key, ""))
            emit(f"| {label} | {t.wer():.1f}% | {t.first_err}/{t.n} |")
        emit()

    # ---------------------------------------------------------- owner detail
    owner = [(cid, r) for cid, r in main_records.items() if manifest[cid]["source"] == "owner"]
    if owner:
        emit("## Your own voice\n")
        emit(f"Region {manifest[owner[0][0]]['region']}. Clips flagged as reading slips (all three recipes agree with each other, not with the prompt):\n")
        if flagged:
            for cid, (prompt, consensus, raw) in sorted(flagged.items()):
                emit(f"- {cid.split(':')[-1]}: prompt \"{prompt}\", the recipes heard \"{consensus}\"")
        else:
            emit("- none")
        for cid, trimmed in sorted(cleared.items()):
            emit(f"- not a slip, {cid.split(':')[-1]}: all three heard the same wrong text, but the audio cut after the wake word gives \"{trimmed}\"")
        emit()
        emit("| Recipe | All clips vs prompt | Without flagged clips | Flagged clips vs consensus |")
        emit("|---|---|---|---|")
        for name in names:
            t_all, t_clean, t_flag = Tally(), Tally(), Tally()
            for cid, r in owner:
                texts = recipe_texts(r, manifest[cid])
                if name not in texts:
                    continue
                ref, hyp = texts[name]
                t_all.add(ref, hyp)
                if cid in flagged:
                    cref = flagged[cid][1] if name.startswith("Benson") else (("benson " if ref.lower().startswith("benson") else "") + flagged[cid][1])
                    t_flag.add(cref, hyp)
                else:
                    t_clean.add(ref, hyp)
            emit(f"| {name} | {t_all.wer():.1f}% ({t_all.n}) | {t_clean.wer():.1f}% ({t_clean.n}) | {t_flag.wer():.1f}% ({t_flag.n}) |")
        emit()
        emit("Owner clip by clip (prompt / Benson today / dictation recipe / Apple):\n")
        for cid, r in sorted(owner):
            texts = recipe_texts(r, manifest[cid])
            row = " / ".join(texts[n][1] if n in texts else "-" for n in names)
            emit(f"- {cid.split(':')[-1]}{' (flagged)' if cid in flagged else ''}: \"{manifest[cid]['ref']}\" / {row}")
        emit()

    text = "\n".join(lines)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(text)
    print(text)


if __name__ == "__main__":
    main(sys.argv[1:])
