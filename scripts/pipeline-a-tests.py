#!/usr/bin/env python3
"""Pipeline A regression runner: real audio clips -> actual `subtitleme generate` -> assertions + baseline.

Not part of the product runtime. See tests/pipeline-a/README.md.
"""
import argparse
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CASES_PATH = ROOT / "tests" / "pipeline-a" / "cases.json"
BASELINE_PATH = ROOT / "tests" / "pipeline-a" / "baseline.json"
OUT_ROOT = ROOT / ".tmp" / "pipeline-a"
TIME_TOL_MS = 2500
MAX_DUP = 3


def log(msg=""):
    print(msg, flush=True)


def load_env_key():
    if os.environ.get("DEEPSEEK_API_KEY"):
        return os.environ["DEEPSEEK_API_KEY"]
    env = ROOT / ".env"
    if env.exists():
        for line in env.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            if k.strip() == "DEEPSEEK_API_KEY":
                return v.strip().strip('"').strip("'")
    return None


def norm(s):
    s = s.lower().replace("ё", "е").replace("«", " ").replace("»", " ")
    s = re.sub(r"[^\w\s]", " ", s, flags=re.UNICODE)
    return re.sub(r"\s+", " ", s).strip()


TS_RE = re.compile(r"(\d+):(\d+):(\d+)[,.](\d+)\s*-->\s*(\d+):(\d+):(\d+)[,.](\d+)")


def hms(h, m, s, ms):
    return (int(h) * 3600 + int(m) * 60 + int(s)) * 1000 + int(ms.ljust(3, "0")[:3])


def parse_srt(text):
    cues = []
    text = text.replace("\r\n", "\n").replace("\r", "\n").lstrip("\ufeff")
    for block in re.split(r"\n\s*\n", text.strip()):
        lines = block.split("\n")
        ts_idx = None
        m = None
        for i, line in enumerate(lines[:3]):
            m = TS_RE.search(line)
            if m:
                ts_idx = i
                break
        if ts_idx is None:
            continue
        start = hms(m.group(1), m.group(2), m.group(3), m.group(4))
        end = hms(m.group(5), m.group(6), m.group(7), m.group(8))
        body = "\n".join(lines[ts_idx + 1:]).strip()
        cues.append({"start_ms": start, "end_ms": end, "text": body})
    return cues


def extract_clip(media, start_ms, end_ms, dest):
    dest.parent.mkdir(parents=True, exist_ok=True)
    dur = (end_ms - start_ms) / 1000.0
    cmd = [
        "ffmpeg", "-nostdin", "-v", "error", "-y",
        "-ss", f"{start_ms / 1000.0:.3f}", "-t", f"{dur:.3f}", "-i", str(media),
        "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", str(dest),
    ]
    subprocess.run(cmd, check=True)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class MockServer:
    def __init__(self):
        self.port = free_port()
        self.proc = None

    def __enter__(self):
        self.proc = subprocess.Popen(
            [sys.executable, str(ROOT / "tools" / "mock_llm.py"), str(self.port)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        url = f"http://127.0.0.1:{self.port}/health"
        for _ in range(50):
            try:
                with urllib.request.urlopen(url, timeout=0.3) as r:
                    if r.status == 200:
                        return f"http://127.0.0.1:{self.port}/v1"
            except Exception:
                time.sleep(0.1)
        raise RuntimeError("mock LLM failed to start")

    def __exit__(self, *exc):
        if self.proc:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except Exception:
                self.proc.kill()


def check_required(cases_req, cues, start_ms, forbidden_mode=False):
    found = []
    missing = []
    for req in cases_req:
        needle = norm(req["text"])
        at_rel = req.get("at_ms", 0) - start_ms
        ok = False
        for c in cues:
            if needle and needle in norm(c["text"]):
                if "at_ms" not in req or (c["start_ms"] <= at_rel + TIME_TOL_MS and c["end_ms"] >= at_rel - TIME_TOL_MS):
                    ok = True
                    break
        (found if ok else missing).append(req["text"])
    return found, missing


def check_forbidden(items, cues):
    hits = []
    for item in items:
        if "regex" in item:
            rx = re.compile(item["regex"], re.IGNORECASE | re.UNICODE)
            for c in cues:
                if rx.search(c["text"]):
                    hits.append({"pattern": item["regex"], "cue": c["text"][:100], "reason": item.get("reason", "")})
        else:
            needle = norm(item["text"])
            for c in cues:
                if needle and needle in norm(c["text"]):
                    hits.append({"pattern": item["text"], "cue": c["text"][:100], "reason": item.get("reason", "")})
    return hits


def check_structure(cues, max_cue_ms, max_cue_chars=None, min_cues=None):
    errors = []
    prev_end = -1
    counts = {}
    if min_cues is not None and len(cues) < min_cues:
        errors.append(f"too few cues: {len(cues)} < {min_cues} (turn splitting regressed?)")
    for i, c in enumerate(cues):
        if not c["text"].strip():
            errors.append(f"cue {i + 1}: empty text")
        if c["end_ms"] <= c["start_ms"]:
            errors.append(f"cue {i + 1}: non-positive duration")
        if c["end_ms"] - c["start_ms"] > max_cue_ms:
            errors.append(f"cue {i + 1}: duration {c['end_ms'] - c['start_ms']} ms > {max_cue_ms} ms")
        if max_cue_chars is not None and len(c["text"]) > max_cue_chars:
            errors.append(f"cue {i + 1}: {len(c['text'])} chars > {max_cue_chars}")
        if c["start_ms"] < prev_end:
            errors.append(f"cue {i + 1}: overlaps previous cue")
        prev_end = max(prev_end, c["end_ms"])
        k = norm(c["text"])
        counts[k] = counts.get(k, 0) + 1
    for k, n in counts.items():
        if n > MAX_DUP:
            errors.append(f"repeated cue text x{n}: {k[:60]}")
    return errors


def check_separate(pairs, cues):
    errors = []
    for a, b in pairs:
        na, nb = norm(a), norm(b)
        for c in cues:
            nc = norm(c["text"])
            if na and nb and na in nc and nb in nc:
                errors.append(f"phrases expected in separate cues appear together: {a!r} + {b!r}")
    return errors


def run_case(case, mode, media, llm_url, env):
    cdir = OUT_ROOT / mode / case["id"]
    if cdir.exists():
        shutil.rmtree(cdir)
    cdir.mkdir(parents=True)
    clip = cdir / "clip.mkv"
    out_srt = cdir / "out.srt"
    work = cdir / "work"
    extract_clip(media, case["start_ms"], case["end_ms"], clip)
    cmd = [
        str(ROOT / "subtitleme"), "generate", str(clip), "--from", "ru",
        "--output", str(out_srt), "--work-dir", str(work),
    ]
    if llm_url:
        cmd += ["--llm-url", llm_url]
    t0 = time.time()
    proc = subprocess.run(cmd, cwd=str(ROOT), env=env, capture_output=True, text=True)
    wall = time.time() - t0
    (cdir / "generate.log").write_text(proc.stdout + proc.stderr, encoding="utf-8")
    cues = parse_srt(out_srt.read_text(encoding="utf-8")) if out_srt.exists() else []
    errors = []
    no_dialogue_ok = False
    if proc.returncode != 0:
        tail = (proc.stdout + proc.stderr).strip().splitlines()[-1] if (proc.stdout + proc.stderr).strip() else "no output"
        if case.get("allow_no_dialogue") and "no dialogue cues were produced" in tail and not out_srt.exists():
            # Verify the empty result actually came from voice-only filtering, not an ASR failure.
            dpath = work / "dialogue.json"
            kept = dropped = None
            if dpath.exists():
                try:
                    dcues = json.loads(dpath.read_text(encoding="utf-8"))["cues"]
                    kept = sum(1 for c in dcues if c.get("keep"))
                    dropped = len(dcues) - kept
                except Exception:
                    pass
            if kept == 0 and dropped and dropped > 0:
                no_dialogue_ok = True
            else:
                errors.append(f"generate failed with no-dialogue exit, but filtering evidence is missing (kept={kept}, dropped={dropped})")
        else:
            errors.append(f"generate exited {proc.returncode}: {tail}")
    if wall > case.get("max_wall_s", 90):
        errors.append(f"wall {wall:.1f}s > budget {case.get('max_wall_s', 90)}s")
    errors += check_structure(cues, case.get("max_cue_ms", 15000), case.get("max_cue_chars"), case.get("min_cues"))
    errors += check_separate(case.get("separate", []), cues)

    live_only = mode == "mock"
    req = list(case.get("required", []))
    if not live_only:
        req += list(case.get("live_only_required", []))
    found, missing = check_required(req, cues, case["start_ms"])
    forbidden = list(case.get("forbidden", []))
    if not live_only:
        forbidden += list(case.get("live_only_forbidden", []))
    fhits = check_forbidden(forbidden, cues)
    if missing:
        errors.append("missing required: " + "; ".join(missing))
    if fhits:
        errors.append("forbidden hit: " + "; ".join(f"{h['pattern']} in '{h['cue']}'" for h in fhits))

    return {
        "id": case["id"], "mode": mode, "wall_s": round(wall, 2),
        "required_found": len(found), "required_total": len(req),
        "missing": missing, "forbidden_hits": len(fhits), "forbidden_detail": fhits,
        "cues": len(cues), "errors": errors,
        "known_issue": case.get("known_issue"),
        "no_dialogue_ok": no_dialogue_ok,
        "artifacts": str(cdir.relative_to(ROOT)),
    }


def baseline_check(base_case, res):
    errs = []
    if not base_case:
        return errs
    if res["required_found"] < base_case.get("required_found", 0):
        errs.append(f"baseline regression: required_found {res['required_found']} < {base_case['required_found']}")
    if res["forbidden_hits"] > base_case.get("forbidden_hits", 0):
        errs.append(f"baseline regression: forbidden_hits {res['forbidden_hits']} > {base_case['forbidden_hits']}")
    return errs


def main():
    ap = argparse.ArgumentParser(description="Pipeline A regression tests (real clips -> subtitleme generate)")
    ap.add_argument("--mode", choices=["mock", "live"], default="live")
    ap.add_argument("--case", action="append", default=[], help="case id (repeatable)")
    ap.add_argument("--update-baseline", action="store_true")
    ap.add_argument("--strict-known", action="store_true", help="treat known_issue cases as failures")
    ap.add_argument("--require-media", action="store_true", help="exit 2 instead of SKIP when media is missing")
    args = ap.parse_args()

    spec = json.loads(CASES_PATH.read_text(encoding="utf-8"))
    media_env = os.environ.get(spec.get("media_env", "SUBTITLEME_TEST_MEDIA"))
    media = Path(media_env) if media_env else ROOT / spec["default_media"]
    if not media.exists():
        log(f"SKIP pipeline-a: media not found ({media}); set {spec.get('media_env', 'SUBTITLEME_TEST_MEDIA')} or place the toy MKV in the repo root")
        return 2 if args.require_media else 0

    cases = spec["cases"]
    if args.case:
        wanted = set(args.case)
        cases = [c for c in cases if c["id"] in wanted]
        missing_ids = wanted - {c["id"] for c in cases}
        if missing_ids:
            log("unknown case(s): " + ", ".join(sorted(missing_ids)))
            return 2

    baseline = {}
    if BASELINE_PATH.exists():
        baseline = json.loads(BASELINE_PATH.read_text(encoding="utf-8"))
    mode_base = baseline.get("modes", {}).get(args.mode, {})

    env = os.environ.copy()
    if args.mode == "live":
        key = load_env_key()
        if not key:
            log("ERROR: live mode needs DEEPSEEK_API_KEY (environment or .env); use --mode mock for offline checks")
            return 2
        env["DEEPSEEK_API_KEY"] = key

    mock_ctx = MockServer() if args.mode == "mock" else None
    llm_url = mock_ctx.__enter__() if mock_ctx else None
    results = []
    try:
        for case in cases:
            if args.mode not in case.get("modes", ["live", "mock"]):
                log(f"SKIP  {case['id']} (not applicable to mode {args.mode})")
                continue
            res = run_case(case, args.mode, media, llm_url, env)
            base_errs = baseline_check(mode_base.get(case["id"]), res)
            res["errors"] += base_errs
            results.append(res)
    finally:
        if mock_ctx:
            mock_ctx.__exit__(None, None, None)

    failures = 0
    known = 0
    for res in results:
        if res["errors"]:
            status = "FAIL"
            if res["known_issue"]:
                status = "KNOWN"
                known += 1
                if args.strict_known:
                    failures += 1
            else:
                failures += 1
        else:
            status = "PASS"
        extra = " (all cues filtered as non-dialogue)" if res.get("no_dialogue_ok") else ""
        log(f"{status:5} {res['id']:24} req={res['required_found']}/{res['required_total']} forbidden={res['forbidden_hits']} cues={res['cues']} wall={res['wall_s']}s{extra}  [{res['artifacts']}]")
        if res["known_issue"]:
            log(f"      known issue: {res['known_issue']}")
        for e in res["errors"]:
            log(f"      - {e}")

    if args.update_baseline:
        modes = baseline.setdefault("modes", {})
        mb = modes.setdefault(args.mode, {})
        for r in results:
            if r["known_issue"] and r["errors"]:
                # keep known issue metrics honestly in baseline (they may be an improvement over previous baseline)
                pass
            mb[r["id"]] = {
                "required_found": r["required_found"],
                "required_total": r["required_total"],
                "forbidden_hits": r["forbidden_hits"],
                "cues": r["cues"],
                "wall_s": r["wall_s"],
            }
        baseline["version"] = 1
        BASELINE_PATH.write_text(json.dumps(baseline, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        log(f"updated baseline: {BASELINE_PATH.relative_to(ROOT)}")

    log("")
    log(f"pipeline-a [{args.mode}]: cases={len(results)} failures={failures} known={known}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
