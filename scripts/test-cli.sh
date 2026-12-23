#!/bin/sh
# CI-friendly smoke test for the bundled read-only CLI and symlink installer.
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
repo_dir=$(dirname -- "$script_dir")
app=${DSHBAR_APP:-$repo_dir/.build/DshBar.app}
cli=${DSHBAR_CLI:-$app/Contents/Helpers/dshbar}
writer=${DSHBAR_WRITER:-$app/Contents/Helpers/dshbar-status-writer}
installer=${DSHBAR_INSTALL_CLI:-$app/Contents/Resources/install-cli.sh}
[ -x "$cli" ] || { printf 'missing CLI: %s\n' "$cli" >&2; exit 1; }
[ -x "$writer" ] || { printf 'missing status writer: %s\n' "$writer" >&2; exit 1; }
[ -x "$installer" ] || { printf 'missing install-cli.sh: %s\n' "$installer" >&2; exit 1; }

scratch=$(mktemp -d)
prefs_suite="dshbar-cli-smoke-$$"
trap 'rm -rf "$scratch"; defaults delete "$prefs_suite" >/dev/null 2>&1 || true' EXIT
status="$scratch/status"
mkdir -m 700 "$status"

# The writer requires <pid> to be its direct parent, so invoke it directly with
# redirection (not inside a command substitution) using this shell's pid.
DSHBAR_STATUS_DIR="$status" "$writer" identity $$ > "$scratch/identity"
read -r sec usec _ < "$scratch/identity"
key=0123456789abcdef
instance="$$-$sec-$usec-$key"

publish() {
    state=$1 outcome=$2
    if [ -n "$outcome" ]; then
        extra=",\"turn\":1,\"turn_outcome\":\"$outcome\",\"turn_ended_uptime_ms\":0"
    else
        extra=
    fi
    cat > "$scratch/body.json" <<JSON
{"version":2,"instance_id":"$instance","pid":$$,"process_start_sec":$sec,"process_start_usec":$usec,"revision":1,"observed_uptime_ms":0,"state":"$state","project":"CLI Test","model":"Test Model"$extra}
JSON
    DSHBAR_STATUS_DIR="$status" "$writer" write $$ "$key" < "$scratch/body.json"
}

expect_code() {
    expected=$1
    shift
    set +e
    "$@" > "$scratch/out.txt" 2> "$scratch/err.txt"
    code=$?
    set -e
    if [ "$code" != "$expected" ]; then
        printf 'expected exit %s, got %s for: %s\n' "$expected" "$code" "$*" >&2
        cat "$scratch/out.txt" "$scratch/err.txt" >&2
        exit 1
    fi
}

# No sessions -> status exit 2, sessions exit 0.
export DSHBAR_STATUS_DIR="$status"
expect_code 2 "$cli" status
expect_code 2 "$cli" status --json
grep -q '"session" *: *null' "$scratch/out.txt"
expect_code 0 "$cli" sessions

# Ready session.
publish ready ""
expect_code 0 "$cli" status --json
grep -Eq '"state" *: *"ready"' "$scratch/out.txt"
grep -q '"schema_version" *: *1' "$scratch/out.txt"
expect_code 0 "$cli" sessions --json

# Approval trips guard with exit 3; clean guard exits 0.
publish approval ""
expect_code 3 "$cli" guard --fail-if approval --json
grep -q '"tripped" *: *true' "$scratch/out.txt"
grep -Eq '"state" *: *"approval"' "$scratch/out.txt"
expect_code 0 "$cli" guard --fail-if error

# Error completion trips --fail-if error.
publish ready error
expect_code 3 "$cli" guard --fail-if error
expect_code 0 "$cli" guard --fail-if approval

# Usage error exits 1 before reading.
expect_code 1 "$cli" status --not-a-flag
expect_code 1 "$cli" guard
expect_code 1 "$cli" status --remote "-oProxyCommand=evil"
expect_code 1 "$cli" sessions --remote host

# Diagnostics text and JSON.
expect_code 0 "$cli" diagnostics
grep -q 'Version:' "$scratch/out.txt"
expect_code 0 "$cli" diagnostics --json
grep -q '"sources"' "$scratch/out.txt"

# Portable preferences omit machine-local update-check state, and importing a
# payload that tries to set it is rejected whole.
export DSHBAR_PREFERENCES_SUITE="$prefs_suite"
expect_code 0 "$cli" preferences export
grep -q '"version" *: *1' "$scratch/out.txt"
if grep -Eq '"(checkForUpdates|dismissedUpdateVersion)"' "$scratch/out.txt"; then
    printf 'portable preferences leaked update-check state\n' >&2
    exit 1
fi
cat > "$scratch/forbidden-prefs.json" <<'JSON'
{"version":1,"preferences":{"version":1,"checkForUpdates":true}}
JSON
expect_code 1 "$cli" preferences import --file "$scratch/forbidden-prefs.json"
[ -s "$scratch/err.txt" ]

# Aggregate turn-history export is read-only and range-filtered.
history="$scratch/history"
mkdir -m 700 "$history"
now_ms=$(( $(date +%s) * 1000 ))
today_ms=$(( now_ms - 1000 ))
old_ms=$(( now_ms - 40 * 86400 * 1000 ))
key_a=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
key_b=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
key_c=cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc
cat > "$history/history.jsonl" <<JSON
{"v":1,"ended_at_ms":$now_ms,"outcome":"completed","duration_ms":4000,"output_tokens":120,"speed":42.5,"model":"Test Model","project":"CLI Test","key_hash":"$key_a"}
{"v":1,"ended_at_ms":$today_ms,"outcome":"error","duration_ms":2000,"key_hash":"$key_b"}
{"v":1,"ended_at_ms":$old_ms,"outcome":"completed","duration_ms":3000,"output_tokens":80,"key_hash":"$key_c"}
JSON
chmod 600 "$history/history.jsonl"
export DSHBAR_HISTORY_DIR="$history"
expect_code 0 "$cli" history --json
grep -q '"schema_version" *: *1' "$scratch/out.txt"
grep -q '"count" *: *3' "$scratch/out.txt"
grep -q '"range" *: *"all"' "$scratch/out.txt"
grep -q '"output_tokens" *: *200' "$scratch/out.txt"
if grep -Eq "key_hash|$key_a|$key_b|$key_c" "$scratch/out.txt"; then
    printf 'history export leaked an internal key hash\n' >&2
    exit 1
fi
expect_code 0 "$cli" history --json --range today
grep -q '"count" *: *2' "$scratch/out.txt"
grep -q '"median_duration_ms" *: *3000' "$scratch/out.txt"
expect_code 0 "$cli" history --json --range=7d
grep -q '"count" *: *2' "$scratch/out.txt"
expect_code 0 "$cli" history --json --range 30d
grep -q '"count" *: *2' "$scratch/out.txt"
expect_code 0 "$cli" history --json --range 90d
grep -q '"count" *: *3' "$scratch/out.txt"
expect_code 0 "$cli" history --range today
grep -q 'History (today): 2 turns · 1 error · median 3s · 120 tokens' "$scratch/out.txt"
expect_code 0 env DSHBAR_HISTORY_DIR="$scratch/no-history" "$cli" history --json
grep -q '"count" *: *0' "$scratch/out.txt"
if [ -e "$scratch/no-history" ]; then
    printf 'history command created the store directory\n' >&2
    exit 1
fi
expect_code 1 "$cli" history --range bogus
expect_code 1 "$cli" history --bogus
expect_code 1 "$cli" history --json --json
# Diagnostics reports the history rows/bytes without exposing rows.
expect_code 0 "$cli" diagnostics --json
grep -q '"history"' "$scratch/out.txt"
expect_code 0 "$cli" diagnostics
grep -q 'History: 3 turns' "$scratch/out.txt"

# CLI symlink installer: install, replace our own link, preserve foreign entries,
# and uninstall only our link.
bin="$scratch/bin"
mkdir -p "$bin"

# A relative --app resolves to an absolute canonical symlink target even when
# the installer runs from a different working directory.
mkdir -p "$scratch/relative" "$scratch/elsewhere"
ln -s "$(dirname -- "$app")" "$scratch/relative/build"
canon_app=$(CDPATH= cd -- "$app" && pwd -P)
rel_app="../relative/build/$(basename -- "$app")"
(
    cd "$scratch/elsewhere"
    expect_code 0 "$installer" --app "$rel_app" --bin "$bin"
)
target=$(readlink "$bin/dshbar")
case "$target" in
    /*) ;;
    *) printf 'expected absolute symlink target, got: %s\n' "$target" >&2; exit 1 ;;
esac
[ "$target" = "$canon_app/Contents/Helpers/dshbar" ] || {
    printf 'expected canonical target %s, got: %s\n' "$canon_app/Contents/Helpers/dshbar" "$target" >&2
    exit 1
}
expect_code 0 "$bin/dshbar" diagnostics
expect_code 0 "$installer" --app "$app" --bin "$bin" --uninstall
[ ! -e "$bin/dshbar" ] && [ ! -L "$bin/dshbar" ]

expect_code 0 "$installer" --app "$app" --bin "$bin"
[ -L "$bin/dshbar" ]
expect_code 0 "$installer" --app "$app" --bin "$bin"
expect_code 0 "$installer" --app "$app" --bin "$bin" --uninstall
[ ! -e "$bin/dshbar" ] && [ ! -L "$bin/dshbar" ]
printf 'foreign\n' > "$bin/dshbar"
expect_code 1 "$installer" --app "$app" --bin "$bin"
[ "$(cat "$bin/dshbar")" = foreign ]
expect_code 1 "$installer" --app "$app" --bin "$bin" --uninstall

# Without --bin, a Mac whose /usr/local/bin is not writable gets ~/.local/bin and a PATH hint.
if [ ! -w /usr/local/bin ] && [ ! -L /usr/local/bin/dshbar ]; then
    fallback_home="$scratch/fallback home"
    mkdir -p "$fallback_home"
    fallback_output=$(env -u DSHBAR_BIN_DIR HOME="$fallback_home" "$installer" --app "$app")
    [ -L "$fallback_home/.local/bin/dshbar" ] || { printf 'default install did not fall back to ~/.local/bin\n' >&2; exit 1; }
    case "$fallback_output" in
        *"is not on your PATH"*) ;;
        *) printf 'default install did not mention PATH\n' >&2; exit 1 ;;
    esac
    env -u DSHBAR_BIN_DIR HOME="$fallback_home" "$installer" --uninstall >/dev/null
    [ ! -L "$fallback_home/.local/bin/dshbar" ] || { printf 'default uninstall left the link\n' >&2; exit 1; }
fi
[ "$(cat "$bin/dshbar")" = foreign ]
rm -f "$bin/dshbar"
mkdir -p "$scratch/unwritable"
chmod 500 "$scratch/unwritable"
if [ "$(id -u)" != 0 ]; then
    expect_code 1 "$installer" --app "$app" --bin "$scratch/unwritable"
fi
chmod 700 "$scratch/unwritable"
printf 'CLI smoke test passed\n'
