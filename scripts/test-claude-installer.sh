#!/bin/sh
# Keyless smoke test for scripts/install-claude-code-hooks.sh.
#
#   scripts/test-claude-installer.sh [INSTALLER] [HELPER|-]
#
# Everything runs in a scratch HOME/CLAUDE_CONFIG_DIR/DSHBAR_SUPPORT_DIR with a
# fake `claude --version` script; the real home and ~/.claude are never touched.
# Pass `-` as HELPER to omit --helper and exercise enclosing-bundle discovery.

set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
repo_root=$(CDPATH= cd -- "$script_dir/.." && pwd -P)
installer=${1:-"$repo_root/scripts/install-claude-code-hooks.sh"}
helper_arg=${2:-auto}

if [ "$helper_arg" = auto ]; then
    if [ -n "${DSHBAR_STATUS_WRITER:-}" ] && [ -x "${DSHBAR_STATUS_WRITER}" ]; then
        helper=$DSHBAR_STATUS_WRITER
    elif [ -x "$repo_root/.build/debug/dshbar-status-writer" ]; then
        helper="$repo_root/.build/debug/dshbar-status-writer"
    elif [ -x "$repo_root/.build/DshBar.app/Contents/Helpers/dshbar-status-writer" ]; then
        helper="$repo_root/.build/DshBar.app/Contents/Helpers/dshbar-status-writer"
    elif [ -x "$repo_root/.build/out/Products/Debug/dshbar-status-writer" ]; then
        helper="$repo_root/.build/out/Products/Debug/dshbar-status-writer"
    else
        printf 'test-claude-installer: dshbar-status-writer is not built\n' >&2
        exit 1
    fi
elif [ "$helper_arg" = - ]; then
    helper=
else
    helper=$helper_arg
fi
if [ ! -f "$installer" ]; then
    printf 'test-claude-installer: installer not found: %s\n' "$installer" >&2
    exit 1
fi

scratch=$(mktemp -d "${TMPDIR:-/tmp}/dshbar-claude-installer-test.XXXXXX")
cleanup() {
    rm -rf "$scratch"
}
trap cleanup 0

home="$scratch/home"
support="$scratch/support"
bin="$scratch/bin"
claude="$bin/claude"
failures=0

mkdir -p "$home" "$support" "$bin"
cat > "$claude" <<'SH'
#!/bin/sh
printf '%s (Claude Code)\n' "${FAKE_CLAUDE_VERSION:-2.1.335}"
SH
chmod 755 "$claude"

new_env() {
    config="$scratch/$1"
    settings="$config/settings.json"
    mkdir -p "$config"
    rm -f "$config"/settings.json.bak
}

run_installer() {
    if [ -n "$helper" ]; then
        env HOME="$home" CLAUDE_CONFIG_DIR="$config" DSHBAR_SUPPORT_DIR="$support" \
            PATH="$bin:/usr/bin:/bin:/usr/sbin:/sbin" \
            FAKE_CLAUDE_VERSION="${fake_version:-2.1.335}" \
            /bin/sh "$installer" --helper "$helper" --claude "$claude" "$@"
    else
        env HOME="$home" CLAUDE_CONFIG_DIR="$config" DSHBAR_SUPPORT_DIR="$support" \
            PATH="$bin:/usr/bin:/bin:/usr/sbin:/sbin" \
            FAKE_CLAUDE_VERSION="${fake_version:-2.1.335}" \
            /bin/sh "$installer" --claude "$claude" "$@"
    fi
}

note() {
    printf 'test-claude-installer: %s\n' "$*" >&2
}

assert_file_contains() {
    file=$1
    needle=$2
    label=$3
    if ! grep -Fq -- "$needle" "$file"; then
        note "FAIL: $label (missing '$needle' in $file)"
        failures=$((failures + 1))
    fi
}

assert_file_not_contains() {
    file=$1
    needle=$2
    label=$3
    if grep -Fq -- "$needle" "$file"; then
        note "FAIL: $label (unexpected '$needle' in $file)"
        failures=$((failures + 1))
    fi
}

validate_settings() {
    file=$1
    "$support/ClaudeHooks/dshbar-status-writer" claude-settings validate --settings "$file"
}

# 1. Install with >= 2.1.335: all 13 events, user hooks and unrelated keys preserved,
#    backup and mode preserved, helper copied to a private stable path.
new_env "config-modern"
cat > "$settings" <<'JSON'
{
  "theme": "dark",
  "hooks": {
    "PreToolUse": [
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "/usr/local/bin/user-hook"}]}
    ]
  }
}
JSON
chmod 640 "$settings"
cp "$settings" "$scratch/modern-original.json"
if ! run_installer > "$scratch/install.out" 2> "$scratch/install.err"; then
    note "FAIL: 2.1.335 install failed: $(cat "$scratch/install.err")"
    failures=$((failures + 1))
fi
assert_file_contains "$scratch/install.out" "Installed" "install summary"
assert_file_contains "$scratch/install.out" "Events: 13" "13 events summary"
assert_file_contains "$scratch/install.out" "Restart Claude Code" "restart guidance"
assert_file_not_contains "$scratch/install.err" "warning" "modern install has no warning"
validate_settings "$settings"
for event in SessionStart UserPromptSubmit PreToolUse PermissionRequest PostToolUse \
    PostToolUseFailure MessageDisplay Stop StopFailure Interrupt PreCompact PostCompact SessionEnd; do
    assert_file_contains "$settings" "\"$event\"" "event $event registered"
done
assert_file_contains "$settings" "ClaudeHooks/dshbar-status-writer" "stable helper path in settings"
assert_file_contains "$settings" "/usr/local/bin/user-hook" "user hook preserved"
assert_file_contains "$settings" '"timeout" : 2' "MessageDisplay timeout 2"
if [ ! -f "$settings.bak" ] || ! cmp -s "$settings.bak" "$scratch/modern-original.json"; then
    note "FAIL: .bak is not the exact prior settings bytes"
    failures=$((failures + 1))
fi
if [ "$(stat -f '%Lp' "$settings")" != 640 ]; then
    note "FAIL: settings mode was not preserved (got $(stat -f '%Lp' "$settings"))"
    failures=$((failures + 1))
fi
if [ "$(stat -f '%Lp' "$support/ClaudeHooks")" != 700 ]; then
    note "FAIL: stable helper directory is not 0700"
    failures=$((failures + 1))
fi
if [ ! -x "$support/ClaudeHooks/dshbar-status-writer" ]; then
    note "FAIL: stable helper is not executable"
    failures=$((failures + 1))
fi

# 2. Reinstall is a byte-identical no-op.
cp "$settings" "$scratch/modern-installed.json"
if ! run_installer > "$scratch/reinstall.out" 2> "$scratch/reinstall.err"; then
    note "FAIL: reinstall failed"
    failures=$((failures + 1))
fi
assert_file_contains "$scratch/reinstall.out" "already up to date" "reinstall no-op"
if ! cmp -s "$settings" "$scratch/modern-installed.json"; then
    note "FAIL: reinstall changed settings bytes"
    failures=$((failures + 1))
fi

# 3. Uninstall removes only our handlers and is idempotent.
if ! run_installer --uninstall > "$scratch/uninstall.out" 2> "$scratch/uninstall.err"; then
    note "FAIL: uninstall failed: $(cat "$scratch/uninstall.err")"
    failures=$((failures + 1))
fi
assert_file_contains "$scratch/uninstall.out" "Removed" "uninstall summary"
validate_settings "$settings"
assert_file_contains "$settings" "/usr/local/bin/user-hook" "user hook survives uninstall"
assert_file_not_contains "$settings" "claude-hook" "our handler removed"
assert_file_not_contains "$settings" "ClaudeHooks" "stable helper path removed"
cp "$settings" "$scratch/modern-uninstalled.json"
if ! run_installer --uninstall > "$scratch/uninstall2.out" 2> "$scratch/uninstall2.err"; then
    note "FAIL: second uninstall failed"
    failures=$((failures + 1))
fi
assert_file_contains "$scratch/uninstall2.out" "nothing changed" "idempotent uninstall"
if ! cmp -s "$settings" "$scratch/modern-uninstalled.json"; then
    note "FAIL: second uninstall rewrote settings"
    failures=$((failures + 1))
fi

# 4. Versions below the 2.1.335 floor are refused untouched (no degraded install).
for bad_version in 2.1.334 2.1.330 2.1.214 2.1.145 2.0.9; do
    env_name=$(printf 'config-old-%s' "$bad_version" | tr '.' '-')
    new_env "$env_name"
    printf '{"theme":"light"}\n' > "$settings"
    chmod 640 "$settings"
    cp "$settings" "$scratch/old-original.json"
    metadata_before=$(stat -f '%Lp %m' "$settings")
    fake_version=$bad_version
    saved_support=$support
    support="$scratch/support-old-$bad_version"
    if run_installer > "$scratch/old.out" 2> "$scratch/old.err"; then
        note "FAIL: $bad_version install unexpectedly succeeded"
        failures=$((failures + 1))
    fi
    support=$saved_support
    fake_version=
    if [ -e "$scratch/support-old-$bad_version" ]; then
        note "FAIL: $bad_version refusal created support directory"
        failures=$((failures + 1))
    fi
    if [ -e "$settings.bak" ]; then
        note "FAIL: $bad_version refusal created backup"
        failures=$((failures + 1))
    fi
    if ! cmp -s "$settings" "$scratch/old-original.json"; then
        note "FAIL: $bad_version refusal changed settings"
        failures=$((failures + 1))
    fi
    if [ "$(stat -f '%Lp %m' "$settings")" != "$metadata_before" ]; then
        note "FAIL: $bad_version refusal changed settings mode or mtime"
        failures=$((failures + 1))
    fi
    if [ -s "$scratch/old.out" ]; then
        note "FAIL: $bad_version refusal wrote unexpected stdout: $(cat "$scratch/old.out")"
        failures=$((failures + 1))
    fi
    assert_file_contains "$scratch/old.err" "2.1.335" "refusal for $bad_version mentions minimum 2.1.335"
    assert_file_contains "$scratch/old.err" "CLAUDE_PID" "refusal for $bad_version explains identity risk"
    assert_file_contains "$scratch/old.err" "Stop" "refusal for $bad_version explains Stop arrays risk"
    assert_file_contains "$scratch/old.err" "Interrupt" "refusal for $bad_version explains Interrupt risk"
done

# 4b. A later 2.x release is accepted with all 13 events including Interrupt.
new_env "config-future"
printf '{}\n' > "$settings"
fake_version=2.2.1
if ! run_installer > "$scratch/future.out" 2> "$scratch/future.err"; then
    note "FAIL: 2.2.1 install failed: $(cat "$scratch/future.err")"
    failures=$((failures + 1))
fi
fake_version=
assert_file_contains "$scratch/future.out" "Events: 13" "future event count"
assert_file_contains "$settings" '"Interrupt"' "Interrupt registered for future 2.x"
validate_settings "$settings"

# 5. Parse failures abort untouched (no backup, no helper copy, no temp files).
new_env "config-invalid"
printf 'not json{' > "$settings"
chmod 640 "$settings"
if run_installer > "$scratch/invalid.out" 2> "$scratch/invalid.err"; then
    note "FAIL: invalid JSON install unexpectedly succeeded"
    failures=$((failures + 1))
fi
if [ "$(cat "$settings")" != "not json{" ] || [ ! -f "$settings" ]; then
    note "FAIL: invalid settings file was modified"
    failures=$((failures + 1))
fi
if [ -e "$settings.bak" ]; then
    note "FAIL: .bak created on parse failure"
    failures=$((failures + 1))
fi
if [ "$(stat -f '%Lp' "$settings")" != 640 ]; then
    note "FAIL: mode changed on parse failure"
    failures=$((failures + 1))
fi

# 6. Missing settings: create private dir/file; uninstall is a no-op on missing.
new_env "config-new"
rm -rf "$config"
if ! run_installer > "$scratch/new.out" 2> "$scratch/new.err"; then
    note "FAIL: install into missing settings failed: $(cat "$scratch/new.err")"
    failures=$((failures + 1))
fi
if [ ! -f "$settings" ]; then
    note "FAIL: missing settings were not created"
    failures=$((failures + 1))
elif [ "$(stat -f '%Lp' "$settings")" != 600 ]; then
    note "FAIL: new settings mode is not 0600"
    failures=$((failures + 1))
fi
if [ "$(stat -f '%Lp' "$config")" != 700 ]; then
    note "FAIL: new settings directory mode is not 0700"
    failures=$((failures + 1))
fi
new_env "config-none"
rm -rf "$config"
if ! run_installer --uninstall > "$scratch/none.out" 2> "$scratch/none.err"; then
    note "FAIL: uninstall with missing settings failed"
    failures=$((failures + 1))
fi
assert_file_contains "$scratch/none.out" "nothing changed" "uninstall missing settings"
if [ -e "$config" ]; then
    note "FAIL: uninstall with missing settings created config directory"
    failures=$((failures + 1))
fi

# 7. Managed-hook flags surface a warning.
new_env "config-managed"
printf '{"disableAllHooks":true}\n' > "$settings"
if ! run_installer > "$scratch/managed.out" 2> "$scratch/managed.err"; then
    note "FAIL: install with disableAllHooks failed"
    failures=$((failures + 1))
fi
assert_file_contains "$scratch/managed.err" "disableAllHooks" "managed flag warning"

# 8. Statusline companion (opt-in, default off; wrap passthrough and restore).
user_status="$scratch/user-statusline.sh"
cat > "$user_status" <<'SH'
#!/bin/sh
cat > "$FAKE_CAPTURE_FILE"
printf 'USER_STATUS:%s' "${FAKE_STATUS_ENV:-missing}"
SH
chmod 755 "$user_status"

new_env "config-statusline-off"
cat > "$settings" <<JSON
{
  "theme": "dark",
  "statusLine": {
    "type": "command",
    "command": "$user_status",
    "padding": 2
  }
}
JSON
chmod 640 "$settings"
cp "$settings" "$scratch/statusline-off-original.json"
if ! run_installer > "$scratch/statusline-off.out" 2> "$scratch/statusline-off.err"; then
    note "FAIL: default-off install with a statusLine failed"
    failures=$((failures + 1))
else
    assert_file_not_contains "$scratch/statusline-off.out" "Statusline:" "default off summary omits statusline"
    assert_file_contains "$settings" "$user_status" "default off preserves statusLine command"
    assert_file_not_contains "$settings" "claude-statusline" "default off does not install wrapper"
    validate_settings "$settings"
    if ! run_installer --uninstall > "$scratch/statusline-off-un.out" 2> "$scratch/statusline-off-un.err"; then
        note "FAIL: default-off uninstall failed"
        failures=$((failures + 1))
    else
        assert_file_contains "$settings" "$user_status" "uninstall preserves never-replaced statusLine"
    fi
fi

new_env "config-statusline"
cat > "$settings" <<JSON
{
  "theme": "dark",
  "statusLine": {
    "type": "command",
    "command": "$user_status",
    "padding": 2
  }
}
JSON
chmod 640 "$settings"
cp "$settings" "$scratch/statusline-original.json"
status_dir="$support/statusline-status"
helper_path="$support/ClaudeHooks/dshbar-status-writer"
run_hook() {
    printf '%s' "$1" | env DSHBAR_STATUS_DIR="$status_dir" CLAUDE_PID=$$ "$helper_path" claude-hook
}
run_hook '{"hook_event_name":"SessionStart","session_id":"statusline-smoke","source":"startup","model":"claude-opus-5","cwd":"/tmp/proj"}'
run_hook '{"hook_event_name":"UserPromptSubmit","session_id":"statusline-smoke"}'
run_hook '{"hook_event_name":"Stop","session_id":"statusline-smoke","background_tasks":[],"session_crons":[]}'
record_file=$(find "$status_dir" -name '*.json' -type f | head -1)
test -n "$record_file" || { note "FAIL: hook record not created"; failures=$((failures + 1)); }
assert_file_contains "$record_file" '"turn_outcome":"completed"' "hook Done record seeded"

fake_version=2.1.335
if ! run_installer --statusline wrap > "$scratch/statusline-wrap.out" 2> "$scratch/statusline-wrap.err"; then
    note "FAIL: statusline wrap install failed: $(cat "$scratch/statusline-wrap.err")"
    failures=$((failures + 1))
else
    assert_file_contains "$scratch/statusline-wrap.out" "Statusline: wrap" "wrap summary"
    assert_file_not_contains "$scratch/statusline-wrap.err" "warning" "wrap has no replace warning"
    validate_settings "$settings"
    assert_file_contains "$settings" "claude-statusline --wrap --state" "wrap wrapper command installed"
    assert_file_contains "$settings" "ClaudeHooks/dshbar-status-writer" "wrap uses stable helper"
    assert_file_contains "$settings" '"padding" : 2' "wrap preserves statusLine padding"
    status_state_dir="$support/ClaudeHooks/statusline-state"
    if [ "$(stat -f '%Lp' "$status_state_dir")" != 700 ]; then
        note "FAIL: statusline state directory is not 0700"
        failures=$((failures + 1))
    fi
    state_file=$(find "$status_state_dir" -name '*.json' -type f | head -1)
    if [ -z "$state_file" ]; then
        note "FAIL: statusline original state was not recorded"
        failures=$((failures + 1))
    else
        if [ "$(stat -f '%Lp' "$state_file")" != 600 ]; then
            note "FAIL: statusline state file is not 0600"
            failures=$((failures + 1))
        fi
        assert_file_contains "$state_file" "$user_status" "state records original command"
        assert_file_contains "$state_file" '"present" : true' "state records original present"
    fi
    wrapper=$(sed -n 's/^[[:space:]]*"command" : "\(.*claude-statusline.*\)",$/\1/p' "$settings" | head -1)
    if [ -z "$wrapper" ]; then
        note "FAIL: could not extract installed wrapper command from settings"
        failures=$((failures + 1))
    else
        payload_file="$scratch/statusline-payload.json"
        printf '%s' '{"session_id":"statusline-smoke","context_window":{"total_input_tokens":50000,"context_window_size":200000,"used_percentage":1.25},"transcript_path":"/tmp/CANARY_SHELL_TRANSCRIPT"}' > "$payload_file"
        capture_file="$scratch/statusline-captured-stdin"
        printf 'USER_STATUS:present' > "$scratch/statusline-expected.out"
        if ! env HOME="$home" CLAUDE_CONFIG_DIR="$config" DSHBAR_SUPPORT_DIR="$support" \
            PATH="$bin:/usr/bin:/bin" CLAUDE_PID=$$ DSHBAR_STATUS_DIR="$status_dir" \
            FAKE_STATUS_ENV=present FAKE_CAPTURE_FILE="$capture_file" \
            /bin/sh -c "$wrapper" < "$payload_file" \
            > "$scratch/statusline-wrapper.out" 2> "$scratch/statusline-wrapper.err"; then
            note "FAIL: wrapped statusline command failed"
            failures=$((failures + 1))
        fi
        if ! cmp -s "$scratch/statusline-expected.out" "$scratch/statusline-wrapper.out"; then
            note "FAIL: wrapped statusline did not preserve original stdout byte-identically"
            failures=$((failures + 1))
        fi
        if ! cmp -s "$payload_file" "$capture_file"; then
            note "FAIL: wrapped statusline did not forward original stdin byte-identically"
            failures=$((failures + 1))
        fi
        assert_file_not_contains "$scratch/statusline-wrapper.err" "error" "wrapper stderr clean"
        assert_file_contains "$record_file" '"context_percent"' "wrapped statusline published context percent"
        assert_file_contains "$record_file" '"turn_outcome":"completed"' "statusline preserves Done outcome"
        assert_file_not_contains "$record_file" "CANARY_SHELL_TRANSCRIPT" "statusline does not store transcript path"
    fi
    cp "$settings" "$scratch/statusline-installed.json"
    if [ -n "$state_file" ]; then cp "$state_file" "$scratch/statusline-state-saved.json"; fi
    if ! run_installer --statusline wrap > "$scratch/statusline-reinstall.out" 2> "$scratch/statusline-reinstall.err"; then
        note "FAIL: statusline wrap reinstall failed"
        failures=$((failures + 1))
    else
        assert_file_contains "$scratch/statusline-reinstall.out" "already up to date" "statusline reinstall no-op"
        if ! cmp -s "$settings" "$scratch/statusline-installed.json"; then
            note "FAIL: statusline reinstall changed settings bytes"
            failures=$((failures + 1))
        fi
        if [ -n "$state_file" ] && ! cmp -s "$state_file" "$scratch/statusline-state-saved.json"; then
            note "FAIL: statusline reinstall overwrote recorded original state"
            failures=$((failures + 1))
        fi
    fi
    if ! run_installer --uninstall > "$scratch/statusline-un.out" 2> "$scratch/statusline-un.err"; then
        note "FAIL: statusline uninstall failed"
        failures=$((failures + 1))
    else
        validate_settings "$settings"
        assert_file_contains "$settings" "$user_status" "uninstall restores original statusLine command"
        assert_file_contains "$settings" '"padding" : 2' "uninstall restores statusLine extra keys"
        assert_file_not_contains "$settings" "dshbar-status-writer" "uninstall removes wrapper command"
        assert_file_contains "$settings" '"theme" : "dark"' "uninstall preserves unrelated keys"
        if [ -n "$state_file" ] && [ -e "$state_file" ]; then
            note "FAIL: statusline uninstall left state file behind"
            failures=$((failures + 1))
        fi
        cp "$settings" "$scratch/statusline-uninstalled.json"
        if ! run_installer --uninstall > "$scratch/statusline-un2.out" 2> "$scratch/statusline-un2.err"; then
            note "FAIL: second statusline uninstall failed"
            failures=$((failures + 1))
        else
            assert_file_contains "$scratch/statusline-un2.out" "nothing changed" "idempotent statusline uninstall"
            if ! cmp -s "$settings" "$scratch/statusline-uninstalled.json"; then
                note "FAIL: second statusline uninstall rewrote settings"
                failures=$((failures + 1))
            fi
        fi
    fi
fi

# Explicit replace warns, does not chain, and uninstall restores the original.
new_env "config-statusline-replace"
cat > "$settings" <<JSON
{
  "statusLine": {
    "type": "command",
    "command": "$user_status",
    "padding": 2
  }
}
JSON
cp "$settings" "$scratch/statusline-replace-original.json"
if ! run_installer --statusline replace > "$scratch/statusline-replace.out" 2> "$scratch/statusline-replace.err"; then
    note "FAIL: statusline replace install failed"
    failures=$((failures + 1))
else
    assert_file_contains "$scratch/statusline-replace.err" "warning" "replace warning"
    assert_file_contains "$scratch/statusline-replace.err" "statusLine" "replace warning mentions statusLine"
    assert_file_contains "$scratch/statusline-replace.out" "Statusline: replace" "replace summary"
    validate_settings "$settings"
    assert_file_contains "$settings" "claude-statusline" "replace installs helper"
    assert_file_not_contains "$settings" "--wrap" "replace does not chain original"
    if ! run_installer --uninstall > "$scratch/statusline-replace-un.out" 2> "$scratch/statusline-replace-un.err"; then
        note "FAIL: statusline replace uninstall failed"
        failures=$((failures + 1))
    else
        validate_settings "$settings"
        assert_file_contains "$settings" "$user_status" "replace uninstall restores original statusLine"
        assert_file_contains "$settings" '"padding" : 2' "replace uninstall restores extra keys"
        assert_file_not_contains "$settings" "dshbar-status-writer" "replace uninstall removes wrapper"
    fi
fi

# Downloads: the copied helper must not stay quarantined, and a helper that macOS kills is explained.
approved="$scratch/approved-helper"
cp "${helper:-$support/ClaudeHooks/dshbar-status-writer}" "$approved"
xattr -w com.apple.quarantine "00c1;676960f0;Safari;" "$approved"
new_env "config-quarantine"
saved_helper=$helper
helper=$approved
if ! run_installer > "$scratch/quarantine.out" 2>&1; then
    note "FAIL: install from an approved download: $(cat "$scratch/quarantine.out")"
    failures=$((failures + 1))
elif xattr -p com.apple.quarantine "$support/ClaudeHooks/dshbar-status-writer" >/dev/null 2>&1; then
    note "FAIL: the installed helper is still quarantined"
    failures=$((failures + 1))
fi
printf '#!/bin/sh\nkill -9 $$\n' > "$scratch/killed-helper"
chmod 755 "$scratch/killed-helper"
helper="$scratch/killed-helper"
if run_installer > "$scratch/killed.out" 2>&1 || ! grep -q 'xattr -dr com.apple.quarantine' "$scratch/killed.out"; then
    note "FAIL: a blocked helper is not explained"
    failures=$((failures + 1))
fi
helper=$saved_helper

if [ "$failures" -ne 0 ]; then
    note "$failures smoke check(s) failed"
    exit 1
fi
printf 'test-claude-installer: smoke checks passed\n'
