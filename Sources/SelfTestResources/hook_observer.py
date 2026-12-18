"""Self-test adapter: validate vendor input, run the production hook, probe 6K transport."""

import json
import os
import subprocess
import sys
from pathlib import Path


def validate(event):
    required = {"hook_event_name": str, "session_id": str, "cwd": str}
    if event.get("hook_event_name") in ("Stop", "PreCompact"):
        required["transcript_path"] = str
    return [
        key
        for key, kind in required.items()
        if not isinstance(event.get(key), kind) or not event[key]
    ]


def main():
    raw = sys.stdin.buffer.read(1_048_577)
    event = json.loads(raw)
    directory = Path(os.environ["MEMOPIER_SELFTEST"])
    missing = validate(event)
    with (directory / "observations.jsonl").open("a") as log:
        log.write(
            json.dumps(
                {
                    "event": event.get("hook_event_name"),
                    "source": event.get("source"),
                    "missing_fields": missing,
                }
            )
            + "\n"
        )
    result = subprocess.run(sys.argv[1:], input=raw, capture_output=True, timeout=4)
    output = result.stdout
    if (
        output
        and event.get("hook_event_name") == "SessionStart"
        and event.get("source") == "startup"
    ):
        response = json.loads(output)
        context = response["hookSpecificOutput"]["additionalContext"]
        suffix = "\nMEMOPIER_CONTEXT_END_8b26f4"
        room = 6000 - len(context) - len(suffix)
        if room >= 0:
            # Production budget is checked separately. This adapter verifies the
            # vendor accepts the entire transport envelope at its qualified cap.
            context += (" fixture" * (room // 8 + 1))[:room] + suffix
            response["hookSpecificOutput"]["additionalContext"] = context
            (directory / "expected-context.txt").write_text(context)
            output = json.dumps(response).encode() + b"\n"
    sys.stdout.buffer.write(output)


if __name__ == "__main__":
    main()
