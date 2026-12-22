#!/usr/bin/env python3
"""Cloud speech-to-text through OpenRouter on the quick-pass clips, and a hybrid simulation.

Sends the English system-voice subset and the EdAcc subset (TestData/stt-eval/manifest.json) to
OpenRouter's /audio/transcriptions endpoint with your own key, writes one JSON line per clip in the
same format as the local runs (TestData/stt-eval/results/cloud-<model>.jsonl, read by score.py),
then works out what a hybrid would do: Parakeet v2 locally, the cloud only when the local
confidence is below a threshold.

    export OPENROUTER_API_KEY=...        # in your own Terminal; this script never prints it
    python3 scripts/stt_eval/cloud_eval.py
    python3 scripts/stt_eval/cloud_eval.py --models openai/whisper-large-v3-turbo --max-usd 0.25
    python3 scripts/stt_eval/cloud_eval.py --hybrid-only      # no requests, just the simulation

Before any request it prints the estimated cost (audio seconds x each model's per-second price
from OpenRouter's model list), asks y/n, and refuses when the estimate is above --max-usd
(default $1). It also stops if the costs OpenRouter reports pass the cap. Clips already in a
results file are not sent again.

your own recordings go to third-party providers only with --include-owner-voice.
Python standard library only.
"""

import argparse
import base64
import concurrent.futures
import json
import os
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import score  # noqa: E402  (same folder: the text normalisation and word error rate)

ROOT = HERE.parents[1]
DATA = ROOT / "TestData" / "stt-eval"
RESULTS = DATA / "results"
DEFAULT_MODELS = [
    "openai/whisper-large-v3-turbo",
    "elevenlabs/scribe-v3",
    "deepgram/nova-3",
    "openai/gpt-transcribe",
    "nvidia/parakeet-tdt-0.6b-v3",
]
UA = "benson-stt-eval/1.0"


def log(msg=""):
    print(msg, flush=True)


def quick_pass_clips(manifest, include_owner):
    """The same clips as the local quick pass: core voices on commands.json and the corpus
    'complete' sentences, every EdAcc clip, and the owner only when asked."""
    out = []
    for c in manifest["clips"]:
        if c["lang"] != "en":
            continue
        if c["source"] == "voices":
            sid = c["id"].split(":")[-1]
            if c.get("core") and ((sid.startswith("o") and not sid.startswith("om")) or sid.startswith("c")):
                out.append(c)
        elif c["source"] == "edacc":
            out.append(c)
        elif c["source"] == "owner" and include_owner:
            out.append(c)
    return out


def wav_seconds(path):
    import wave
    with wave.open(str(path)) as w:
        return w.getnframes() / float(w.getframerate())


def fetch_prices(base_url):
    """Per-model pricing from OpenRouter's public model list (no key needed)."""
    req = urllib.request.Request(f"{base_url}/models?output_modalities=transcription", headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=60) as resp:
        data = json.loads(resp.read())
    return {m["id"]: m.get("pricing", {}) for m in data.get("data", [])}


def estimate_usd(pricing, seconds, words=12):
    """Duration-priced models: seconds x prompt price. Token-priced ones (a completion price):
    a rough 25 audio tokens per second in and 1.5 tokens per word out."""
    prompt = float(pricing.get("prompt", 0) or 0)
    completion = float(pricing.get("completion", 0) or 0)
    if completion == 0:
        return seconds * prompt, "per second"
    return seconds * 25 * prompt + words * 1.5 * completion, "per token (rough)"


def results_path(model):
    return RESULTS / f"cloud-{model.replace('/', '_')}.jsonl"


def already_done(model):
    path = results_path(model)
    done = set()
    if path.exists():
        for line in path.read_text().splitlines():
            if line.strip():
                row = json.loads(line)
                if not row.get("error"):
                    done.add(row["clip"])
    return done


class Spend:
    def __init__(self, cap):
        self.cap = cap
        self.total = 0.0
        self.lock = threading.Lock()
        self.stopped = False

    def add(self, usd):
        with self.lock:
            self.total += usd or 0.0
            if self.total > self.cap:
                self.stopped = True


def transcribe(base_url, key, model, clip, keyterms):
    wav = (DATA / clip["path"]).read_bytes()
    body = {
        "model": model,
        "input_audio": {"data": base64.b64encode(wav).decode("ascii"), "format": "wav"},
        "language": "en",
    }
    if keyterms and clip.get("screen"):
        body["keyterms"] = clip["screen"]
    req = urllib.request.Request(
        f"{base_url}/audio/transcriptions",
        data=json.dumps(body).encode(),
        headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json", "User-Agent": UA},
        method="POST",
    )
    began = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=90) as resp:
            payload = json.loads(resp.read())
        ms = int((time.monotonic() - began) * 1000)
        usage = payload.get("usage") or {}
        return {"hyp": payload.get("text", ""), "ms": ms, "costUSD": usage.get("cost"),
                "billedSeconds": usage.get("seconds"), "error": None}
    except urllib.error.HTTPError as err:
        detail = err.read()[:300].decode("utf-8", "replace")
        return {"hyp": "", "ms": int((time.monotonic() - began) * 1000), "costUSD": None,
                "error": f"HTTP {err.code}: {detail}"}
    except Exception as err:  # network errors: recorded, never fatal
        return {"hyp": "", "ms": int((time.monotonic() - began) * 1000), "costUSD": None, "error": str(err)[:300]}


def run_models(args, clips, prices, key):
    seconds = {c["id"]: wav_seconds(DATA / c["path"]) for c in clips}
    plan = []
    total = 0.0
    log("Estimated cost (audio seconds x OpenRouter's price):")
    for model in args.models:
        if model not in prices:
            log(f"  {model}: not in OpenRouter's transcription list, skipped")
            continue
        todo = [c for c in clips if c["id"] not in already_done(model)]
        secs = sum(seconds[c["id"]] for c in todo)
        usd, unit = estimate_usd(prices[model], secs)
        total += usd
        plan.append((model, todo))
        log(f"  {model:34s} {len(todo):4d} clips  {secs / 60:5.1f} min  ${usd:.3f}  ({unit}: {prices[model].get('prompt')})")
    log(f"  total about ${total:.2f} (cap ${args.max_usd:.2f}); providers may round each request up")
    if not plan:
        return
    if total > args.max_usd:
        log(f"Refusing: the estimate is above the ${args.max_usd:.2f} cap. Use fewer --models, --limit, or raise --max-usd.")
        sys.exit(2)
    if not args.yes:
        answer = input("Send these clips to OpenRouter? [y/N] ").strip().lower()
        if answer not in ("y", "yes"):
            log("Nothing sent.")
            sys.exit(0)

    spend = Spend(args.max_usd)
    RESULTS.mkdir(parents=True, exist_ok=True)
    for model, todo in plan:
        out = results_path(model)
        write_lock = threading.Lock()
        log(f"{model}: {len(todo)} clips")
        with open(out, "a") as fh, concurrent.futures.ThreadPoolExecutor(max_workers=args.concurrency) as pool:
            futures = {}
            for clip in todo:
                if spend.stopped:
                    break
                futures[pool.submit(transcribe, args.base_url, key, model, clip, args.keyterms)] = clip
            done = 0
            for fut in concurrent.futures.as_completed(futures):
                clip = futures[fut]
                res = fut.result()
                spend.add(res.get("costUSD"))
                row = {"engine": f"cloud:{model}", "config": "keyterms" if args.keyterms else "plain",
                       "clip": clip["id"], "condition": "clean", "hyp": res["hyp"], "ms": res["ms"], "cpuMs": 0,
                       "audioMs": int(seconds[clip["id"]] * 1000), "locale": None, "error": res["error"],
                       "costUSD": res.get("costUSD"), "billedSeconds": res.get("billedSeconds")}
                with write_lock:
                    fh.write(json.dumps(row) + "\n")
                    fh.flush()
                done += 1
                if res["error"] and done <= 3:
                    log(f"  {clip['id']}: {res['error']}")
                if spend.stopped:
                    log(f"Stopping: reported spend ${spend.total:.3f} passed the cap.")
                    for f in futures:
                        f.cancel()
                    break
        log(f"  reported spend so far ${spend.total:.3f}")
        if spend.stopped:
            break


def load_rows(path):
    rows = {}
    if path.exists():
        for line in path.read_text().splitlines():
            if line.strip():
                r = json.loads(line)
                if r.get("type") != "summary" and r.get("condition", "clean") == "clean" and not r.get("error"):
                    rows[r["clip"]] = r
    return rows


def hybrid(clips, models):
    """Parakeet v2 on the whole utterance first; the cloud only below a confidence threshold."""
    local = load_rows(RESULTS / "parakeet-v2.jsonl")
    if not local:
        log("Hybrid: no local Parakeet v2 run yet (results/parakeet-v2.jsonl); run scripts/stt_eval/run_eval.sh first.")
        return
    by_id = {c["id"]: c for c in clips}
    log("")
    log("## Hybrid: Parakeet v2 locally, the cloud when its lowest word confidence is below the threshold\n")
    log("| Cloud model | Threshold | Sent to cloud | WER | First word wrong | Names missed | Added latency (mean, all utterances) | Cloud cost per hour of speech |")
    log("|---|---|---|---|---|---|---|---|")
    for model in models:
        cloud = load_rows(results_path(model))
        ids = [i for i in by_id if i in local and i in cloud]
        if not ids:
            continue
        for threshold in (0.0, 0.5, 0.7, 0.8, 0.9, 0.95, 1.01):
            t = score.Tally()
            sent, added, cost, audio = 0, 0, 0.0, 0.0
            for i in ids:
                clip = by_id[i]
                conf = local[i].get("minConf")
                use_cloud = conf is None or conf < threshold
                hyp = cloud[i]["hyp"] if use_cloud else local[i]["hyp"]
                t.add(clip["ref"], hyp, clip.get("names", []))
                audio += local[i]["audioMs"] / 1000
                if use_cloud:
                    sent += 1
                    added += cloud[i]["ms"]  # sent after the local pass: its whole round trip is added
                    cost += cloud[i].get("costUSD") or 0.0
            label = "local only" if threshold == 0.0 else ("cloud only" if threshold > 1 else f"< {threshold:.2f}")
            per_hour = cost / audio * 3600 if audio else 0
            log(f"| {model} | {label} | {100 * sent / len(ids):.0f}% | {t.wer():.1f}% | {t.first_err}/{t.n} | "
                f"{t.name_miss}/{t.names} | {added / len(ids):.0f} ms | ${per_hour:.3f} |")
    log("")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--models", default=",".join(DEFAULT_MODELS), help="comma-separated OpenRouter model slugs")
    p.add_argument("--max-usd", type=float, default=1.0, help="refuse to start above this estimate (default 1.00)")
    p.add_argument("--include-owner-voice", action="store_true", help="also send TestData/owner-voice recordings")
    p.add_argument("--limit", type=int, help="only the first N clips (a cheap trial)")
    p.add_argument("--keyterms", action="store_true", help="send the clip's screen words as keyterms")
    p.add_argument("--concurrency", type=int, default=4)
    p.add_argument("--yes", action="store_true", help="do not ask before sending")
    p.add_argument("--hybrid-only", action="store_true", help="no requests; only the hybrid simulation")
    p.add_argument("--base-url", default="https://openrouter.ai/api/v1", help=argparse.SUPPRESS)
    p.add_argument("--results-dir", help=argparse.SUPPRESS)  # tests write elsewhere
    args = p.parse_args()
    if args.results_dir:
        global RESULTS
        RESULTS = Path(args.results_dir)
    args.models = [m.strip() for m in args.models.split(",") if m.strip()]

    manifest = json.loads((DATA / "manifest.json").read_text())
    clips = quick_pass_clips(manifest, args.include_owner_voice)
    if args.limit:
        clips = clips[: args.limit]
    owner = sum(1 for c in clips if c["source"] == "owner")
    log(f"{len(clips)} clips ({owner} of them your own recordings)"
        + ("" if args.include_owner_voice else "; your own recordings stay on this Mac (--include-owner-voice to send them)"))

    if not args.hybrid_only:
        key = os.environ.get("OPENROUTER_API_KEY", "").strip()
        if not key:
            log("Set OPENROUTER_API_KEY in this Terminal first (export OPENROUTER_API_KEY=...).")
            sys.exit(1)
        prices = fetch_prices(args.base_url)
        run_models(args, clips, prices, key)
        del key
    hybrid(clips, args.models)


if __name__ == "__main__":
    main()
