#!/usr/bin/env bash
# Validate and promote a staged/imported skill into the active category tree.
# Portable across macOS and Linux:
#   - locking uses an atomic mkdir mutex (no flock dependency)
#   - compatible with bash 3.2 (no readarray)
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage:
  locastic-promote_skill.sh <source-path|staged-name> <category> <reviewer> <reason>
  locastic-promote_skill.sh <source-path|staged-name> <reviewer> <reason>
EOF
}
[[ $# -ge 3 && $# -le 4 ]] || { usage; exit 2; }

HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
SKILLS_DIR="${HERMES_SKILLS_DIR:-$HERMES_HOME/skills}"
STAGING_DIR="$SKILLS_DIR/staging"
AUDIT_LOG="${HERMES_SKILL_AUDIT_LOG:-$HERMES_HOME/audit/skill-mutations.jsonl}"
RUN_DIR="$HERMES_HOME/run"
LOCK_DIR="$RUN_DIR/skill-git-automation.lock.d"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VALIDATOR="${HERMES_SKILL_VALIDATOR:-$SCRIPT_DIR/locastic-skill_validator.py}"
INPUT="$1"
if [[ $# -eq 4 ]]; then CATEGORY_ARG="$2"; REVIEWER="$3"; REASON="$4";
else CATEGORY_ARG=""; REVIEWER="$2"; REASON="$3"; fi

for command in git python3 realpath mktemp; do
  command -v "$command" >/dev/null 2>&1 || { echo "[FAIL] Missing command: $command" >&2; exit 1; }
done
[[ -d "$SKILLS_DIR/.git" ]] || { echo "[FAIL] Not a Git repository: $SKILLS_DIR" >&2; exit 1; }
[[ -f "$VALIDATOR" ]] || { echo "[FAIL] Validator not found: $VALIDATOR" >&2; exit 1; }
mkdir -p "$(dirname "$AUDIT_LOG")" "$RUN_DIR"

acquire_lock() {
  local tries=0 owner
  while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    owner="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
    if [[ -n "$owner" ]] && ! kill -0 "$owner" 2>/dev/null; then
      rm -rf "$LOCK_DIR" 2>/dev/null || true
      continue
    fi
    tries=$((tries + 1))
    if [[ "$tries" -ge 60 ]]; then
      echo "[FAIL] Another skill-git operation holds the lock (pid ${owner:-unknown})." >&2
      return 1
    fi
    sleep 1
  done
  echo "$$" >"$LOCK_DIR/pid" 2>/dev/null || true
  return 0
}
release_lock() { rm -rf "$LOCK_DIR" 2>/dev/null || true; }

resolve_source() {
  local candidate
  for candidate in "$INPUT" "$STAGING_DIR/$INPUT" "$STAGING_DIR/$INPUT/SKILL.md"; do
    [[ -e "$candidate" ]] && { realpath "$candidate"; return 0; }
  done
  return 1
}
SOURCE="$(resolve_source)" || { echo "[FAIL] Source not found: $INPUT" >&2; exit 1; }
if [[ -d "$SOURCE" ]]; then SKILL_MD="$SOURCE/SKILL.md"; SOURCE_DIR="$SOURCE";
elif [[ "$(basename "$SOURCE")" == "SKILL.md" ]]; then SKILL_MD="$SOURCE"; SOURCE_DIR="$(dirname "$SOURCE")";
else echo "[FAIL] Source must be a skill directory or a SKILL.md file: $SOURCE" >&2; exit 1; fi
[[ -f "$SKILL_MD" ]] || { echo "[FAIL] Source does not contain SKILL.md: $SOURCE" >&2; exit 1; }
python3 "$VALIDATOR" "$SKILL_MD"

META_OUTPUT="$(python3 - "$SKILL_MD" "$CATEGORY_ARG" "$SKILLS_DIR" <<'PY'
from pathlib import Path
import re, sys, yaml

def component(value):
    value = value.strip().lower()
    if value in {"", ".", ".."}:
        raise ValueError("empty/dot path component is forbidden")
    value = re.sub(r"[^a-z0-9_-]+", "-", value).strip("-")
    if not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", value):
        raise ValueError(f"invalid path component: {value!r}")
    return value

try:
    path, category_arg, skills_dir = Path(sys.argv[1]), sys.argv[2].strip(), Path(sys.argv[3]).resolve()
    text = path.read_text(encoding="utf-8", errors="strict")
    parts = text.split("---", 2)
    data = yaml.safe_load(parts[1]) if text.startswith("---") and len(parts) >= 3 else {}
    data = data if isinstance(data, dict) else {}
    name_raw = str(data.get("name") or path.parent.name).strip().lower()
    category_raw = category_arg
    if not category_raw:
        hermes = ((data.get("metadata") or {}).get("hermes") or {})
        category_raw = str(hermes.get("category") or data.get("category") or "")
    if not category_raw:
        try:
            rel = path.resolve().relative_to(skills_dir).parts
            if len(rel) >= 3 and rel[0] == "staging": category_raw = rel[1]
            elif len(rel) >= 2 and rel[0] not in {"staging", "archive", "active"}: category_raw = rel[0]
        except ValueError:
            pass
    category_raw = category_raw or "uncategorized"
    if any(part in {"", ".", ".."} for part in category_raw.replace("\\", "/").split("/")):
        raise ValueError("invalid category path")
    name = component(name_raw)
    category = "/".join(component(part) for part in category_raw.replace("\\", "/").split("/"))
    dest = (skills_dir / category / name).resolve(strict=False)
    if not dest.is_relative_to(skills_dir) or dest == skills_dir:
        raise ValueError("destination escapes skill repository")
    cur = skills_dir
    for part in (*category.split("/"), name):
        cur = cur / part
        if cur.exists() and cur.is_symlink():
            raise ValueError(f"symlink destination component is forbidden: {cur}")
    print(name); print(category); print(dest)
except ValueError as exc:
    print(f"[FAIL] invalid skill name/category: {exc}", file=sys.stderr)
    sys.exit(1)
PY
)" || exit 1
{ IFS= read -r SKILL_NAME; IFS= read -r CATEGORY; IFS= read -r DEST_DIR; } <<<"$META_OUTPUT"
REL_DEST="$CATEGORY/$SKILL_NAME"
[[ ! -e "$DEST_DIR" ]] || { echo "[FAIL] Destination already exists: $DEST_DIR" >&2; exit 1; }

acquire_lock || exit 1
trap 'release_lock' EXIT
(
  git -C "$SKILLS_DIR" diff --quiet || { echo "[FAIL] Tracked working-tree changes exist; review them first." >&2; exit 1; }
  git -C "$SKILLS_DIR" diff --cached --quiet || { echo "[FAIL] Staged changes exist; review them first." >&2; exit 1; }
  OLD_HEAD="$(git -C "$SKILLS_DIR" rev-parse HEAD)"
  PARENT="$(dirname "$DEST_DIR")"; mkdir -p "$PARENT"
  TEMP_ROOT="$(mktemp -d "$PARENT/.locastic-promote.XXXXXX")"
  TEMP_DEST="$TEMP_ROOT/content"; mkdir -p "$TEMP_DEST"
  cp -a "$SOURCE_DIR/." "$TEMP_DEST/"
  python3 "$VALIDATOR" "$TEMP_DEST/SKILL.md"
  [[ ! -e "$DEST_DIR" ]] || { echo "[FAIL] Destination already exists: $DEST_DIR" >&2; rm -rf -- "$TEMP_ROOT"; exit 1; }

  SUCCESS=0; COMMITTED=0
  cleanup() {
    rc=$?
    rm -rf -- "$TEMP_ROOT"
    if [[ $SUCCESS -ne 1 ]]; then
      if [[ $COMMITTED -eq 1 ]]; then git -C "$SKILLS_DIR" reset --hard "$OLD_HEAD" >/dev/null;
      else git -C "$SKILLS_DIR" restore --staged -- "$REL_DEST" 2>/dev/null || true; rm -rf -- "$DEST_DIR"; fi
      echo "[ROLLBACK] Promotion did not complete; source was preserved." >&2
    fi
    exit "$rc"
  }
  trap cleanup EXIT INT TERM

  mv "$TEMP_DEST" "$DEST_DIR"
  git -C "$SKILLS_DIR" add -A -- "$REL_DEST"
  git -C "$SKILLS_DIR" diff --cached --quiet && { echo "[FAIL] No destination change staged." >&2; exit 1; }
  git -C "$SKILLS_DIR" commit -m "promote: $REL_DEST

Reviewer: $REVIEWER
Reason: $REASON
Timestamp: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  COMMITTED=1
  COMMIT_SHA="$(git -C "$SKILLS_DIR" rev-parse HEAD)"
  python3 - "$AUDIT_LOG" "$SKILL_NAME" "$CATEGORY" "$REVIEWER" "$REASON" "$COMMIT_SHA" <<'PY'
import json, os, sys
from datetime import datetime, timezone
log, skill, category, reviewer, reason, commit = sys.argv[1:]
entry = {"event":"promote", "skill":skill, "category":category, "reviewer":reviewer,
         "reason":reason, "commit":commit,
         "timestamp":datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}
flags = os.O_WRONLY | os.O_CREAT | os.O_APPEND
fd = os.open(log, flags, 0o600)
try:
    os.write(fd, (json.dumps(entry, ensure_ascii=False) + "\n").encode())
    os.fsync(fd)
finally:
    os.close(fd)
PY
  SUCCESS=1
  rm -rf -- "$TEMP_ROOT"; trap - EXIT INT TERM
  echo "Promoted $REL_DEST at $COMMIT_SHA"
  echo "[INFO] Source preserved at: $SOURCE"
  if [[ "${HERMES_PROMOTE_PUSH:-0}" == "1" ]]; then
    git -C "$SKILLS_DIR" push origin "$(git -C "$SKILLS_DIR" branch --show-current)"
  else
    echo "[INFO] Local commit created; remote push disabled (set HERMES_PROMOTE_PUSH=1 to opt in)."
  fi
)
