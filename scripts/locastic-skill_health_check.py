#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import shutil
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import yaml

EXCLUDED_PARTS = {".git", ".hub", "archive", "staging", "active", "__pycache__"}


def parse_dt(value: Any) -> datetime | None:
    if not value:
        return None
    try:
        dt = value if isinstance(value, datetime) else datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def load_usage(path: Path) -> dict[str, dict[str, Any]]:
    if not path.exists():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        print(f"WARN: could not read usage file: {exc}")
        return {}
    return data if isinstance(data, dict) else {}


def iter_skills(skills_dir: Path) -> list[Path]:
    return sorted(
        path for path in skills_dir.rglob("SKILL.md")
        if not any(part in EXCLUDED_PARTS for part in path.relative_to(skills_dir).parts)
    )


def frontmatter(path: Path) -> tuple[dict[str, Any], list[str]]:
    text = path.read_text(encoding="utf-8", errors="replace")
    if not text.startswith("---"):
        return {}, ["missing YAML frontmatter"]
    parts = text.split("---", 2)
    if len(parts) < 3:
        return {}, ["malformed YAML frontmatter"]
    try:
        data = yaml.safe_load(parts[1]) or {}
    except yaml.YAMLError as exc:
        return {}, [f"frontmatter parse error: {exc}"]
    return (data, []) if isinstance(data, dict) else ({}, ["frontmatter is not a mapping"])


def archive_skill(skills_dir: Path, skill_file: Path, now: datetime) -> Path:
    rel = skill_file.parent.relative_to(skills_dir)
    base = skills_dir / "archive" / rel.parent / f"{rel.name}-archived-{now:%Y%m%d}"
    target = base
    counter = 1
    while target.exists():
        counter += 1
        target = Path(f"{base}-{counter}")
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.move(str(skill_file.parent), str(target))
    return target


def main() -> int:
    import os
    default_home = Path(os.environ.get("HERMES_HOME", "~/.hermes")).expanduser()
    parser = argparse.ArgumentParser(description="Check category-based Hermes skills for hygiene issues.")
    parser.add_argument("--skills-dir", type=Path, default=Path(os.environ.get("HERMES_SKILLS_DIR", default_home / "skills")).expanduser())
    parser.add_argument("--archive", action="store_true", help="Explicitly archive unhealthy, unpinned skills")
    parser.add_argument("--ttl-days", type=int, default=90)
    parser.add_argument("--zero-use-grace-days", type=int, default=14)
    args = parser.parse_args()
    skills_dir = args.skills_dir.resolve()
    usage = load_usage(skills_dir / ".usage.json")
    now = datetime.now(timezone.utc)
    unhealthy = checked = 0
    for skill_file in iter_skills(skills_dir):
        checked += 1
        meta, warnings = frontmatter(skill_file)
        name = str(meta.get("name") or skill_file.parent.name)
        record = usage.get(name, {}) if isinstance(usage.get(name), dict) else {}
        created = parse_dt(record.get("created_at")) or parse_dt(meta.get("created_at"))
        last_used = parse_dt(record.get("last_used_at")) or parse_dt(record.get("last_activity_at")) or created
        use_count = int(record.get("use_count") or 0)
        success_rate = float(record.get("success_rate") or 1.0)
        pinned = bool(record.get("pinned"))
        reasons: list[str] = []
        if not meta.get("name"): reasons.append("missing required frontmatter field: name")
        if not meta.get("description"): reasons.append("missing required frontmatter field: description")
        if last_used and (now - last_used).days > args.ttl_days:
            reasons.append(f"unused for {(now-last_used).days} days")
        if success_rate < 0.70 and use_count >= 5:
            reasons.append(f"success rate {success_rate:.0%} below 70%")
        if use_count == 0 and created and (now-created).days > args.zero_use_grace_days:
            warnings.append(f"never used in {(now-created).days} days")
        print(f"{'HEALTHY' if not reasons else 'NEEDS_ATTENTION'}: {name} ({skill_file.relative_to(skills_dir)})")
        for item in warnings: print(f"  WARN: {item}")
        for item in reasons: print(f"  Reason: {item}")
        if reasons:
            unhealthy += 1
            if args.archive and not pinned:
                print(f"  ARCHIVED_TO: {archive_skill(skills_dir, skill_file, now)}")
            elif args.archive and pinned:
                print("  SKIPPED_ARCHIVE: skill is pinned")
    print(f"Checked {checked} skill(s); {unhealthy} need attention.")
    return 1 if unhealthy else 0


if __name__ == "__main__":
    raise SystemExit(main())
