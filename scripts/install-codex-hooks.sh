#!/bin/sh
# Explicit installer for the DshBar Codex hook producer.
#
#   ./scripts/install-codex-hooks.sh [--app PATH] [--helper PATH]
#                                    [--codex PATH] [--hooks PATH | --settings PATH]
#                                    [--support-dir PATH] [--uninstall]
#
# Copies the bundled dshbar-status-writer helper to a stable user-private path
# under ~/Library/Application Support/DshBar/CodexHooks/ and merges exec-form
# command hooks for the canonical events into Codex's $CODEX_HOME/hooks.json
# (default ~/.codex/hooks.json). JSON parsing, backups and atomic replacement
# happen in the compiled helper's codex-settings mode. This installer never
# reads or writes config.toml: Codex loads both hooks.json and config.toml
# [hooks], so declaring hooks in both would run every matching handler twice.
# Nothing is installed automatically; this script only edits hooks.json when
# run explicitly.

set -eu

usage() {
    cat <<'USAGE'
Usage: scripts/install-codex-hooks.sh [options]

Install (or remove) DshBar's Codex hook producer in $CODEX_HOME/hooks.json.

Options:
  --app PATH          DshBar.app to use (default: the enclosing app when this
                      script is under Contents/Resources, then /Applications/
                      DshBar.app, then ./.build/DshBar.app)
  --helper PATH       dshbar-status-writer helper to use instead of locating
                      DshBar.app
  --codex PATH        Codex CLI to query for its version (default: the
                      `codex` found on PATH)
  --hooks PATH        hooks.json to edit (default
                      ${CODEX_HOME:-~/.codex}/hooks.json)
  --settings PATH     alias for --hooks PATH
  --support-dir PATH  DshBar support root (default: $DSHBAR_SUPPORT_DIR or
                      ~/Library/Application Support/DshBar)
  --uninstall         remove only DshBar's Codex hook handlers
  -h, --help          show this help
USAGE
}

die() {
    printf 'install-codex-hooks: %s\n' "$*" >&2
    exit 1
}

# A downloaded app that macOS has not approved yet gets its helpers killed with SIGKILL.
require_runnable() {
    run_status=$( { "$1" --help >/dev/null 2>&1 </dev/null && echo 0 || echo "$?"; } 2>/dev/null )
    [ "$run_status" != 137 ] ||
        die "macOS blocked DshBar because it is not notarized. Allow it with: xattr -dr com.apple.quarantine \"${app:-/Applications/DshBar.app}\" and run this again"
}

app_opt=
helper_opt=
codex_opt=
hooks_opt=
support_opt=
uninstall=0

while [ $# -gt 0 ]; do
    case "$1" in
        --app) [ $# -ge 2 ] || die "--app needs a value"; app_opt=$2; shift 2 ;;
        --helper) [ $# -ge 2 ] || die "--helper needs a value"; helper_opt=$2; shift 2 ;;
        --codex) [ $# -ge 2 ] || die "--codex needs a value"; codex_opt=$2; shift 2 ;;
        --hooks) [ $# -ge 2 ] || die "--hooks needs a value"; hooks_opt=$2; shift 2 ;;
        --settings) [ $# -ge 2 ] || die "--settings needs a value"; hooks_opt=$2; shift 2 ;;
        --support-dir) [ $# -ge 2 ] || die "--support-dir needs a value"; support_opt=$2; shift 2 ;;
        --uninstall) uninstall=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown argument: $1" ;;
    esac
done

[ -n "${HOME:-}" ] || die "HOME is not set"
support_root=${support_opt:-${DSHBAR_SUPPORT_DIR:-"$HOME/Library/Application Support/DshBar"}}
[ -n "$support_root" ] || die "--support-dir needs a non-empty value"
config_dir=${CODEX_HOME:-"$HOME/.codex"}
[ -n "$config_dir" ] || die "cannot determine the Codex configuration directory"
if [ -n "$hooks_opt" ]; then
    hooks=$hooks_opt
else
    hooks="$config_dir/hooks.json"
fi
[ -n "$hooks" ] || die "--hooks needs a non-empty value"

# Resolve an absolute path even when its tail does not exist yet, using the
# physical path of the deepest existing ancestor (matches post-install `pwd -P`).
canonical_path() {
    cp_path=$1
    case "$cp_path" in
        /*) ;;
        *) cp_path="$(pwd -P)/$cp_path" ;;
    esac
    while [ "$cp_path" != "/" ] && [ "${cp_path%/}" != "$cp_path" ]; do
        cp_path=${cp_path%/}
    done
    cp_rest=
    while [ ! -e "$cp_path" ] && [ ! -L "$cp_path" ] && [ "$cp_path" != "/" ]; do
        cp_base=$(basename -- "$cp_path")
        cp_rest="/$cp_base$cp_rest"
        cp_path=$(dirname -- "$cp_path")
    done
    if [ -d "$cp_path" ]; then
        cp_path=$(CDPATH= cd -- "$cp_path" && pwd -P)
    fi
    printf '%s\n' "$cp_path$cp_rest"
}

canonical_file() {
    cf_dir=$(dirname -- "$1")
    cf_base=$(basename -- "$1")
    if [ -d "$cf_dir" ]; then
        printf '%s/%s\n' "$(CDPATH= cd -- "$cf_dir" && pwd -P)" "$cf_base"
    else
        canonical_path "$1"
    fi
}

support_root=$(canonical_path "$support_root")
stable_dir="$support_root/CodexHooks"
stable_helper="$stable_dir/dshbar-status-writer"

resolve_app() {
    if [ -n "$app_opt" ]; then
        [ -d "$app_opt" ] || die "not a DshBar.app: $app_opt"
        app=$(CDPATH= cd -- "$app_opt" && pwd -P) || die "cannot resolve app path: $app_opt"
        [ -x "$app/Contents/Helpers/dshbar-status-writer" ] || die "the app has no executable status helper: $app/Contents/Helpers/dshbar-status-writer"
        app_source=explicit
        return 0
    fi
    script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
    bundled_app="$script_dir/../.."
    if [ -x "$bundled_app/Contents/MacOS/DshBar" ] && [ -f "$bundled_app/Contents/Info.plist" ] \
        && [ -x "$bundled_app/Contents/Helpers/dshbar-status-writer" ]; then
        app=$(CDPATH= cd -- "$bundled_app" && pwd -P)
        app_source=bundled
        return 0
    fi
    if [ -x /Applications/DshBar.app/Contents/Helpers/dshbar-status-writer ]; then
        app=/Applications/DshBar.app
        app_source=applications
        return 0
    fi
    if [ -x ./.build/DshBar.app/Contents/Helpers/dshbar-status-writer ]; then
        app=$(CDPATH= cd -- ./.build/DshBar.app && pwd -P)
        app_source=build
        return 0
    fi
    return 1
}

app=
app_source=
if [ -n "$app_opt" ] || [ -z "$helper_opt" ]; then
    if resolve_app; then
        :
    fi
fi

helper_src=
if [ -n "$helper_opt" ]; then
    [ -x "$helper_opt" ] || die "status writer helper not found or not executable: $helper_opt"
    helper_src=$(canonical_file "$helper_opt")
fi
known_app=
if [ -n "$app" ]; then
    known_app=$(canonical_file "$app/Contents/Helpers/dshbar-status-writer")
fi
known_src=$helper_src

verify_private_dir() {
    vp_dir=$1
    [ -d "$vp_dir" ] && [ ! -L "$vp_dir" ] || die "not a real directory: $vp_dir"
    [ "$(stat -f '%u' "$vp_dir" 2>/dev/null || true)" = "$(id -u)" ] \
        || die "directory is not owned by the current user: $vp_dir"
    [ "$(stat -f '%Lp' "$vp_dir" 2>/dev/null || true)" = "700" ] \
        || die "directory must be mode 0700: $vp_dir"
}

# Build the helper invocation without losing paths that contain spaces.
run_codex_settings_helper() {
    cs_verb=$1
    cs_tool=$2
    cs_degraded=${3:-no}
    set -- codex-settings "$cs_verb" --settings "$hooks" --helper "$stable_helper"
    if [ "$cs_verb" = install ]; then
        set -- "$@" --degraded "$cs_degraded"
    fi
    if [ -n "$known_src" ]; then
        set -- "$@" --known-helper "$known_src"
    fi
    if [ -n "$known_app" ]; then
        set -- "$@" --known-helper "$known_app"
    fi
    set -- "$@" --known-helper "/Applications/DshBar.app/Contents/Helpers/dshbar-status-writer"
    set -- "$@" --known-helper "$(pwd -P)/.build/DshBar.app/Contents/Helpers/dshbar-status-writer"
    "$cs_tool" "$@"
}

if [ "$uninstall" = 1 ]; then
    tool_helper=
    if [ -n "$helper_src" ]; then
        tool_helper=$helper_src
    elif [ "$app_source" = explicit ] || [ "$app_source" = bundled ]; then
        tool_helper="$app/Contents/Helpers/dshbar-status-writer"
    elif [ -x "$stable_helper" ]; then
        # Prefer the exact installed helper copy for uninstall; an unrelated
        # older DshBar.app in /Applications may predate this helper mode.
        tool_helper=$stable_helper
    elif [ -n "$app" ]; then
        tool_helper="$app/Contents/Helpers/dshbar-status-writer"
    else
        die "cannot find the dshbar-status-writer helper; pass --helper PATH or --app PATH"
    fi
    if ! result=$(run_codex_settings_helper uninstall "$tool_helper"); then
        exit 1
    fi
    if [ "$result" = updated ]; then
        if [ -e "$hooks" ]; then
            if [ -f "$hooks.bak" ]; then
                printf 'Removed DshBar Codex hooks from %s (user hooks preserved; previous hooks saved at %s).\n' "$hooks" "$hooks.bak"
            else
                printf 'Removed DshBar Codex hooks from %s (user hooks preserved).\n' "$hooks"
            fi
        else
            printf 'Removed DshBar Codex hooks from %s and deleted the now-empty hooks file.\n' "$hooks"
        fi
    else
        printf 'No DshBar Codex hooks found in %s; nothing changed.\n' "$hooks"
    fi
    if [ -e "$stable_helper" ]; then
        printf 'The helper copy was left at %s because other Codex hook files may use it; delete it if none do.\n' "$stable_helper"
    fi
    printf 'Restart Codex sessions to unload the hook handlers.\n'
    exit 0
fi

# Install requires a source helper, either explicit or from DshBar.app.
if [ -z "$helper_src" ]; then
    [ -n "$app" ] || die "DshBar.app not found; pass --app PATH or --helper PATH"
    helper_src="$app/Contents/Helpers/dshbar-status-writer"
    [ -x "$helper_src" ] || die "the app has no executable status helper: $helper_src"
    helper_src=$(canonical_file "$helper_src")
    known_src=$helper_src
fi

require_runnable "$helper_src"

# Validate hooks.json before copying anything. Invalid JSON, a non-object root
# or a non-object hooks value aborts without touching any file.
if ! "$helper_src" codex-settings validate --settings "$hooks"; then
    exit 1
fi

codex_bin=$codex_opt
if [ -z "$codex_bin" ]; then
    codex_bin=$(command -v codex 2>/dev/null || true)
fi
[ -n "$codex_bin" ] || die "Codex CLI not found on PATH; pass --codex PATH"
[ -x "$codex_bin" ] || die "Codex CLI is not executable: $codex_bin"
version_output=$("$codex_bin" --version 2>/dev/null) || die "could not run $codex_bin --version"
version=$(printf '%s\n' "$version_output" | awk 'match($0, /[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z][0-9A-Za-z.-]*)?/) { print substr($0, RSTART, RLENGTH); exit }')
[ -n "$version" ] || die "could not parse a Codex version from: $version_output"
if ! printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+-[0-9A-Za-z][0-9A-Za-z.-]*$' \
        || die "could not parse a Codex version from: $version_output"
fi
version_gate=$(awk -v v="$version" '
function isnum(s) { return s ~ /^[0-9]+$/ }
function precmp(a, b,   na, nb, pa, pb, i, n, xa, xb) {
    if (a == b) return 0
    if (a == "") return 1
    if (b == "") return -1
    na = split(a, pa, ".")
    nb = split(b, pb, ".")
    n = na > nb ? na : nb
    for (i = 1; i <= n; i++) {
        if (i > na) return -1
        if (i > nb) return 1
        xa = pa[i]; xb = pb[i]
        if (isnum(xa) && isnum(xb)) {
            if ((xa + 0) < (xb + 0)) return -1
            if ((xa + 0) > (xb + 0)) return 1
        } else if (isnum(xa)) {
            return -1
        } else if (isnum(xb)) {
            return 1
        } else if (xa < xb) {
            return -1
        } else if (xa > xb) {
            return 1
        }
    }
    return 0
}
function vercmp(a, b,   ai, bi, ac, bc, ap, bp, ca, cb, i, r) {
    ai = index(a, "-")
    if (ai > 0) { ac = substr(a, 1, ai - 1); ap = substr(a, ai + 1) } else { ac = a; ap = "" }
    bi = index(b, "-")
    if (bi > 0) { bc = substr(b, 1, bi - 1); bp = substr(b, bi + 1) } else { bc = b; bp = "" }
    split(ac, ca, ".")
    split(bc, cb, ".")
    for (i = 1; i <= 3; i++) {
        if ((ca[i] + 0) < (cb[i] + 0)) return -1
        if ((ca[i] + 0) > (cb[i] + 0)) return 1
    }
    r = precmp(ap, bp)
    return r
}
BEGIN {
    if (vercmp(v, "0.177.4") >= 0) print "full"
    else if (vercmp(v, "0.164.0-alpha.4") >= 0) print "degraded"
    else print "degraded-old"
}')
degraded=0
degraded_flag=no
case "$version_gate" in
    full)
        degraded=0
        degraded_flag=no
        ;;
    degraded)
        degraded=1
        degraded_flag=yes
        printf 'warning: Codex %s is older than 0.177.4; installing basic hooks only. waiting status and output token metrics are omitted in degraded mode. Upgrade Codex to >= 0.177.4 for full support.\n' "$version" >&2
        ;;
    degraded-old)
        degraded=1
        degraded_flag=yes
        printf 'warning: Codex %s predates model-request hooks (first available in 0.164.0-alpha.4 / 0.164.0) and is older than 0.177.4; installing basic hooks only. waiting status and output token metrics are omitted. Upgrade Codex to >= 0.177.4 for full support.\n' "$version" >&2
        ;;
    *) die "could not classify Codex version: $version" ;;
esac

mkdir -p "$support_root" "$stable_dir" || die "cannot create the DshBar support directory: $stable_dir"
chmod 700 "$support_root" "$stable_dir" || die "cannot set private permissions on $stable_dir"
verify_private_dir "$support_root"
verify_private_dir "$stable_dir"
support_root=$(CDPATH= cd -- "$support_root" && pwd -P)
stable_dir=$(CDPATH= cd -- "$stable_dir" && pwd -P)
stable_helper="$stable_dir/dshbar-status-writer"

helper_tmp=
cleanup() {
    if [ -n "$helper_tmp" ]; then
        rm -f "$helper_tmp"
    fi
}
trap cleanup 0
helper_tmp=$(mktemp "$stable_dir/.dshbar-status-writer.XXXXXX") || die "cannot stage the status helper in $stable_dir"
install -m 755 "$helper_src" "$helper_tmp" || die "cannot copy the status helper"
# macOS has just allowed this helper inside the app, but judges a copy outside it separately.
xattr -d com.apple.quarantine "$helper_tmp" 2>/dev/null || true
mv -f "$helper_tmp" "$stable_helper" || die "cannot install the status helper"
helper_tmp=
[ -x "$stable_helper" ] || die "installed status helper is not executable: $stable_helper"

if ! result=$(run_codex_settings_helper install "$helper_src" "$degraded_flag"); then
    exit 1
fi

events_count=12
events_note="all 12 canonical events, including PreModelRequest/PostModelRequest"
if [ "$degraded" = 1 ]; then
    events_count=10
    events_note="10 basic events, PreModelRequest/PostModelRequest omitted for Codex < 0.177.4"
fi
if [ "$result" = updated ]; then
    if [ -f "$hooks.bak" ]; then
        printf 'Installed DshBar Codex hooks (%s) in %s; previous hooks saved at %s.\n' "$events_note" "$hooks" "$hooks.bak"
    else
        printf 'Installed DshBar Codex hooks (%s) in %s.\n' "$events_note" "$hooks"
    fi
else
    printf 'DshBar Codex hooks are already up to date in %s (%s; no changes written).\n' "$hooks" "$events_note"
fi
printf 'Helper: %s\n' "$stable_helper"
printf 'Events: %s\n' "$events_count"
if [ "$degraded" = 1 ]; then
    printf 'Note: degraded mode for Codex %s; waiting status and output token metrics are omitted. Upgrade Codex to >= 0.177.4 for full support.\n' "$version"
fi
printf 'Hooks file: %s (config.toml [hooks] is never written)\n' "$hooks"
printf 'Trust step (required): open codex, run /hooks, trust the DshBar entries.\n'
printf 'Codex skips untrusted hooks silently, so DshBar shows no Codex records until you trust them. Trust persists in Codex config; an identical declaration and helper path keeps trust, while a changed path or timeout shows as modified until you trust it again in /hooks.\n'
printf 'Restart Codex or start a new Codex session after trusting.\n'
