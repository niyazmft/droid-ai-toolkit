#!/usr/bin/env bash
# tests/engine/runner_stdin_test.sh -- a step must not be able to eat the step list.
#
# The runner feeds the spec's steps to its loop through a here-doc. A primitive that reads
# stdin (apt/pkg does, even with -y on a failing transaction) used to consume the remaining
# step JSON: the run then ended after that step and still reported `done 0`. Observed on
# 8x, 2026-12-14, during n8n's optional dependency step.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: a step cannot consume the step list"
t_init
trap t_cleanup EXIT

toolkit="$TMP_ROOT/toolkit"
mkdir -p "$toolkit/actions/zztest" "$toolkit/lib/steps"
cp "$REPO_ROOT/install.sh" "$toolkit/"
cp -R "$REPO_ROOT/lib/." "$toolkit/lib/"
cp -R "$REPO_ROOT/actions/." "$toolkit/actions/"

# A primitive that deliberately reads everything on stdin, then succeeds.
cat >"$toolkit/lib/steps/zz_stdin.sh" <<'EOF'
#!/bin/bash
step_test_read_stdin() {
    local eaten
    eaten=$(cat)
    echo "read ${#eaten} bytes from stdin"
}
EOF

cat >"$toolkit/actions/zztest/stdin.json" <<'EOF'
{
  "schema": 1,
  "id": "zztest.stdin",
  "title": "stdin test",
  "category": "test",
  "requires": {},
  "steps": [
    { "id": "eater", "title": "Read stdin", "run": "step_test_read_stdin" },
    { "id": "after", "title": "Still runs", "run": "step_verify_cmd",
      "args": { "cmd": ["true"] } }
  ]
}
EOF

out=$(
    cd "$toolkit" || exit 1
    TERMUX_VERSION="0.119.0-test" bash install.sh --api run zztest.stdin 2>&1
)
rc=$?
t_eq 0 "$rc" "the run exits 0"
t_eq 2 "$(printf '%s\n' "$out" | jq -s '[.[] | select(.t == "step" and .state == "ok")] | length')" \
    "both steps finish"
t_eq "after" "$(printf '%s\n' "$out" | jq -s -r '[.[] | select(.t == "step" and .state == "ok")][-1].id')" \
    "the step after the stdin reader still runs"

t_exit
