#!/usr/bin/env python3
from __future__ import annotations

import argparse
import hashlib
import json
import os
from datetime import datetime, timezone
from pathlib import Path
from typing import Any


def default_log() -> Path:
    home = Path(os.environ.get("HERMES_HOME", "~/.hermes")).expanduser()
    return Path(os.environ.get("HERMES_SKILL_AUDIT_LOG", home / "audit/skill-mutations.jsonl")).expanduser()


def append_event(log: Path, event: dict[str, Any]) -> None:
    log.parent.mkdir(parents=True, exist_ok=True)
    event = {"timestamp": datetime.now(timezone.utc).isoformat(), **event}
    fd = os.open(str(log), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    with os.fdopen(fd, "a", encoding="utf-8") as handle:
        handle.write(json.dumps(event, ensure_ascii=False) + "\n")


def query(log: Path, status: str | None, skill: str | None) -> list[dict[str, Any]]:
    if not log.exists():
        return []
    result = []
    with log.open(encoding="utf-8") as handle:
        for number, line in enumerate(handle, 1):
            try:
                event = json.loads(line)
            except json.JSONDecodeError as exc:
                raise ValueError(f"invalid JSONL at line {number}: {exc}") from exc
            if status and event.get("review_status") != status: continue
            if skill and event.get("skill_name") != skill and event.get("skill") != skill: continue
            result.append(event)
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description="Append or query Hermes skill mutation audit JSONL.")
    parser.add_argument("--log", type=Path, default=default_log())
    sub = parser.add_subparsers(dest="command", required=True)
    add = sub.add_parser("record")
    add.add_argument("--skill", required=True)
    add.add_argument("--operation", choices=("create", "modify", "delete", "promote"), required=True)
    add.add_argument("--content-file", type=Path)
    add.add_argument("--commit", default="")
    add.add_argument("--justification", default="")
    add.add_argument("--task-id", default="")
    add.add_argument("--session-id", default="")
    show = sub.add_parser("list")
    show.add_argument("--status")
    show.add_argument("--skill")
    args = parser.parse_args()
    if args.command == "record":
        digest = None
        if args.content_file:
            digest = hashlib.sha256(args.content_file.read_bytes()).hexdigest()
        append_event(args.log, {"event":"skill_mutation", "skill_name":args.skill,
            "operation":args.operation, "content_sha256":digest, "git_commit":args.commit,
            "agent_justification":args.justification, "task_id":args.task_id,
            "session_id":args.session_id, "review_status":"pending"})
        print("Audit event recorded.")
        return 0
    for event in query(args.log, args.status, args.skill):
        print(json.dumps(event, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
