#!/usr/bin/env python3
from __future__ import annotations

import argparse
import re
from pathlib import Path
from typing import Any

import yaml

REQUIRED_FIELDS = ("name", "description")
MAX_SCAN_BYTES = 10 * 1024 * 1024
HIGH_RISK_PATTERNS = {
    "recursive forced deletion": r"\brm\s+-[^\n]*r[^\n]*f|\brm\s+-[^\n]*f[^\n]*r",
    "destructive SQL": r"\bDROP\s+(?:TABLE|DATABASE)\b",
    "Python eval": r"\beval\s*\(",
    "Python os.system": r"\bos\.system\s*\(",
    "shell=True subprocess": r"\bsubprocess\.[A-Za-z_]+\([^\n]*shell\s*=\s*True",
    "private key material": r"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----",
    "known credential token format": r"(?:gh[pousr]_[A-Za-z0-9]{20,}|sk-[A-Za-z0-9_-]{20,})",
}
SECRET_ASSIGNMENT = re.compile(
    r"(?im)^\s*(?:export\s+)?[A-Za-z0-9_]*(?:password|secret|token|api_key)[A-Za-z0-9_]*\s*[:=]\s*['\"]?([^\s#'\"]+)"
)
PLACEHOLDER_WORDS = ("[redacted]", "example", "dummy", "changeme", "placeholder", "your-", "your_", "xxxx", "****")


def is_placeholder(value: str) -> bool:
    v = value.strip().lower()
    if not v:
        return True
    if v[0] == "$" or v.startswith("{{"):
        return True
    if v.startswith("<") and v.endswith(">"):
        return True
    return any(word in v for word in PLACEHOLDER_WORDS)


def parse_frontmatter(text: str) -> dict[str, Any]:
    if not text.startswith("---"):
        raise ValueError("missing YAML frontmatter")
    parts = text.split("---", 2)
    if len(parts) < 3:
        raise ValueError("malformed YAML frontmatter")
    data = yaml.safe_load(parts[1]) or {}
    if not isinstance(data, dict):
        raise ValueError("frontmatter must be a mapping")
    return data


def scan_tree(root: Path) -> list[str]:
    issues: list[str] = []
    for path in sorted(root.rglob("*")):
        rel = path.relative_to(root)
        if path.is_symlink():
            issues.append(f"{rel}: symbolic links are forbidden")
            continue
        if not path.is_file():
            continue
        size = path.stat().st_size
        if size > MAX_SCAN_BYTES:
            issues.append(f"{rel}: file exceeds {MAX_SCAN_BYTES} byte scan limit")
            continue
        data = path.read_bytes()
        for label, pattern in HIGH_RISK_PATTERNS.items():
            if re.search(pattern.encode(), data, re.IGNORECASE):
                issues.append(f"{rel}: high-risk pattern detected: {label}")
        if b"\0" in data:
            continue
        text = data.decode("utf-8", errors="replace")
        for match in SECRET_ASSIGNMENT.finditer(text):
            if not is_placeholder(match.group(1)):
                issues.append(f"{rel}: potential hardcoded credential assignment detected")
                break
    return issues


def validate(path: Path, max_lines: int) -> dict[str, Any]:
    text = path.read_text(encoding="utf-8", errors="strict")
    issues: list[str] = []
    warnings: list[str] = []
    try:
        metadata = parse_frontmatter(text)
    except (ValueError, yaml.YAMLError) as exc:
        metadata = {}
        issues.append(str(exc))
    for field in REQUIRED_FIELDS:
        if not str(metadata.get(field) or "").strip():
            issues.append(f"missing required frontmatter field: {field}")
    issues.extend(scan_tree(path.parent))
    lines = text.splitlines()
    if len(lines) > max_lines:
        warnings.append(f"skill has {len(lines)} lines (review threshold: {max_lines})")
    if "do not" not in text.lower() and "never" not in text.lower():
        warnings.append("no explicit negative boundary found")
    return {"passed": not issues, "issues": issues, "warnings": warnings, "path": str(path)}


def main() -> int:
    parser = argparse.ArgumentParser(description="Validate a Hermes skill and recursively scan its complete directory.")
    parser.add_argument("skill_file", type=Path, help="Path to the skill's SKILL.md")
    parser.add_argument("--max-lines", type=int, default=1000)
    args = parser.parse_args()
    if not args.skill_file.is_file() or args.skill_file.name != "SKILL.md":
        parser.error(f"not a SKILL.md file: {args.skill_file}")
    result = validate(args.skill_file, args.max_lines)
    print(f"[{'PASS' if result['passed'] else 'FAIL'}] {args.skill_file}")
    for warning in result["warnings"]:
        print(f"  WARN: {warning}")
    for issue in result["issues"]:
        print(f"  ERROR: {issue}")
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
