#!/usr/bin/env bash
# tests/engine/openclaw_config_test.sh -- the one OpenClaw config rewrite.
#
# The TUI and the app both call _openclaw_apply_config. Every clause in it is a
# device bug (unrecognized keys that stop the gateway, plugins re-disabled on every
# update, dmPolicy silently revoking slash commands), so this fixture pins the
# behaviour rather than the implementation.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

t_begin "engine: OpenClaw config rewrite"
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT

# shellcheck source=/dev/null
. "$REPO_ROOT/lib/tools/openclaw.sh"

cfg="$TMP/openclaw.json"
cat >"$cfg" <<'JSON'
{
  "channelToken": "YOUR_BOT_TOKEN",
  "disableAudio": true,
  "ui": {"showSystemPrompt": true},
  "gateway": {},
  "plugins": {
    "entries": {
      "telegram": {"botToken": "x"},
      "ollama": {},
      "memory-core": {"enabled": false},
      "openclaw-honcho": {"enabled": true},
      "zulip": {"enabled": false},
      "kimi-coding": {"enabled": true}
    }
  },
  "channels": {
    "telegram": {"streamMode": "partial", "blockStreaming": true, "streaming": "legacy"},
    "slack": {"nativeStreaming": true, "streaming": {"a": 1}}
  }
}
JSON

_openclaw_apply_config "$cfg"
t_eq 0 "$?" "the rewrite succeeds"
t_eq "local" "$(jq -r '.gateway.mode' "$cfg")" "gateway.mode is pinned to local"
t_eq "allowlist" "$(jq -r '.channels.telegram.dmPolicy' "$cfg")" "telegram dmPolicy is pinned to allowlist"
t_eq "true" "$(jq -r '.plugins.entries.telegram.enabled' "$cfg")" "telegram is enabled"
t_eq "true" "$(jq -r '.plugins.entries.ollama.enabled' "$cfg")" "ollama is enabled"

# Choices the user made are never overwritten, including a deliberately disabled
# memory-core (the device that runs openclaw-honcho instead).
t_eq "false" "$(jq -r '.plugins.entries["memory-core"].enabled' "$cfg")" "a disabled memory-core stays disabled"
t_eq "true" "$(jq -r '.plugins.entries["openclaw-honcho"].enabled' "$cfg")" "a user-enabled plugin stays enabled"
t_eq "false" "$(jq -r '.plugins.entries.zulip.enabled' "$cfg")" "a user-disabled plugin stays disabled"
t_eq "null" "$(jq -r '.plugins.entries["kimi-coding"]' "$cfg")" "the dead kimi-coding entry is dropped"

# Keys 2026.9.x rejects fail config validation outright.
t_eq "false" "$(jq -r 'has("channelToken")' "$cfg")" "channelToken is removed"
t_eq "false" "$(jq -r 'has("disableAudio")' "$cfg")" "disableAudio is removed"
t_eq "null" "$(jq -r '.ui.showSystemPrompt' "$cfg")" "ui.showSystemPrompt is removed"

# Legacy streaming keys are removed; a structured streaming object is left alone.
t_eq "null" "$(jq -r '.channels.telegram.streamMode' "$cfg")" "telegram streamMode is removed"
t_eq "null" "$(jq -r '.channels.telegram.blockStreaming' "$cfg")" "telegram blockStreaming is removed"
t_eq "null" "$(jq -r '.channels.telegram.streaming' "$cfg")" "a non-object telegram streaming value is removed"
t_eq "null" "$(jq -r '.channels.slack.nativeStreaming' "$cfg")" "slack nativeStreaming is removed"
t_eq "1" "$(jq -r '.channels.slack.streaming.a' "$cfg")" "a structured slack streaming object is kept"

# A missing config is a refusal, not a crash or an empty file.
_openclaw_apply_config "$TMP/nope.json"
t_nonzero "$?" "a missing config returns non-zero"

t_exit
