#!/bin/sh
# Keyless smoke test for scripts/install-codex-hooks.sh.
#
#   scripts/test-codex-installer.sh [INSTALLER] [HELPER|-]
#
# Everything runs in a scratch HOME/CODEX_HOME/DSHBAR_SUPPORT_DIR with a fake
# `codex --version` script; the real home and ~/.codex are never touched.
# Pass `-` as HELPER to omit --helper and exercise enclosing-bundle discovery.

set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
repo_root=$(CDPATH= cd -- "$script_dir/.." && pwd -P)
installer=${1:-"$repo_root/scripts/install-codex-hooks.sh"}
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
        printf 'test-codex-installer: dshbar-status-writer is not built\n' >&2
        exit 1
    fi
elif [ "$helper_arg" = - ]; then
    helper=
else
    helper=$helper_arg
fi
if [ ! -f "$installer" ]; then
    printf 'test-codex-installer: installer not found: %s\n' "$installer" >&2
    exit 1
fi

scratch=$(mktemp -d "${TMPDIR:-/tmp}/dshbar-codex-installer-test.XXXXXX")
cleanup() {
    rm -rf "$scratch"
}
trap cleanup 0

home="$scratch/home"
support="$scratch/support"
bin="$scratch/bin"
codex="$bin/codex"
failures=0

mkdir -p "$home" "$support" "$bin"
cat > "$codex" <<'SH'
#!/bin/sh
if [ "${FAKE_CODEX_FAIL:-0}" = 1 ]; then
  echo "fake codex failure" >&2
  exit 7
fi
if [ -n "${FAKE_CODEX_OUTPUT:-}" ]; then
  printf '%s\n' "$FAKE_CODEX_OUTPUT"
  exit 0
fi
printf 'codex-cli %s\n' "${FAKE_CODEX_VERSION:-0.177.4}"
SH
chmod 755 "$codex"

new_env() {
    config="$scratch/$1"
    hooks="$config/hooks.json"
    mkdir -p "$config"
    rm -f "$config"/hooks.json.bak "$config/config.toml"
}

run_installer() {
    if [ -n "$helper" ]; then
        env HOME="$home" CODEX_HOME="$config" DSHBAR_SUPPORT_DIR="$support" \
            PATH="$bin:/usr/bin:/bin:/usr/sbin:/sbin" \
            FAKE_CODEX_VERSION="${fake_version:-0.177.4}" \
            FAKE_CODEX_OUTPUT="${fake_output:-}" FAKE_CODEX_FAIL="${fake_fail:-0}" \
            /bin/sh "$installer" --helper "$helper" --codex "$codex" "$@"
    else
        env HOME="$home" CODEX_HOME="$config" DSHBAR_SUPPORT_DIR="$support" \
            PATH="$bin:/usr/bin:/bin:/usr/sbin:/sbin" \
            FAKE_CODEX_VERSION="${fake_version:-0.177.4}" \
            FAKE_CODEX_OUTPUT="${fake_output:-}" FAKE_CODEX_FAIL="${fake_fail:-0}" \
            /bin/sh "$installer" --codex "$codex" "$@"
    fi
}

note() {
    printf 'test-codex-installer: %s\n' "$*" >&2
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

assert_output_contains() {
    haystack=$1
    needle=$2
    label=$3
    if ! printf '%s\n' "$haystack" | grep -Fq -- "$needle"; then
        note "FAIL: $label (missing '$needle' in output)"
        failures=$((failures + 1))
    fi
}

assert_output_not_contains() {
    haystack=$1
    needle=$2
    label=$3
    if printf '%s\n' "$haystack" | grep -Fq -- "$needle"; then
        note "FAIL: $label (unexpected '$needle' in output)"
        failures=$((failures + 1))
    fi
}

validate_hooks() {
    file=$1
    "$support/CodexHooks/dshbar-status-writer" codex-settings validate --settings "$file"
}

# 1. Install with >= 0.177.4: all 12 events, user hooks/description preserved,
#    backup and mode preserved, helper copied to a private stable path, config.toml
#    never written, and the mandatory trust step printed.
new_env "config-modern"
printf 'model = "gpt-5"\n\n[hooks]\n' > "$config/config.toml"
cp "$config/config.toml" "$scratch/config-toml-original"
cat > "$hooks" <<'JSON'
{
  "description": "user hooks",
  "theme": "dark",
  "hooks": {
    "PreToolUse": [
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "/usr/local/bin/user-hook"}]}
    ]
  }
}
JSON
chmod 640 "$hooks"
cp "$hooks" "$scratch/modern-original.json"
if ! run_installer > "$scratch/install.out" 2> "$scratch/install.err"; then
    note "FAIL: 0.177.4 install failed: $(cat "$scratch/install.err")"
    failures=$((failures + 1))
fi
assert_file_contains "$scratch/install.out" "Installed" "install summary"
assert_file_contains "$scratch/install.out" "Events: 12" "12 events summary"
assert_file_contains "$scratch/install.out" "Trust step (required): open codex, run /hooks, trust the DshBar entries." "mandatory trust step"
assert_file_contains "$scratch/install.out" "Restart Codex" "restart guidance"
assert_file_contains "$scratch/install.out" "config.toml [hooks] is never written" "single declaration note"
assert_file_not_contains "$scratch/install.err" "warning" "modern install has no warning"
validate_hooks "$hooks"
for event in SessionStart UserPromptSubmit PreToolUse PostToolUse PermissionRequest \
    PreModelRequest PostModelRequest PreCompact PostCompact Stop Interrupt SessionEnd; do
    assert_file_contains "$hooks" "\"$event\"" "event $event registered"
done
assert_file_contains "$hooks" "CodexHooks/dshbar-status-writer codex-hook" "stable helper exec command"
assert_file_contains "$hooks" "\"Interrupt\"" "Interrupt registered"
assert_file_contains "$hooks" "/usr/local/bin/user-hook" "user hook preserved"
assert_file_contains "$hooks" '"description" : "user hooks"' "description preserved"
assert_file_contains "$hooks" '"timeout" : 1' "Interrupt timeout 1"
assert_file_contains "$hooks" '"timeout" : 2' "SessionEnd timeout 2"
if ! cmp -s "$config/config.toml" "$scratch/config-toml-original"; then
    note "FAIL: config.toml was modified"
    failures=$((failures + 1))
fi
if [ ! -f "$hooks.bak" ] || ! cmp -s "$hooks.bak" "$scratch/modern-original.json"; then
    note "FAIL: .bak is not the exact prior hooks bytes"
    failures=$((failures + 1))
fi
if [ "$(stat -f '%Lp' "$hooks")" != 640 ]; then
    note "FAIL: hooks mode was not preserved (got $(stat -f '%Lp' "$hooks"))"
    failures=$((failures + 1))
fi
if [ "$(stat -f '%Lp' "$support/CodexHooks")" != 700 ]; then
    note "FAIL: stable helper directory is not 0700"
    failures=$((failures + 1))
fi
if [ ! -x "$support/CodexHooks/dshbar-status-writer" ]; then
    note "FAIL: stable helper is not executable"
    failures=$((failures + 1))
fi

# 2. Reinstall is a byte-identical no-op and still prints the trust step.
cp "$hooks" "$scratch/modern-installed.json"
if ! run_installer > "$scratch/reinstall.out" 2> "$scratch/reinstall.err"; then
    note "FAIL: reinstall failed"
    failures=$((failures + 1))
fi
assert_file_contains "$scratch/reinstall.out" "already up to date" "reinstall no-op"
assert_file_contains "$scratch/reinstall.out" "open codex, run /hooks, trust the DshBar entries" "trust step on reinstall"
if ! cmp -s "$hooks" "$scratch/modern-installed.json"; then
    note "FAIL: reinstall changed hooks bytes"
    failures=$((failures + 1))
fi

# 3. Uninstall removes only our handlers and is idempotent.
if ! run_installer --uninstall > "$scratch/uninstall.out" 2> "$scratch/uninstall.err"; then
    note "FAIL: uninstall failed: $(cat "$scratch/uninstall.err")"
    failures=$((failures + 1))
fi
assert_file_contains "$scratch/uninstall.out" "Removed" "uninstall summary"
validate_hooks "$hooks"
assert_file_contains "$hooks" "/usr/local/bin/user-hook" "user hook survives uninstall"
assert_file_contains "$hooks" '"description" : "user hooks"' "description survives uninstall"
assert_file_not_contains "$hooks" "codex-hook" "our handler removed"
assert_file_not_contains "$hooks" "CodexHooks" "stable helper path removed"
cp "$hooks" "$scratch/modern-uninstalled.json"
if ! run_installer --uninstall > "$scratch/uninstall2.out" 2> "$scratch/uninstall2.err"; then
    note "FAIL: second uninstall failed"
    failures=$((failures + 1))
fi
assert_file_contains "$scratch/uninstall2.out" "nothing changed" "idempotent uninstall"
if ! cmp -s "$hooks" "$scratch/modern-uninstalled.json"; then
    note "FAIL: second uninstall rewrote hooks"
    failures=$((failures + 1))
fi

# 4. Older versions degrade: 10 basic events, no model-request hooks, warning + upgrade note.
new_env "config-old"
printf '{}\n' > "$hooks"
fake_version=0.146.0
if ! run_installer > "$scratch/old.out" 2> "$scratch/old.err"; then
    note "FAIL: 0.146.0 degraded install failed: $(cat "$scratch/old.err")"
    failures=$((failures + 1))
fi
assert_file_contains "$scratch/old.out" "Events: 10" "degraded event count"
assert_file_contains "$scratch/old.out" "degraded mode" "degraded note"
assert_file_contains "$scratch/old.out" "Trust step (required): open codex, run /hooks, trust the DshBar entries." "trust step on degraded install"
assert_file_contains "$scratch/old.err" "0.164.0-alpha.4" "degraded warning mentions model-hooks floor"
assert_file_contains "$scratch/old.err" "0.177.4" "degraded warning mentions upgrade target"
assert_file_contains "$scratch/old.err" "waiting status and output token metrics are omitted" "degraded warning mentions omissions"
validate_hooks "$hooks"
assert_file_not_contains "$hooks" '"PreModelRequest"' "PreModelRequest omitted for old Codex"
assert_file_not_contains "$hooks" '"PostModelRequest"' "PostModelRequest omitted for old Codex"
assert_file_contains "$hooks" '"SessionStart"' "SessionStart still registered"
assert_file_contains "$hooks" '"Interrupt"' "Interrupt still registered"
assert_file_not_contains "$hooks" "config.toml" "hooks file never references config.toml"
# 0.164.0-alpha.4 has model-request hooks but lacks kind/request_id; still degraded.
new_env "config-mid"
printf '{}\n' > "$hooks"
fake_version=0.164.0-alpha.4
if ! run_installer > "$scratch/mid.out" 2> "$scratch/mid.err"; then
    note "FAIL: 0.164.0-alpha.4 degraded install failed: $(cat "$scratch/mid.err")"
    failures=$((failures + 1))
fi
assert_file_contains "$scratch/mid.out" "Events: 10" "mid degraded event count"
assert_file_contains "$scratch/mid.err" "0.177.4" "mid degraded warning"
assert_file_not_contains "$scratch/mid.err" "predates model-request hooks" "mid version has model hooks"
fake_version=

# 5. Parse failures abort untouched (no backup, no helper copy, no temp files).
new_env "config-invalid"
printf 'not json{' > "$hooks"
chmod 640 "$hooks"
if run_installer > "$scratch/invalid.out" 2> "$scratch/invalid.err"; then
    note "FAIL: invalid JSON install unexpectedly succeeded"
    failures=$((failures + 1))
fi
if [ "$(cat "$hooks")" != "not json{" ] || [ ! -f "$hooks" ]; then
    note "FAIL: invalid hooks file was modified"
    failures=$((failures + 1))
fi
if [ -e "$hooks.bak" ]; then
    note "FAIL: .bak created on parse failure"
    failures=$((failures + 1))
fi
if [ "$(stat -f '%Lp' "$hooks")" != 640 ]; then
    note "FAIL: mode changed on parse failure"
    failures=$((failures + 1))
fi

# 6. Missing hooks: create private dir/file; uninstall deletes the now-empty file;
#    uninstall on missing hooks is a no-op that creates nothing.
new_env "config-new"
rm -rf "$config"
if ! run_installer > "$scratch/new.out" 2> "$scratch/new.err"; then
    note "FAIL: install into missing hooks failed: $(cat "$scratch/new.err")"
    failures=$((failures + 1))
fi
if [ ! -f "$hooks" ]; then
    note "FAIL: missing hooks were not created"
    failures=$((failures + 1))
elif [ "$(stat -f '%Lp' "$hooks")" != 600 ]; then
    note "FAIL: new hooks mode is not 0600"
    failures=$((failures + 1))
fi
if [ "$(stat -f '%Lp' "$config")" != 700 ]; then
    note "FAIL: new hooks directory mode is not 0700"
    failures=$((failures + 1))
fi
if [ -e "$config/config.toml" ]; then
    note "FAIL: installer created config.toml"
    failures=$((failures + 1))
fi
if ! run_installer --uninstall > "$scratch/new-uninstall.out" 2> "$scratch/new-uninstall.err"; then
    note "FAIL: uninstall of fresh install failed"
    failures=$((failures + 1))
fi
assert_file_contains "$scratch/new-uninstall.out" "deleted the now-empty hooks file" "empty hooks file deleted"
if [ -e "$hooks" ]; then
    note "FAIL: empty hooks file was not deleted after uninstall"
    failures=$((failures + 1))
fi
new_env "config-none"
rm -rf "$config"
if ! run_installer --uninstall > "$scratch/none.out" 2> "$scratch/none.err"; then
    note "FAIL: uninstall with missing hooks failed"
    failures=$((failures + 1))
fi
assert_file_contains "$scratch/none.out" "nothing changed" "uninstall missing hooks"
if [ -e "$config" ]; then
    note "FAIL: uninstall with missing hooks created config directory"
    failures=$((failures + 1))
fi

# 7. Version refusal leaves files and helper untouched.
new_env "config-badversion"
printf '{"theme":"dark"}\n' > "$hooks"
cp "$hooks" "$scratch/badversion-original.json"
fake_output="not a version"
if run_installer > "$scratch/badversion.out" 2> "$scratch/badversion.err"; then
    note "FAIL: unparsable codex version unexpectedly succeeded"
    failures=$((failures + 1))
fi
fake_output=
if ! cmp -s "$hooks" "$scratch/badversion-original.json"; then
    note "FAIL: hooks changed on version failure"
    failures=$((failures + 1))
fi
if [ -e "$hooks.bak" ]; then
    note "FAIL: .bak created on version failure"
    failures=$((failures + 1))
fi

# Downloads: the copied helper must not stay quarantined, and a helper that macOS kills is explained.
approved="$scratch/approved-helper"
cp "${helper:-$support/CodexHooks/dshbar-status-writer}" "$approved"
xattr -w com.apple.quarantine "00c1;676960f0;Safari;" "$approved"
new_env "config-quarantine"
saved_helper=$helper
helper=$approved
if ! run_installer > "$scratch/quarantine.out" 2>&1; then
    note "FAIL: install from an approved download: $(cat "$scratch/quarantine.out")"
    failures=$((failures + 1))
elif xattr -p com.apple.quarantine "$support/CodexHooks/dshbar-status-writer" >/dev/null 2>&1; then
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
printf 'test-codex-installer: smoke checks passed\n'
