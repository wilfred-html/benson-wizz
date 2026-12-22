#!/usr/bin/env python3
"""A local stand-in for OpenRouter's transcription API, to test cloud_eval.py without a key or spending.

    python3 scripts/stt_eval/mock_openrouter.py --port 8765 &
    OPENROUTER_API_KEY=test python3 scripts/stt_eval/cloud_eval.py --base-url http://127.0.0.1:8765/api/v1

It serves the model list (the real slugs and prices) and /audio/transcriptions. A request must
carry a bearer key and a base64 WAV in input_audio; the reply is the clip's reference text (looked
up by the audio's hash in TestData/stt-eval/manifest.json), with the first word dropped for every
fifth clip so the scoring has something to find. Every request is appended to
TestData/stt-eval/results/mock-requests.jsonl (model, clip, whether it was your) for checks.
"""

import argparse
import base64
import hashlib
import io
import json
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DATA = ROOT / "TestData" / "stt-eval"
PRICES = {
    "openai/whisper-large-v3-turbo": "0.00000333",
    "elevenlabs/scribe-v3": "0.0000555555555556",
    "deepgram/nova-3": "0.0000716666666667",
    "openai/gpt-transcribe": "0.000075",
    "nvidia/parakeet-tdt-0.6b-v3": "0.0000166667",
}


def build_index():
    manifest = json.loads((DATA / "manifest.json").read_text())
    index = {}
    for clip in manifest["clips"]:
        path = DATA / clip["path"]
        if path.exists():
            index[hashlib.sha1(path.read_bytes()).hexdigest()] = clip
    return index


class Handler(BaseHTTPRequestHandler):
    index = {}
    log_path = DATA / "results" / "mock-requests.jsonl"
    counter = 0

    def log_message(self, *args):
        pass

    def reply(self, code, payload):
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/api/v1/models"):
            data = [{"id": m, "pricing": {"prompt": p, "completion": "0"},
                     "architecture": {"output_modalities": ["transcription"]}} for m, p in PRICES.items()]
            self.reply(200, {"data": data})
        else:
            self.reply(404, {"error": "not found"})

    def do_POST(self):
        if not self.path.startswith("/api/v1/audio/transcriptions"):
            return self.reply(404, {"error": "not found"})
        auth = self.headers.get("Authorization", "")
        if not auth.startswith("Bearer ") or len(auth) <= 7:
            return self.reply(401, {"error": {"message": "missing key"}})
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        model = body.get("model")
        audio = body.get("input_audio") or {}
        if model not in PRICES or audio.get("format") != "wav" or not audio.get("data"):
            return self.reply(400, {"error": {"message": "bad request"}})
        wav = base64.b64decode(audio["data"])
        with wave.open(io.BytesIO(wav)) as w:
            seconds = w.getnframes() / float(w.getframerate())
        clip = self.index.get(hashlib.sha1(wav).hexdigest())
        text = clip["ref"] if clip else "unknown audio"
        Handler.counter += 1
        if Handler.counter % 5 == 0:
            text = " ".join(text.split()[1:])
        with open(self.log_path, "a") as fh:
            fh.write(json.dumps({"model": model, "clip": clip["id"] if clip else None,
                                 "owner": bool(clip and clip["source"] == "owner"),
                                 "keyInBody": auth[7:] in json.dumps(body)}) + "\n")
        self.reply(200, {"text": text, "usage": {"seconds": seconds, "cost": seconds * float(PRICES[model])}})


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--port", type=int, default=8765)
    p.add_argument("--log", help="where to append the request log")
    args = p.parse_args()
    if args.log:
        Handler.log_path = Path(args.log)
    Handler.index = build_index()
    Handler.log_path.parent.mkdir(parents=True, exist_ok=True)
    print(f"mock OpenRouter on 127.0.0.1:{args.port} ({len(Handler.index)} clips indexed)", flush=True)
    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
