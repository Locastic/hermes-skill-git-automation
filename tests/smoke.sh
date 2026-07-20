#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for script in "$ROOT"/scripts/*.sh; do bash -n "$script"; done
python3 -m py_compile "$ROOT"/scripts/*.py
if "$ROOT/scripts/locastic-promote_skill.sh" >/tmp/locastic-promote-usage.out 2>&1; then exit 1; else test $? -eq 2; fi
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP" /tmp/locastic-promote-usage.out' EXIT
mkdir -p "$TMP/skills/demo/example"
cat > "$TMP/skills/demo/example/SKILL.md" <<'SKILL'
---
name: example
description: Example skill for smoke testing
---
# Example
Do not perform external writes.
SKILL
HERMES_HOME="$TMP" HERMES_SKILLS_DIR="$TMP/skills" "$ROOT/scripts/locastic-skill_validator.py" "$TMP/skills/demo/example/SKILL.md"
HERMES_HOME="$TMP" HERMES_SKILLS_DIR="$TMP/skills" "$ROOT/scripts/locastic-skill_health_check.py"
git -C "$TMP/skills" init -q
git -C "$TMP/skills" config user.name "Locastic Smoke Test"
git -C "$TMP/skills" config user.email "smoke@example.invalid"
git -C "$TMP/skills" add .
git -C "$TMP/skills" commit -qm "test: seed skills"

mkdir -p "$TMP/skills/staging/new-skill"
cat > "$TMP/skills/staging/new-skill/SKILL.md" <<'SKILL'
---
name: new-skill
description: Promoted smoke-test skill
metadata:
  hermes:
    category: devops
---
# New skill
Never perform external writes during this smoke test.
SKILL
if HERMES_HOME="$TMP" HERMES_SKILLS_DIR="$TMP/skills" "$ROOT/scripts/locastic-promote_skill.sh" new-skill ../escaped-category reviewer "Traversal probe"; then
  echo "traversal probe unexpectedly succeeded" >&2; exit 1
fi
test ! -e "$TMP/escaped-category"

printf '\nTracked local edit\n' >> "$TMP/skills/demo/example/SKILL.md"
if HERMES_HOME="$TMP" HERMES_SKILLS_DIR="$TMP/skills" "$ROOT/scripts/locastic-promote_skill.sh" new-skill devops reviewer "Dirty-tree probe"; then
  echo "dirty-tree probe unexpectedly succeeded" >&2; exit 1
fi
test ! -e "$TMP/skills/devops/new-skill"
git -C "$TMP/skills" restore demo/example/SKILL.md

mkdir -p "$TMP/skills/staging/leaky/scripts"
cat > "$TMP/skills/staging/leaky/SKILL.md" <<'SKILL'
---
name: leaky
description: Recursive credential scan fixture
---
# Leaky fixture
Never promote hardcoded credentials.
SKILL
printf 'API_TOKEN="actualsecretvalue999"\n' > "$TMP/skills/staging/leaky/scripts/config.py"
LEAK_HEAD="$(git -C "$TMP/skills" rev-parse HEAD)"
if HERMES_HOME="$TMP" HERMES_SKILLS_DIR="$TMP/skills" "$ROOT/scripts/locastic-promote_skill.sh" leaky devops reviewer "Recursive leak probe"; then
  echo "recursive credential probe unexpectedly succeeded" >&2; exit 1
fi
test "$(git -C "$TMP/skills" rev-parse HEAD)" = "$LEAK_HEAD"
test ! -e "$TMP/skills/devops/leaky"
! git -C "$TMP/skills" grep -q 'actualsecretvalue999' HEAD

HERMES_HOME="$TMP" HERMES_SKILLS_DIR="$TMP/skills" "$ROOT/scripts/locastic-promote_skill.sh" new-skill devops reviewer "Smoke test"
test -f "$TMP/skills/devops/new-skill/SKILL.md"
test -f "$TMP/skills/staging/new-skill/SKILL.md"
test "$(git -C "$TMP/skills" log -1 --pretty=%s)" = "promote: devops/new-skill"

mkdir -p "$TMP/bad"
cat > "$TMP/bad/SKILL.md" <<'SKILL'
---
name: bad
description: Credential leak fixture
---
# Bad
Never publish this.
API_TOKEN=actualsecretvalue123
SKILL
if "$ROOT/scripts/locastic-skill_validator.py" "$TMP/bad/SKILL.md"; then
  echo "credential validator probe unexpectedly succeeded" >&2; exit 1
fi

mkdir -p "$TMP/ph"
cat > "$TMP/ph/SKILL.md" <<'SKILL'
---
name: ph
description: Placeholder values are allowed
---
# Placeholder
Never commit real secrets.
GITHUB_TOKEN=${GITHUB_TOKEN}
API_KEY=<your-api-key>
SKILL
"$ROOT/scripts/locastic-skill_validator.py" "$TMP/ph/SKILL.md"

mkdir -p "$TMP/bypass"
cat > "$TMP/bypass/SKILL.md" <<'SKILL'
---
name: bypass
description: Marker bypass fixture
---
# Bypass
Never publish this.
PASSWORD=Str0ng$ecretValue
SKILL
if "$ROOT/scripts/locastic-skill_validator.py" "$TMP/bypass/SKILL.md"; then
  echo "marker-bypass probe unexpectedly succeeded" >&2; exit 1
fi

printf '\nWatcher-safe change\n' >> "$TMP/skills/demo/example/SKILL.md"
printf 'DO_NOT_COMMIT=1\n' > "$TMP/skills/.env"
printf 'runtime\n' > "$TMP/skills/runtime.log"
HERMES_HOME="$TMP" HERMES_SKILLS_DIR="$TMP/skills" "$ROOT/scripts/locastic-skill_watcher.sh" --once
LAST_FILES="$(git -C "$TMP/skills" show --name-only --format= HEAD)"
grep -qx 'demo/example/SKILL.md' <<<"$LAST_FILES"
! grep -qE '(^|/)(\.env|runtime\.log)$' <<<"$LAST_FILES"

git -C "$TMP/skills" rev-parse HEAD > "$TMP/head-before"
printf '\nAPI_TOKEN=actualsecretvalue456\n' >> "$TMP/skills/demo/example/SKILL.md"
HERMES_HOME="$TMP" HERMES_SKILLS_DIR="$TMP/skills" "$ROOT/scripts/locastic-skill_watcher.sh" --once
test "$(git -C "$TMP/skills" rev-parse HEAD)" = "$(cat "$TMP/head-before")"
git -C "$TMP/skills" restore demo/example/SKILL.md

git -C "$TMP/skills" rev-parse HEAD > "$TMP/head-before-nul"
mkdir -p "$TMP/skills/demo/example/scripts"
printf 'ghp_0123456789012345678901234567\0padding\n' > "$TMP/skills/demo/example/scripts/blob.bin"
HERMES_HOME="$TMP" HERMES_SKILLS_DIR="$TMP/skills" "$ROOT/scripts/locastic-skill_watcher.sh" --once
test "$(git -C "$TMP/skills" rev-parse HEAD)" = "$(cat "$TMP/head-before-nul")"
rm -rf "$TMP/skills/demo/example/scripts"

HERMES_HOME="$TMP" "$ROOT/scripts/locastic-skill_auditor.py" record --skill example --operation create --content-file "$TMP/skills/demo/example/SKILL.md"
test "$(wc -l < "$TMP/audit/skill-mutations.jsonl")" -eq 3
# Pre-publish leak tripwire: no personal/machine home paths, private git hosts, or key material.
# (smoke.sh is excluded so these guard patterns never match themselves.)
! grep -RqiE "/Users/|/home/[a-z]+/|/root/|gitlab\\.com|BEGIN (RSA|OPENSSH|EC) PRIVATE KEY" "$ROOT" --exclude-dir=.git --exclude-dir=__pycache__ --exclude=smoke.sh --exclude='*.pyc'
echo "smoke tests passed"
