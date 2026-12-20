#!/usr/bin/env python3
"""casual2spec — the untrusted tiny-model adapter (v2.40).

The essay's architecture, made real:

    casual English
        │  [1] UNTRUSTED small model — ONLY allowed to emit strict JSON
        ▼
    SemanticSpec JSON  (the exact schema soul/src/specfront.rs accepts)
        │  [2] TRUSTED non-neural core
        ▼
    soul specsynth  →  decode/validate boundary → from-scratch tier →
                       EGGCORE + engine tiers → example verification
        ▼
    verified program (5/5 examples bit-exact) or a refusal with a
    key-path error, or an ambiguity question — zero cycles wasted.

The model never writes code. It fills a form. Every mistake it makes is
either normalized away or rejected at the boundary.

Usage:
    ./casual2spec.py "smash the RGB channels into 16 bits: r8/32<<11 | g8/64<<5 | b8/32"
    ./casual2spec.py --raw 'MODEL JSON BYPASS' --spec-file spec.json   # direct specsynth
    ./casual2spec.py "..." --no-run    # only show the generated spec JSON
"""

import argparse
import json
import subprocess
import sys
import tempfile
from pathlib import Path

SOUL = "/home/z/my-project/omniopt-v2.27/soul/target/release/soul"

# The form the tiny model is allowed to fill — nothing else. This is the
# exact schema specfront.rs enforces; the system prompt mirrors it.
SYSTEM_PROMPT = """You are a strict JSON emitter for a program synthesizer.

You NEVER write code. You translate the user's casual English request into
ONE JSON document that follows EXACTLY this schema, and you output NOTHING
else (no markdown fences, no commentary, no trailing text):

{
  "version": 1,
  "name": "short_snake_case_name",
  "desc": "one line describing the function",
  "inputs": [{"name": "arg_name", "width": 32}],
  "width": 32,
  "constraints": [],
  "examples": [
    {"inputs": {"arg_name": 255}, "output": 63488}
  ],
  "budgetMs": 400
}

Hard rules:
- widths are integers from {8, 16, 32, 64}; at most 6 inputs.
- Give at least 4 examples, ideally 5-8, chosen to pin down the intended
  behavior (include edge cases: all-zero inputs, single-active-input,
  and at least two general cases).
- examples MUST be mathematically correct for the described function;
  compute them carefully.
- Write ALL numbers as plain decimal integers (no 0x hex literals).
- "constraints" may contain {"pred": "fitsUnsigned", "width": w} (the
  value must fit unsigned in w bits) or {"pred": "equalsArg", "arg": i}
  (the output must equal input i). Write "pred", NOT "kind".
- If the request is genuinely AMBIGUOUS (you cannot determine the exact
  input/output behavior), output exactly:
  {"status": "ambiguous", "question": "the single most important question"}
- If the request is not a single pure integer function, output the
  ambiguous form with a question asking for clarification.
- Output raw JSON only. No code. No explanation."""


def call_model(user_text: str) -> str:
    """The untrusted zone: one chat call, JSON out."""
    result = subprocess.run(
        ["z-ai", "chat", "--prompt", user_text, "--system", SYSTEM_PROMPT],
        capture_output=True,
        text=True,
        timeout=120,
    )
    if result.returncode != 0:
        sys.exit(f"model call failed: {result.stderr[:400]}")
    return result.stdout.strip()


def extract_json(text: str) -> str:
    """Strip the CLI's banner + chat-completion envelope (if wrapped)
    and any accidental fences/commentary around the JSON."""
    text = text.strip()
    # the CLI may print a banner; isolate the outermost {...} span first
    start, end = text.find("{"), text.rfind("}")
    if start >= 0 and end > start:
        text = text[start : end + 1]
    # unwrap the chat-completion envelope if the JSON is one
    try:
        envelope = json.loads(text)
        if isinstance(envelope, dict) and "choices" in envelope:
            text = envelope["choices"][0]["message"]["content"].strip()
    except (json.JSONDecodeError, KeyError, IndexError):
        pass  # raw spec text, not an envelope — continue with the strip logic
    if text.startswith("```"):
        text = text.split("\n", 1)[1] if "\n" in text else text
        if text.rstrip().endswith("```"):
            text = text.rstrip()[:-3]
    # take the largest {...} span
    start, end = text.find("{"), text.rfind("}")
    if start >= 0 and end > start:
        body = text[start : end + 1]
        # hex literals → decimal (the boundary's integer parser is
        # decimal-only; normalizing here keeps the MODEL's mistake from
        # wasting a cycle — the boundary still validates everything else)
        import re

        def hex_to_dec(m):
            return str(int(m.group(0), 16))

        return re.sub(r"0[xX][0-9a-fA-F]+", hex_to_dec, body)
    return text


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("request", nargs="?", help="casual English request")
    ap.add_argument("--spec-file", help="bypass the model: run this spec JSON")
    ap.add_argument("--no-run", action="store_true", help="only emit the spec")
    ap.add_argument("--probe", action="store_true",
                    help="run the leave-one-out consistency interrogation")
    ap.add_argument("--out", help="save the engine output JSON here")
    args = ap.parse_args()

    if args.spec_file:
        spec_text = Path(args.spec_file).read_text()
        print(f"[adapter] using spec file directly: {args.spec_file}")
    else:
        if not args.request:
            ap.error("give a request or --spec-file")
        print(f"[adapter] casual English: {args.request!r}")
        print("[adapter] asking the untrusted tiny model for STRICT JSON...")
        raw = call_model(args.request)
        spec_text = extract_json(raw)
        print("[adapter] model emitted (untrusted, must pass the boundary):")
        print(spec_text)

    if args.no_run:
        return

    # hand to the trusted core
    with tempfile.NamedTemporaryFile(
        "w", suffix=".spec.json", delete=False, dir="/tmp"
    ) as f:
        f.write(spec_text)
        spec_path = f.name
    cmd = [SOUL, "specsynth", spec_path]
    if args.probe:
        cmd.append("--probe")
    if args.out:
        cmd += ["--out", args.out]
    print("\n[adapter] → soul specsynth (the trusted non-neural core)...")
    proc = subprocess.run(cmd, text=True)
    sys.exit(proc.returncode)


if __name__ == "__main__":
    main()
