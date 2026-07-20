#!/usr/bin/env bash
# Auto-commit meaningful Hermes skill mutations.
# Portable across macOS and Linux:
#   - locking uses an atomic mkdir mutex (no flock dependency)
#   - continuous watch prefers inotifywait, then fswatch, then a polling fallback
#   - compatible with bash 3.2 (no associative arrays / readarray)
set -euo pipefail

HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
SKILLS_DIR="${HERMES_SKILLS_DIR:-$HERMES_HOME/skills}"
AUDIT_LOG="${HERMES_SKILL_AUDIT_LOG:-$HERMES_HOME/audit/skill-mutations.jsonl}"
RUN_DIR="$HERMES_HOME/run"
LOCK_DIR="$RUN_DIR/skill-git-automation.lock.d"
POLL_INTERVAL="${HERMES_WATCH_POLL_SECONDS:-10}"

for command in git python3; do
  command -v "$command" >/dev/null 2>&1 || { echo "[FAIL] Missing command: $command" >&2; exit 1; }
done
[[ -d "$SKILLS_DIR/.git" ]] || { echo "[FAIL] Not a Git repository: $SKILLS_DIR" >&2; exit 1; }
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
      echo "[SKIP] Could not acquire lock (held by pid ${owner:-unknown})." >&2
      return 1
    fi
    sleep 1
  done
  echo "$$" >"$LOCK_DIR/pid" 2>/dev/null || true
  return 0
}
release_lock() { rm -rf "$LOCK_DIR" 2>/dev/null || true; }

is_allowed_path() {
  local path="$1"
  [[ "$path" != /* && "$path" != *".."* ]] || return 1
  case "/$path/" in
    */.git/*|*/.hub/*|*/archive/*|*/staging/*|*/active/*|*/__pycache__/*) return 1 ;;
  esac
  case "$path" in
    .env|*/.env|.env.*|*/.env.*|.usage.json|*/.usage.json|*.log|*/*.log|*.lock|*/*.lock|*.pyc|*/*.pyc|*.tmp|*/*.tmp|*.swp|*/*.swp|*~) return 1 ;;
    .gitignore|*/SKILL.md|*/references/*|*/templates/*|*/scripts/*|*/assets/*) return 0 ;;
    *) return 1 ;;
  esac
}

stage_allowed_changes() {
  local path
  while IFS= read -r -d '' path; do
    if is_allowed_path "$path"; then git -C "$SKILLS_DIR" add -A -- "$path"; fi
  done < <(git -C "$SKILLS_DIR" diff --name-only -z)
  while IFS= read -r -d '' path; do
    if is_allowed_path "$path"; then git -C "$SKILLS_DIR" add -A -- "$path"; fi
  done < <(git -C "$SKILLS_DIR" ls-files --others --exclude-standard -z)
  return 0
}

staged_content_is_safe() {
  python3 - "$SKILLS_DIR" <<'PY'
from pathlib import Path
import re, subprocess, sys
repo = Path(sys.argv[1])
raw = subprocess.run(["git", "-C", str(repo), "diff", "--cached", "--name-only", "-z"], check=True, capture_output=True).stdout
paths = [p.decode("utf-8", "strict") for p in raw.split(b"\0") if p]
private_key = re.compile(rb"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----")
known_token = re.compile(rb"(?:gh[pousr]_[A-Za-z0-9]{20,}|sk-[A-Za-z0-9_-]{20,})")
assignment = re.compile(r"(?im)^\s*(?:export\s+)?[A-Za-z0-9_]*(?:password|secret|token|api_key)[A-Za-z0-9_]*\s*[:=]\s*['\"]?([^\s#'\"]+)")
placeholder_words = ("[redacted]", "example", "dummy", "changeme", "placeholder", "your-", "your_", "xxxx", "****")
def is_placeholder(value):
    v = value.strip().lower()
    if not v:
        return True
    if v[0] == "$" or v.startswith("{{"):
        return True
    if v.startswith("<") and v.endswith(">"):
        return True
    return any(word in v for word in placeholder_words)
bad = []
for path in paths:
    proc = subprocess.run(["git", "-C", str(repo), "show", f":{path}"], capture_output=True)
    if proc.returncode != 0:
        continue
    data = proc.stdout
    if private_key.search(data) or known_token.search(data):
        bad.append(path); continue
    if b"\0" in data:
        continue
    text = data.decode("utf-8", "replace")
    for match in assignment.finditer(text):
        if not is_placeholder(match.group(1)):
            bad.append(path); break
if bad:
    print("[BLOCKED] Potential credential material in staged files:", file=sys.stderr)
    for path in sorted(set(bad)): print(f"  {path}", file=sys.stderr)
    raise SystemExit(1)
PY
}

commit_pending_changes() {
  acquire_lock || return 0
  local rc=0
  (
    if ! git -C "$SKILLS_DIR" diff --cached --quiet; then
      echo "[SKIP] Pre-existing staged changes detected; watcher will not modify the index." >&2
      exit 0
    fi
    stage_allowed_changes
    git -C "$SKILLS_DIR" diff --cached --quiet && exit 0
    if ! staged_content_is_safe; then
      git -C "$SKILLS_DIR" restore --staged :/
      echo "[BLOCKED] No watcher commit created." >&2
      exit 0
    fi
    timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    changed="$(git -C "$SKILLS_DIR" diff --cached --name-status | sed -n '1,5p')"
    git -C "$SKILLS_DIR" commit -m "skill-mutation: $timestamp

Changed files:
$changed

Source: hermes-session auto-commit
Review-status: staging"
    commit_sha="$(git -C "$SKILLS_DIR" rev-parse HEAD)"
    files_json="$(git -C "$SKILLS_DIR" show --name-only --format= HEAD | python3 -c 'import json,sys; print(json.dumps([x.strip() for x in sys.stdin if x.strip()]))')"
    python3 - "$AUDIT_LOG" "$timestamp" "$commit_sha" "$files_json" <<'PY'
import json, os, sys
path, timestamp, commit, files_json = sys.argv[1:]
entry = {"timestamp": timestamp, "event": "auto_commit", "commit": commit,
         "files": json.loads(files_json), "review_status": "staging"}
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
with os.fdopen(fd, "a", encoding="utf-8") as handle:
    handle.write(json.dumps(entry, ensure_ascii=False) + "\n")
PY
    echo "Committed skill mutation: $commit_sha"
  ) || rc=$?
  release_lock
  return "$rc"
}

if [[ "${1:-}" == "--once" ]]; then
  commit_pending_changes
  exit 0
fi
if [[ $# -ne 0 ]]; then
  echo "Usage: $(basename "$0") [--once]" >&2
  exit 2
fi

echo "Watching $SKILLS_DIR for meaningful skill changes..."

if command -v inotifywait >/dev/null 2>&1; then
  inotifywait -m -r -e close_write,moved_to,moved_from,delete,create "$SKILLS_DIR" \
    --exclude '(\.git|\.env|\.usage\.json|\.curator_state|\.hub/|\.curator_backups/|archive/|staging/|__pycache__|\.pyc$|\.log$|\.lock$)' |
  while read -r _directory _events _filename; do
    sleep 2
    commit_pending_changes || true
  done
elif command -v fswatch >/dev/null 2>&1; then
  echo "[INFO] inotifywait not found; using fswatch." >&2
  fswatch -r -e '/\.git/' -e '/\.hub/' -e '/archive/' -e '/staging/' -e '__pycache__' "$SKILLS_DIR" |
  while read -r _event; do
    sleep 2
    commit_pending_changes || true
  done
else
  echo "[INFO] Neither inotifywait nor fswatch found; polling every ${POLL_INTERVAL}s." >&2
  while true; do
    sleep "$POLL_INTERVAL"
    commit_pending_changes || true
  done
fi
