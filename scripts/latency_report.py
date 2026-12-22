#!/usr/bin/env python3
"""Summarize Benson's local latency logs.

Reads ~/Library/Logs/Benson/stage-timings.jsonl (one line per voice or typed turn) and
~/Library/Logs/Benson/llm-requests.jsonl (one line per model request) and prints medians,
per-model request timings, prompt-cache share, the tool-call validity rate, the waits after
steps (smart waiting against the fixed pauses), how soon a question's answer starts to show, and how
many model round trips each command took.

Usage:
    python3 scripts/latency_report.py            # everything in the logs
    python3 scripts/latency_report.py --last 50  # only the newest 50 lines of each log

Nothing is sent anywhere; the logs hold timings, sizes and counts, never prompt text.
"""

import argparse
import json
import os
import statistics
from collections import defaultdict

LOG_DIR = os.environ.get("BENSON_LOG_DIR") or os.path.expanduser("~/Library/Logs/Benson")


def read_jsonl(name, last):
    path = os.path.join(LOG_DIR, name)
    if not os.path.exists(path):
        return []
    rows = []
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                rows.append(json.loads(line))
            except ValueError:
                continue
    return rows[-last:] if last else rows


def pct(values, q):
    values = sorted(v for v in values if v is not None)
    if not values:
        return None
    idx = min(len(values) - 1, max(0, int(round((len(values) - 1) * q))))
    return values[idx]


def fmt_ms(v):
    if v is None:
        return "-"
    return f"{v / 1000:.2f} s" if v >= 1000 else f"{int(v)} ms"


def fmt_kb(v):
    return "-" if v is None else f"{v / 1024:.0f} KB"


def row(label, values, fmt=fmt_ms):
    vals = [v for v in values if v is not None]
    if not vals:
        return
    print(f"  {label:<28} median {fmt(pct(vals, 0.5)):>9}   p90 {fmt(pct(vals, 0.9)):>9}   n={len(vals)}")


def since_sent(r, key):
    v, sent = r.get(key), r.get("sentMs") or 0
    return None if v is None else max(0, v - sent)


def stage_report(turns):
    print(f"Turns (stage-timings.jsonl): {len(turns)}, ms after the end of speech")
    for label, key in [
        ("commit", "commitMs"),
        ("STT done", "sttDoneMs"),
        ("dispatch", "dispatchMs"),
        ("model request sent", "requestSentMs"),
        ("first streamed event", "firstEventMs"),
        ("first token", "firstTokenMs"),
        ("first action", "firstActionMs"),
        ("first word shown", "firstWordMs"),
        ("done", "doneMs"),
    ]:
        row(label, [t.get(key) for t in turns])
    print()


def answer_report(turns):
    """Questions answered from knowledge (no screenshot, lowest effort): time to the first visible word."""
    answers = [t for t in turns if t.get("answer")]
    others = [t for t in turns if not t.get("answer") and t.get("firstWordMs") is not None]
    if not answers and not others:
        return
    print(f"Answers (stage-timings.jsonl): {len(answers)} questions answered from knowledge, ms after the end of speech")
    row("first word shown", [t.get("firstWordMs") for t in answers])
    row("first token", [t.get("firstTokenMs") for t in answers])
    row("done", [t.get("doneMs") for t in answers])
    # The time from the model's first token to the first word on screen is Benson's own share.
    row("first token to first word", [
        t["firstWordMs"] - t["firstTokenMs"] for t in answers
        if t.get("firstWordMs") is not None and t.get("firstTokenMs") is not None
    ])
    if others:
        row("other replies, first word", [t.get("firstWordMs") for t in others])
    print()


def round_trip_report(turns):
    """Model round trips per command, from the per-turn request count."""
    counted = [t for t in turns if t.get("modelRequests") is not None]
    if not counted:
        return
    print(f"Model round trips per command (stage-timings.jsonl): {len(counted)} commands")
    row("all commands", [t["modelRequests"] for t in counted], fmt=lambda v: str(int(v)))
    answers = [t for t in counted if t.get("answer")]
    if answers:
        row("questions answered", [t["modelRequests"] for t in answers], fmt=lambda v: str(int(v)))
    spread = defaultdict(int)
    for t in counted:
        spread[t["modelRequests"]] += 1
    print("  spread                       " + ", ".join(f"{k}: {v}" for k, v in sorted(spread.items())))
    print()


def wait_report(turns):
    waits = [w for t in turns for w in (t.get("waits") or [])]
    if not waits:
        return
    print(f"Waits after steps (stage-timings.jsonl): {len(waits)}, ms")
    groups = defaultdict(list)
    for w in waits:
        groups[(w.get("phase", "?"), w.get("how", "?"))].append(w)
    for (phase, how), ws in sorted(groups.items()):
        label = f"{phase}, {'smart waiting' if how == 'settle' else 'fixed or old wait'}"
        row(label, [w.get("ms") for w in ws])
    settled = [w for w in waits if w.get("how") == "settle"]
    if settled:
        outcomes = defaultdict(int)
        for w in settled:
            outcomes[w.get("outcome") or "?"] += 1
        print("  smart waiting outcomes       " + ", ".join(f"{k} {v}" for k, v in sorted(outcomes.items())))
        row("first change after the step", [w.get("firstChangeMs") for w in settled])
    print()


def request_report(reqs):
    used = [r for r in reqs if not r.get("error")]
    print(f"Model requests (llm-requests.jsonl): {len(reqs)}, {len(reqs) - len(used)} failed or cancelled")
    groups = defaultdict(list)
    for r in reqs:
        via = f" via {r['upstream']}" if r.get("upstream") else ""
        groups[(r.get("provider", "?") + via, r.get("model", "?"))].append(r)
    for (provider, model), rs in sorted(groups.items(), key=lambda kv: -len(kv[1])):
        ok = [r for r in rs if not r.get("error")]
        print(f"\n{provider} {model}: {len(rs)} request{'' if len(rs) == 1 else 's'}")
        perception = [r.get("perception") or {} for r in ok]
        row("prep (AX + screenshot)", [p.get("perceptionMs") for p in perception])
        row("screenshot capture", [p.get("captureMs") for p in perception])
        row("build body", [r.get("buildMs") for r in ok])
        row("body size", [r.get("bodyBytes") for r in ok], fmt_kb)
        row("image bytes in body", [r.get("imageBytes") for r in ok], fmt_kb)
        row("upload", [r.get("uploadMs") for r in ok])
        row("server wait to 1st byte", [r.get("serverWaitMs") for r in ok])
        row("first event", [since_sent(r, "firstEventMs") for r in ok])
        row("first token", [since_sent(r, "firstDeltaMs") for r in ok])
        row("first action", [since_sent(r, "firstActionMs") for r in ok])
        row("total", [since_sent(r, "totalMs") for r in ok])

        conns = [r.get("connection") for r in ok if r.get("connection")]
        if conns:
            reused = sum(1 for c in conns if c == "reused")
            protos = sorted({r.get("httpProtocol") for r in ok if r.get("httpProtocol")})
            print(f"  connection reused            {reused} of {len(conns)}   protocols {', '.join(protos) or '-'}")
            row("new connection TLS", [r.get("tlsMs") for r in ok if r.get("connection") == "new"])

        new_in = sum(r.get("inputTokens") or 0 for r in ok)
        cached = sum(r.get("cachedReadTokens") or 0 for r in ok)
        written = sum(r.get("cacheWriteTokens") or 0 for r in ok)
        if new_in + cached:
            print(f"  prompt cache                 {100 * cached / (new_in + cached):.0f}% of input tokens read from cache"
                  f" ({cached:,} cached, {new_in:,} new, {written:,} written)")
        skipped = sum(1 for p in perception if p.get("screenshotSkipped"))
        answered = sum(1 for p in perception if p.get("screenshotSkipped") == "a question answered from knowledge")
        dropped = sum(p.get("droppedHistoryImages") or 0 for p in perception)
        if skipped or dropped:
            print(f"  screenshots not sent         {skipped} turns ({answered} answers from knowledge),"
                  f" {dropped} earlier-command screenshots dropped")

        outcomes = defaultdict(int)
        for r in rs:
            if r.get("toolCall"):
                outcomes[r["toolCall"]] += 1
        total = sum(outcomes.values())
        if total:
            usable = outcomes["valid"] + outcomes["repaired"]
            detail = ", ".join(f"{k} {v}" for k, v in sorted(outcomes.items()) if v)
            print(f"  tool calls                   {100 * usable / total:.0f}% usable ({detail})")
        errors = defaultdict(int)
        for r in rs:
            if r.get("error"):
                errors[r["error"]] += 1
        if errors:
            print("  errors                       " + ", ".join(f"{k} x{v}" for k, v in sorted(errors.items())))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--last", type=int, default=0, help="only the newest N lines of each log")
    args = parser.parse_args()
    turns = read_jsonl("stage-timings.jsonl", args.last)
    reqs = read_jsonl("llm-requests.jsonl", args.last)
    if not turns and not reqs:
        print(f"No logs in {LOG_DIR} yet. Run a few commands with this build first.")
        return
    if turns:
        stage_report(turns)
        answer_report(turns)
        round_trip_report(turns)
        wait_report(turns)
    if reqs:
        request_report(reqs)


if __name__ == "__main__":
    main()
