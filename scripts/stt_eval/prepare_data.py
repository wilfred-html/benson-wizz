#!/usr/bin/env python3
"""Builds the speech recognition evaluation set behind the speech tests.

Everything is written to TestData/stt-eval/ (git-ignored):

    clips/<source>/<id>.wav   16 kHz mono 16-bit PCM
    noise/cafe.wav            DEMAND cafeteria noise, one channel (CC BY 4.0)
    manifest.json             one entry per clip (reference text, language, locale, group, names)

Steps, each skipping work already on disk:

    voices    Benson's command corpus and commands.json, spoken by the installed system voices
    edacc     EdAcc test split: conversational English with many accents (CC BY-SA 4.0)
    vctk      VCTK: read English by regional British, Irish and Indian speakers (CC BY 4.0)
    fleurs    FLEURS: read speech in es, fr, de, pt, hi, zh, ja, ar (CC BY 4.0)
    noise     DEMAND cafeteria noise for the noisy conditions
    manifest  writes manifest.json from what is on disk, adding TestData/owner-voice/ if it exists

Usage:  python3 scripts/stt_eval/prepare_data.py [step ...]     (no step = all)
        python3 scripts/stt_eval/prepare_data.py clean          (deletes the downloads, keeps owner-voice)

`say` needs the macOS speech synthesis service, so run this from a normal Terminal.
Only the Python standard library and macOS's own `say` and `afconvert` are used.
"""

import hashlib
import json
import os
import random
import re
import shutil
import subprocess
import sys
import tarfile
import time
import urllib.parse
import urllib.request
import wave
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
DATA = ROOT / "TestData" / "stt-eval"
CLIPS = DATA / "clips"
OWNER = ROOT / "TestData" / "owner-voice"
CORPUS = ROOT / "Resources" / "Shared" / "voice-regression-corpus.json"
COMMANDS = HERE / "commands.json"

HF_ROWS = "https://datasets-server.huggingface.co/filter"
UA = {"User-Agent": "stt-eval/1.0"}

# Names the screen would show for the regression corpus sentences (same list as
# VoiceModelMeasurementTests.screenNames, so the counts stay comparable).
CORPUS_NAMES = {
    "youtube": "YouTube", "github": "GitHub", "safari": "Safari", "spotify": "Spotify",
    "slack": "Slack", "lisbon": "Lisbon", "sarah": "Sarah", "amazon": "Amazon", "marvel": "Marvel",
    "numbers": "Numbers", "notes": "Notes", "lofi": "Lofi", "benson": "Benson",
}

# Novelty voices that do not sound like a person.
NOVELTY = {"Albert", "Bad News", "Bahh", "Bells", "Boing", "Bubbles", "Cellos", "Wobble", "Good News",
           "Jester", "Organ", "Superstar", "Trinoids", "Whisper", "Zarvox"}

# One or two voices per English region speak every sentence and get the noisy conditions;
# the other English voices speak the commands.json list.
CORE_VOICES = ["Samantha", "Daniel", "Karen", "Moira", "Tessa", "Rishi", "Aman"]

OTHER_LANG_VOICES = {
    "es": [("Mónica", "es-ES"), ("Paulina", "es-MX")],
    "fr": [("Thomas", "fr-FR"), ("Amélie", "fr-CA")],
    "de": [("Anna", "de-DE"), ("Flo (German (Germany))", "de-DE")],
    "pt": [("Luciana", "pt-BR"), ("Joana", "pt-PT")],
    "zh": [("Tingting", "zh-CN"), ("Flo (Chinese (China mainland))", "zh-CN")],
    "ja": [("Kyoko", "ja-JP"), ("Flo (Japanese (Japan))", "ja-JP")],
    "hi": [("Lekha", "hi-IN")],
    "ar": [("Majed", "ar-SA")],
}

# EdAcc accent label -> (group name, the macOS region a speaker like this would likely have)
EDACC_GROUPS = {
    "Mainstream US English": ("US", "en-US"),
    "Southern British English": ("Southern British", "en-GB"),
    "Scottish English": ("Scottish", "en-GB"),
    "Irish English": ("Irish", "en-IE"),
    "Indian English": ("Indian", "en-IN"),
    "Nigerian English": ("Nigerian", "en-NG"),
    "Kenyan English": ("Kenyan", "en-KE"),
    "Ghanain English": ("Ghanaian", "en-GH"),
    "Jamaican English": ("Jamaican", "en-JM"),
    "Spanish": ("Spanish L1", "en-US"),
    "Latin American": ("Latin American L1", "en-US"),
    "Vietnamese": ("Vietnamese L1", "en-US"),
    "Chinese": ("Chinese L1", "en-US"),
    "Indonesian": ("Indonesian L1", "en-US"),
    "Italian": ("Italian L1", "en-US"),
    "Israeli": ("Hebrew L1", "en-US"),
    "Romanian": ("Romanian L1", "en-US"),
    "Lithuanian": ("Lithuanian L1", "en-US"),
}
EDACC_PER_GROUP = 10

VCTK_GROUPS = {
    "English": ("English (England)", "en-GB"),
    "Scottish": ("Scottish", "en-GB"),
    "Welsh": ("Welsh", "en-GB"),
    "Irish": ("Irish", "en-IE"),
    "NorthernIrish": ("Northern Irish", "en-GB"),
    "Indian": ("Indian", "en-IN"),
}
VCTK_PER_GROUP = 20

FLEURS_LANGS = {
    "es": ("es_419", "es-MX"), "fr": ("fr_fr", "fr-FR"), "de": ("de_de", "de-DE"), "pt": ("pt_br", "pt-BR"),
    "hi": ("hi_in", "hi-IN"), "zh": ("cmn_hans_cn", "zh-CN"), "ja": ("ja_jp", "ja-JP"), "ar": ("ar_eg", "ar-SA"),
}
FLEURS_PER_LANG = 30


def log(msg):
    print(msg, flush=True)


def slug(text):
    return re.sub(r"[^A-Za-z0-9]+", "-", text).strip("-")


def retrying(fn, attempts=5):
    for i in range(attempts):
        try:
            return fn()
        except Exception as exc:  # flaky proxies cut responses short now and then
            if i == attempts - 1:
                raise
            log(f"  retry after {type(exc).__name__}: {exc}")
            time.sleep(2 * (i + 1))


def fetch_json(url, timeout=120):
    def once():
        req = urllib.request.Request(url, headers=UA)
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.loads(resp.read())
    return retrying(once)


def download(url, dest, timeout=300):
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + ".part")

    def once():
        req = urllib.request.Request(url, headers=UA)
        with urllib.request.urlopen(req, timeout=timeout) as resp, open(tmp, "wb") as out:
            shutil.copyfileobj(resp, out)
    retrying(once)
    tmp.rename(dest)


def to_16k_mono(src, dest):
    """Any format AudioToolbox reads (wav, flac, mp3) -> 16 kHz mono 16-bit WAV."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(src), str(dest)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def wav_seconds(path):
    try:
        with wave.open(str(path)) as w:
            return w.getnframes() / float(w.getframerate())
    except Exception:
        return 0.0


def stable_shuffle(items, key):
    rnd = random.Random(int(hashlib.sha1(key.encode()).hexdigest()[:8], 16))
    items = list(items)
    rnd.shuffle(items)
    return items


# ---------------------------------------------------------------- voices

def installed_voices():
    out = subprocess.run(["say", "-v", "?"], capture_output=True, text=True, check=True).stdout
    voices = []
    for line in out.splitlines():
        m = re.match(r"^(.+?)\s+([a-z]{2,3}_[A-Z0-9]{2,3})\s+#", line)
        if m:
            voices.append((m.group(1).strip(), m.group(2).replace("_", "-")))
    return voices


def corpus_sentences():
    corpus = json.loads(CORPUS.read_text())
    seen, out = set(), []

    def add(text, sid):
        t = text.strip()
        if len(re.findall(r"[A-Za-z0-9']+", t)) < 2 or t.lower() in seen:
            return
        seen.add(t.lower())
        names = []
        for w in re.findall(r"[A-Za-z']+", t.lower()):
            if w in CORPUS_NAMES and CORPUS_NAMES[w] not in names:
                names.append(CORPUS_NAMES[w])
        out.append({"sid": sid, "text": t, "names": names})

    for x in corpus["wakePositives"]:
        if x.get("speak", True):
            add(x["text"], x["id"])
    for x in corpus["wakeNegatives"]:
        if x.get("speak", True):
            add(x["text"], x["id"])
    for x in corpus["utterances"]:
        add(x["text"], x["id"])
    # Prefixes that cannot collide with the corpus utterance ids (c, d, i, t, m, x).
    for i, t in enumerate(corpus["sideConversation"]):
        add(t, f"sc{i + 1:02d}")
    for i, t in enumerate(corpus["openMicCommands"]):
        add(t, f"om{i + 1:02d}")
    return out


def say_to_wav(text, voice, dest):
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(".part.wav")
    subprocess.run(["say", "-v", voice, "-o", str(tmp), "--data-format=LEI16@16000", text],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
    if wav_seconds(tmp) < 0.3:
        tmp.unlink(missing_ok=True)
        raise RuntimeError(f"say produced no audio for {voice} (run outside any sandbox)")
    tmp.rename(dest)


def step_voices():
    commands = json.loads(COMMANDS.read_text())
    owner_list = [{"sid": c["id"], "text": c["text"], "names": c["names"]} for c in commands["en"]]
    corpus = corpus_sentences()
    voices = installed_voices()
    english = [(n, l) for n, l in voices if l.startswith("en-") and n not in NOVELTY]
    available = {n for n, _ in voices}
    entries = []
    for name, locale in english:
        core = name in CORE_VOICES
        sentences = corpus + owner_list if core else owner_list + corpus[:8]
        for s in sentences:
            cid = f"voice:{slug(name)}:{s['sid']}"
            dest = CLIPS / "voices" / f"{slug(name)}__{s['sid']}.wav"
            if not dest.exists():
                say_to_wav(s["text"], name, dest)
            entries.append({
                "id": cid, "path": str(dest.relative_to(DATA)), "ref": s["text"], "lang": "en",
                "locale": locale, "region": locale, "source": "voices",
                "group": f"voice {locale}", "speaker": name, "core": core,
                "names": s["names"], "kind": "command" if s["sid"].startswith("o") else "corpus",
            })
        log(f"voices: {name} ({locale}) {len(sentences)} sentences")
    for lang, vlist in OTHER_LANG_VOICES.items():
        for name, locale in vlist:
            if name not in available:
                log(f"voices: {name} not installed, skipped")
                continue
            for c in commands[lang]:
                cid = f"voice:{slug(name)}:{c['id']}"
                dest = CLIPS / "voices" / f"{slug(name)}__{c['id']}.wav"
                if not dest.exists():
                    say_to_wav(c["text"], name, dest)
                entries.append({
                    "id": cid, "path": str(dest.relative_to(DATA)), "ref": c["text"], "lang": lang,
                    "locale": locale, "region": locale, "source": "voices",
                    "group": f"voice {locale}", "speaker": name, "core": True,
                    "names": c["names"], "kind": "command",
                })
            log(f"voices: {name} ({locale}) {len(commands[lang])} sentences")
    (DATA / "voices.json").write_text(json.dumps(entries, ensure_ascii=False, indent=0))


# ---------------------------------------------------------------- Hugging Face datasets-server

def hf_filter(dataset, split, where, offset, length=100, config="default"):
    q = urllib.parse.urlencode({"dataset": dataset, "config": config, "split": split,
                                "where": where, "offset": offset, "length": length})
    return fetch_json(f"{HF_ROWS}?{q}")


def clean_edacc_text(text):
    if re.search(r"<[^>]*>|\[[^\]]*\]", text):
        return None
    t = re.sub(r"\s+", " ", text).strip()
    return t.lower() if t else None


def step_edacc():
    entries = []
    for accent, (group, region) in EDACC_GROUPS.items():
        candidates = []
        offset = 0
        while offset < 1400 and len(candidates) < EDACC_PER_GROUP * 4:
            page = hf_filter("edinburghcstr/edacc", "test", f"\"accent\"='{accent}'", offset)
            rows = page.get("rows", [])
            if not rows:
                break
            for r in rows:
                row = r["row"]
                text = clean_edacc_text(row["text"])
                if not text:
                    continue
                n = len(text.split())
                if 5 <= n <= 30:
                    candidates.append((r["row_idx"], row, text))
            offset += len(rows)
        picked, per_speaker = [], {}
        ordered = stable_shuffle(candidates, accent)
        # Clips already on disk first, so a rerun downloads nothing new.
        ordered.sort(key=lambda c: not (CLIPS / "edacc" / f"{c[0]}.wav").exists())
        for idx, row, text in ordered:
            if per_speaker.get(row["speaker"], 0) >= 8:
                continue
            dest = CLIPS / "edacc" / f"{idx}.wav"
            if not dest.exists():
                raw = CLIPS / "edacc" / f"{idx}.src.wav"
                try:
                    download(row["audio"][0]["src"], raw)
                    to_16k_mono(raw, dest)
                finally:
                    raw.unlink(missing_ok=True)
            secs = wav_seconds(dest)
            if not (1.5 <= secs <= 14.5):
                dest.unlink(missing_ok=True)
                continue
            per_speaker[row["speaker"]] = per_speaker.get(row["speaker"], 0) + 1
            picked.append({
                "id": f"edacc:{idx}", "path": str(dest.relative_to(DATA)), "ref": text, "lang": "en",
                "locale": region, "region": region, "source": "edacc", "group": f"EdAcc {group}",
                "speaker": row["speaker"], "core": True,
                "names": [], "kind": "conversation", "accent": row.get("raw_accent") or accent,
                "l1": row.get("l1"),
            })
            if len(picked) >= EDACC_PER_GROUP:
                break
        log(f"edacc: {group} {len(picked)} clips")
        entries += picked
    (DATA / "edacc.json").write_text(json.dumps(entries, ensure_ascii=False, indent=0))


def proper_nouns(text):
    """Capitalised words that are not sentence-initial: a stand-in for names in read speech."""
    words = re.findall(r"[^\s]+", text)
    out = []
    for i, w in enumerate(words):
        core = re.sub(r"^[^\w]+|[^\w]+$", "", w)
        if not core or not core[0].isupper() or core.isupper() and len(core) <= 1:
            continue
        sentence_start = i == 0 or re.search(r"[.!?]$", words[i - 1])
        if sentence_start or core in ("I", "I'm", "I'll", "I've", "I'd"):
            continue
        if core not in out:
            out.append(core)
    return out


def step_vctk():
    entries = []
    for accent, (group, region) in VCTK_GROUPS.items():
        candidates = []
        offset = 0
        while offset < 3000 and len(candidates) < VCTK_PER_GROUP * 8:
            page = hf_filter("sanchit-gandhi/vctk", "train", f"\"accent\"='{accent}'", offset)
            rows = page.get("rows", [])
            if not rows:
                break
            for r in rows:
                row = r["row"]
                if "mic1" not in row["file"]:
                    continue
                n = len(row["text"].split())
                if 5 <= n <= 30 and row["text_id"] not in ("001", "002", "003", "004", "005"):
                    candidates.append((r["row_idx"], row))
            offset += len(rows)
        picked, per_speaker, texts = [], {}, set()
        for idx, row in stable_shuffle(candidates, accent):
            if per_speaker.get(row["speaker_id"], 0) >= 4 or row["text"] in texts:
                continue
            dest = CLIPS / "vctk" / f"{row['speaker_id']}_{row['text_id']}.wav"
            if not dest.exists():
                raw = CLIPS / "vctk" / f"{idx}.src.flac"
                try:
                    download(row["audio"][0]["src"], raw)
                    to_16k_mono(raw, dest)
                finally:
                    raw.unlink(missing_ok=True)
            per_speaker[row["speaker_id"]] = per_speaker.get(row["speaker_id"], 0) + 1
            texts.add(row["text"])
            picked.append({
                "id": f"vctk:{row['speaker_id']}_{row['text_id']}", "path": str(dest.relative_to(DATA)),
                "ref": row["text"], "lang": "en", "locale": region, "region": region, "source": "vctk",
                "group": f"VCTK {group}", "speaker": row["speaker_id"], "core": len(picked) < VCTK_PER_GROUP // 2,
                "names": proper_nouns(row["text"]), "kind": "read", "accent": row.get("region") or accent,
            })
            if len(picked) >= VCTK_PER_GROUP:
                break
        log(f"vctk: {group} {len(picked)} clips")
        entries += picked
    (DATA / "vctk.json").write_text(json.dumps(entries, ensure_ascii=False, indent=0))


# ---------------------------------------------------------------- FLEURS (stream the start of the tar)

def step_fleurs():
    entries = []
    base = "https://huggingface.co/datasets/google/fleurs/resolve/main/data"
    for lang, (cfg, locale) in FLEURS_LANGS.items():
        tsv_path = CLIPS / "fleurs" / f"{cfg}.test.tsv"
        if not tsv_path.exists():
            download(f"{base}/{cfg}/test.tsv", tsv_path)
        meta = {}
        for line in tsv_path.read_text(encoding="utf-8").splitlines():
            cols = line.split("\t")
            if len(cols) >= 7:
                meta[cols[1]] = {"sid": cols[0], "raw": cols[2], "norm": cols[3], "gender": cols[-1]}
        have = sorted((CLIPS / "fleurs" / cfg).glob("*.wav")) if (CLIPS / "fleurs" / cfg).exists() else []
        if len(have) < FLEURS_PER_LANG:
            req = urllib.request.Request(f"{base}/{cfg}/audio/test.tar.gz", headers=UA)
            seen_sentences = set(meta[p.stem + ".wav"]["sid"] for p in have if p.stem + ".wav" in meta)
            got = len(have)
            with urllib.request.urlopen(req, timeout=300) as resp:
                with tarfile.open(fileobj=resp, mode="r|gz") as tar:
                    for member in tar:
                        if not member.isfile():
                            continue
                        name = os.path.basename(member.name)
                        info = meta.get(name)
                        if not info or info["sid"] in seen_sentences:
                            continue
                        data = tar.extractfile(member).read()
                        raw = CLIPS / "fleurs" / cfg / (name + ".src")
                        raw.parent.mkdir(parents=True, exist_ok=True)
                        raw.write_bytes(data)
                        dest = CLIPS / "fleurs" / cfg / name
                        to_16k_mono(raw, dest)
                        raw.unlink()
                        secs = wav_seconds(dest)
                        if not (1.5 <= secs <= 14.5):
                            dest.unlink(missing_ok=True)
                            continue
                        seen_sentences.add(info["sid"])
                        got += 1
                        if got >= FLEURS_PER_LANG:
                            break
        for wav in sorted((CLIPS / "fleurs" / cfg).glob("*.wav"))[:FLEURS_PER_LANG]:
            info = meta.get(wav.name)
            if not info:
                continue
            entries.append({
                "id": f"fleurs:{cfg}:{wav.stem}", "path": str(wav.relative_to(DATA)), "ref": info["raw"],
                "refNormalized": info["norm"], "lang": lang, "locale": locale, "region": locale,
                "source": "fleurs", "group": f"FLEURS {lang}", "speaker": f"{cfg}-{info['gender']}",
                "core": True, "names": proper_nouns(info["raw"]) if lang in ("es", "fr", "de", "pt") else [],
                "kind": "read",
            })
        log(f"fleurs: {lang} {sum(1 for e in entries if e['lang'] == lang)} clips")
    (DATA / "fleurs.json").write_text(json.dumps(entries, ensure_ascii=False, indent=0))


# ---------------------------------------------------------------- noise

def step_noise():
    dest = DATA / "noise" / "cafe.wav"
    if dest.exists():
        log("noise: cafe.wav present")
        return
    zpath = DATA / "noise" / "PCAFETER_16k.zip"
    if not zpath.exists():
        download("https://zenodo.org/api/records/1227121/files/PCAFETER_16k.zip/content", zpath, timeout=900)
    with zipfile.ZipFile(zpath) as z:
        member = next(n for n in z.namelist() if n.endswith("ch01.wav"))
        dest.write_bytes(z.read(member))
    zpath.unlink()
    log(f"noise: cafe.wav {wav_seconds(dest):.0f} s")


# ---------------------------------------------------------------- manifest

def owner_entries():
    """Your own recordings (scripts/record_commands.swift): a 16 kHz copy for the engines, the original for the pipeline."""
    manifest = OWNER / "manifest.json"
    if not manifest.exists():
        return []
    items = json.loads(manifest.read_text())
    out = []
    for item in items.get("recordings", []):
        wav = OWNER / item["file"]
        if not wav.exists():
            continue
        dest = CLIPS / "owner" / f"{item['id']}.wav"
        if not dest.exists() or dest.stat().st_mtime < wav.stat().st_mtime:
            to_16k_mono(wav, dest)
        region = item.get("region") or items.get("region") or "en-US"
        out.append({
            "id": f"owner:{item['id']}", "path": str(dest.relative_to(DATA)), "ref": item["text"],
            "lang": item.get("lang", "en"), "locale": region, "region": region, "source": "owner",
            "group": "Owner", "speaker": "owner", "core": True, "names": item.get("names", []),
            "kind": "command", "native": os.path.relpath(wav, DATA), "nativeRate": item.get("rate", 48000),
        })
    return out


def step_manifest():
    commands = json.loads(COMMANDS.read_text())
    clips = []
    for part in ("voices", "edacc", "vctk", "fleurs"):
        p = DATA / f"{part}.json"
        if p.exists():
            clips += json.loads(p.read_text())
    clips += owner_entries()
    for c in clips:
        screen = list(c.get("names", []))
        for d in commands["distractors"]:
            if d not in screen:
                screen.append(d)
        c["screen"] = screen
    manifest = {"clips": clips, "noise": {"cafe": "noise/cafe.wav"}}
    (DATA / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=1))
    by_source = {}
    for c in clips:
        by_source[c["source"]] = by_source.get(c["source"], 0) + 1
    log(f"manifest: {len(clips)} clips {by_source}")


def step_clean():
    """Deletes the downloaded and synthesized data; your own recordings stay."""
    if DATA.exists():
        shutil.rmtree(DATA)
    log("removed TestData/stt-eval (owner-voice kept)")


STEPS = {"voices": step_voices, "edacc": step_edacc, "vctk": step_vctk, "fleurs": step_fleurs,
         "noise": step_noise, "manifest": step_manifest, "clean": step_clean}


def main(argv):
    steps = argv or ["voices", "edacc", "vctk", "fleurs", "noise", "manifest"]
    DATA.mkdir(parents=True, exist_ok=True)
    for s in steps:
        if s not in STEPS:
            sys.exit(f"unknown step {s}; choose from {', '.join(STEPS)}")
        STEPS[s]()


if __name__ == "__main__":
    main(sys.argv[1:])
