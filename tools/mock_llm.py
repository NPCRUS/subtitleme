#!/usr/bin/env python3
"""Tiny local OpenAI-compatible mock for SubtitleMe tests (not part of the product runtime).

Responds to /v1/chat/completions, /chat/completions and /health. It returns deterministic
context / target-brief / dialogue-filter / translation JSON so the full pipeline can be exercised
without a real LLM key. Use with: subtitleme ... --llm-url http://127.0.0.1:8765/v1
"""
import json
import re
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8765


def response(content, finish="stop"):
    return {
        "id": "mock",
        "object": "chat.completion",
        "choices": [{"index": 0, "message": {"role": "assistant", "content": content}, "finish_reason": finish}],
        "usage": {"prompt_tokens": 10, "completion_tokens": 10, "total_tokens": 20},
    }


def handle_chat(body):
    messages = body.get("messages", [])
    system = "\n".join(m.get("content", "") for m in messages if m.get("role") == "system")
    user = "\n".join(m.get("content", "") for m in reversed(messages) if m.get("role") == "user")
    # Repair turns: if the latest user message is the original one, fine.

    if "dialogue classifier" in system:
        return response(json.dumps({"drop": []}))

    if "low-confidence speech-recognition word" in system:
        m = re.search(r"Cue to review:\n(.*?)\n\nLow-confidence ASR word: «(.*?)»", user, re.S)
        cue = m.group(1).strip() if m else ""
        word = m.group(2).strip() if m else ""
        return response(json.dumps({"best": word, "text": cue, "reason": "mock keeps the word"}, ensure_ascii=False))

    if "subtitle proofreader" in system:
        m = re.search(r"Proofread these cues \(JSON array (?:with id, text, optional low_confidence|of \{id, text\})\):\n(.*)", user, re.S)
        items = []
        if m:
            try:
                cues = json.loads(m.group(1).strip())
                items = [{"id": c["id"], "text": c["text"]} for c in cues]
            except Exception:
                items = []
        return response(json.dumps({"refined": items}, ensure_ascii=False))

    if "adaptation editor" in system and "supervising subtitle translator" in system:
        # Collect character names from the context JSON embedded in the user message.
        names = re.findall(r'"name"\s*:\s*"((?:[^"\\]|\\.)*)"', user)
        # First match might be inside source context characters. Also target language.
        m = re.search(r"Target language:\s*([^\n]+)", user)
        target = m.group(1) if m else "English"
        voices = []
        seen = set()
        for n in names:
            if n in seen:
                continue
            seen.add(n)
            voices.append({"name": n, "target_name": n, "voice": "natural spoken register", "address": "match source relationships"})
        if not voices:
            voices.append({"name": "Unknown", "target_name": "Unknown", "voice": "natural", "address": "neutral"})
        brief = {
            "target_language": target,
            "character_voices": voices,
            "glossary": [],
            "translation_notes": ["Mock brief: translate dialogue concisely and consistently."],
        }
        return response(json.dumps(brief, ensure_ascii=False))

    if "supervising subtitle editor" in system:
        # Context pass. Extract cluster names and sample lines from dialogue.
        clusters = []
        for line in user.splitlines():
            m = re.match(r"^\d+ \[[^\]]+\] ([^:]+): (.*)$", line)
            if m:
                who = m.group(1).strip()
                if who not in clusters:
                    clusters.append(who)
        characters = []
        speaker_map = {}
        for i, who in enumerate(clusters):
            name = f"Character {i + 1}" if who == "UNKNOWN" else who
            characters.append({
                "name": name,
                "aliases": [],
                "importance": "major" if i < 2 else "supporting",
                "gender": "unknown",
                "role": "speaker",
                "personality": "natural",
                "voice": "natural spoken register",
                "relationships": "as shown in dialogue",
                "address_forms": "match source",
            })
            speaker_map[who] = name
        context = {
            "title_guess": "",
            "premise": "Mock premise generated from sampled dialogue.",
            "setting": "film dialogue",
            "characters": characters,
            "speaker_map": speaker_map,
            "line_overrides": [],
            "glossary": [],
            "translation_notes": ["Mock context: keep replies short and in character."],
        }
        return response(json.dumps(context, ensure_ascii=False))

    # Translation pass: cues are a JSON array after the "Translate these cues" marker.
    m = re.search(r"Translate these cues \(JSON array of \{id, text\}\):\n(.*)", user, re.S)
    items = []
    if m:
        try:
            cues = json.loads(m.group(1).strip())
            for c in cues:
                raw_text = str(c.get("text", ""))
                raw_lines = raw_text.split("\n")
                dash_lines = len(raw_lines) >= 2 and all(l.strip().startswith(("-", "–", "—")) for l in raw_lines)
                if dash_lines:
                    # Keep one dash-led line per speaker so the real layout validator is satisfied.
                    out_lines = []
                    for l in raw_lines:
                        body = l.strip()[1:].strip()
                        out_lines.append(f"- [MOCK] {body}")
                    text = "\n".join(out_lines)
                else:
                    text = "[MOCK] " + raw_text.replace("\n", " / ")
                items.append({"id": c["id"], "text": text})
        except Exception:
            items = []
    if not items:
        # Legacy "[id] (speaker) text" fallback for older prompts.
        m2 = re.search(r"Translate these cues:\n(.*)$", user, re.S)
        for line in (m2.group(1) if m2 else "").splitlines():
            mm = re.match(r"^\[(\d+)\] \([^)]*\) (.*)$", line)
            if mm:
                items.append({"id": int(mm.group(1)), "text": f"[MOCK] {mm.group(2)}"})
    return response(json.dumps({"translations": items}, ensure_ascii=False))


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _send(self, code, payload):
        raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.path.startswith("/health"):
            self._send(200, {"ok": True})
        else:
            self._send(404, {"error": {"message": "not found"}})

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length)
        try:
            body = json.loads(raw.decode("utf-8"))
        except Exception as e:
            self._send(400, {"error": {"message": f"bad json: {e}"}})
            return
        try:
            if self.path.rstrip("/").endswith("/chat/completions"):
                self._send(200, handle_chat(body))
            else:
                self._send(404, {"error": {"message": "not found"}})
        except Exception as e:
            self._send(500, {"error": {"message": f"mock failure: {e}"}})


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    print(f"mock llm listening on http://127.0.0.1:{PORT}/v1", flush=True)
    server.serve_forever()
