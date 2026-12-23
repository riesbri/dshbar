#!/bin/sh
# Explicit installer for the DshBar Claude Code hook producer.
#
#   ./scripts/install-claude-code-hooks.sh [--app PATH] [--helper PATH]
#                                          [--claude PATH] [--settings PATH]
#                                          [--support-dir PATH]
#                                          [--statusline off|wrap|replace]
#                                          [--uninstall]
#
# Copies the bundled dshbar-status-writer helper to a stable user-private path
# under ~/Library/Application Support/DshBar/ClaudeHooks/ and merges exec-form
# command hooks for the canonical events into Claude Code's settings.json.
# JSON parsing, backups and atomic replacement happen in the compiled helper's
# claude-settings mode. Nothing is installed automatically; this script only
# edits settings.json when run explicitly. It never reads or writes any other
# Claude configuration file.
#
# Statusline context % is opt-in and off by default. `--statusline wrap` chains
# an existing statusLine.command through the helper (byte-identical stdout
# passthrough) and records the original value for exact --uninstall restoration;
# `--statusline replace` replaces it with a warning. `--uninstall` always
# restores any recorded prior statusLine value.

set -eu

usage() {
    cat <<'USAGE'
Usage: scripts/install-claude-code-hooks.sh [options]

Install (or remove) DshBar's Claude Code hook producer in settings.json.

Options:
  --app PATH          DshBar.app to use (default: the enclosing app when this
                      script is under Contents/Resources, then /Applications/
                      DshBar.app, then ./.build/DshBar.app)
  --helper PATH       dshbar-status-writer helper to use instead of locating
                      DshBar.app
  --claude PATH       Claude Code CLI to query for its version (default: the
                      `claude` found on PATH)
  --settings PATH     settings.json to edit (default:
                      ${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json)
  --support-dir PATH  DshBar support root (default: $DSHBAR_SUPPORT_DIR or
                      ~/Library/Application Support/DshBar)
  --statusline MODE   optional context % companion: off (default), wrap (chain
                      an existing statusLine.command with byte-identical stdout
                      passthrough), or replace (explicit, warns; original saved
                      for --uninstall restoration)
  --uninstall         remove only DshBar's Claude Code handlers and restore any
                      recorded prior statusLine value
  -h, --help          show this help
USAGE
}

die() {
    printf 'install-claude-code-hooks: %s\n' "$*" >&2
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
claude_opt=
settings_opt=
support_opt=
statusline=off
uninstall=0

while [ $# -gt 0 ]; do
    case "$1" in
        --app) [ $# -ge 2 ] || die "--app needs a value"; app_opt=$2; shift 2 ;;
        --helper) [ $# -ge 2 ] || die "--helper needs a value"; helper_opt=$2; shift 2 ;;
        --claude) [ $# -ge 2 ] || die "--claude needs a value"; claude_opt=$2; shift 2 ;;
        --settings) [ $# -ge 2 ] || die "--settings needs a value"; settings_opt=$2; shift 2 ;;
        --support-dir) [ $# -ge 2 ] || die "--support-dir needs a value"; support_opt=$2; shift 2 ;;
        --statusline)
            [ $# -ge 2 ] || die "--statusline needs a value"
            case "$2" in
                off|wrap|replace) statusline=$2 ;;
                *) die "--statusline must be off, wrap or replace" ;;
            esac
            shift 2
            ;;
        --uninstall) uninstall=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown argument: $1" ;;
    esac
done

[ -n "${HOME:-}" ] || die "HOME is not set"
support_root=${support_opt:-${DSHBAR_SUPPORT_DIR:-"$HOME/Library/Application Support/DshBar"}}
[ -n "$support_root" ] || die "--support-dir needs a non-empty value"
if [ -n "$settings_opt" ]; then
    settings=$settings_opt
else
    config_dir=${CLAUDE_CONFIG_DIR:-"$HOME/.claude"}
    [ -n "$config_dir" ] || die "cannot determine the Claude configuration directory"
    settings="$config_dir/settings.json"
fi
[ -n "$settings" ] || die "--settings needs a non-empty value"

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
stable_dir="$support_root/ClaudeHooks"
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
run_settings_helper() {
    sh_verb=$1
    sh_tool=$2
    sh_statusline=${3:-off}
    set -- claude-settings "$sh_verb" --settings "$settings" --helper "$stable_helper"
    if [ "$sh_verb" = install ] && [ "$sh_statusline" != off ]; then
        set -- "$@" --statusline "$sh_statusline"
    fi
    if [ -n "$known_src" ]; then
        set -- "$@" --known-helper "$known_src"
    fi
    if [ -n "$known_app" ]; then
        set -- "$@" --known-helper "$known_app"
    fi
    set -- "$@" --known-helper "/Applications/DshBar.app/Contents/Helpers/dshbar-status-writer"
    set -- "$@" --known-helper "$(pwd -P)/.build/DshBar.app/Contents/Helpers/dshbar-status-writer"
    set -- "$@" --managed-settings "/Library/Application Support/ClaudeCode/managed-settings.json"
    set -- "$@" --managed-settings "$HOME/Library/Application Support/ClaudeCode/managed-settings.json"
    set -- "$@" --managed-settings "$HOME/.claude/managed-settings.json"
    set -- "$@" --managed-settings "$(dirname -- "$settings")/managed-settings.json"
    "$sh_tool" "$@"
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
    if ! result=$(run_settings_helper uninstall "$tool_helper"); then
        exit 1
    fi
    if [ "$result" = updated ]; then
        if [ -f "$settings.bak" ]; then
            printf 'Removed DshBar Claude Code hooks from %s (user hooks preserved; previous settings saved at %s).\n' "$settings" "$settings.bak"
        else
            printf 'Removed DshBar Claude Code hooks from %s (user hooks preserved).\n' "$settings"
        fi
    else
        printf 'No DshBar Claude Code hooks found in %s; nothing changed.\n' "$settings"
    fi
    printf 'If a DshBar statusLine wrapper was still in place, the recorded prior statusLine value was restored.\n'
    if [ -e "$stable_helper" ]; then
        printf 'The helper copy was left at %s because other Claude settings may use it; delete it if none do.\n' "$stable_helper"
    fi
    printf 'Restart Claude Code to unload the hook handlers.\n'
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

# Validate settings.json before copying anything. Invalid JSON, a non-object
# root or a non-object hooks value aborts without touching any file.
if [ "$statusline" = off ]; then
    if ! "$helper_src" claude-settings validate --settings "$settings"; then
        exit 1
    fi
else
    if ! "$helper_src" claude-settings validate --settings "$settings" --statusline "$statusline"; then
        exit 1
    fi
fi

claude_bin=$claude_opt
if [ -z "$claude_bin" ]; then
    claude_bin=$(command -v claude 2>/dev/null || true)
fi
[ -n "$claude_bin" ] || die "Claude Code CLI not found on PATH; pass --claude PATH"
[ -x "$claude_bin" ] || die "Claude Code CLI is not executable: $claude_bin"
version_output=$("$claude_bin" --version 2>/dev/null) || die "could not run $claude_bin --version"
version=$(printf '%s\n' "$version_output" | awk 'match($0, /[0-9]+\.[0-9]+\.[0-9]+/) { print substr($0, RSTART, RLENGTH); exit }')
[ -n "$version" ] || die "could not parse a Claude Code version from: $version_output"
printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' \
    || die "could not parse a Claude Code version from: $version_output"
version_gate=$(awk -v v="$version" 'BEGIN {
    n = split(v, a, ".")
    maj = a[1] + 0; min = a[2] + 0; pat = a[3] + 0
    if (maj > 2 || (maj == 2 && min > 1) || (maj == 2 && min == 1 && pat >= 335)) print "supported"
    else print "unsupported"
}')
case "$version_gate" in
    supported) ;;
    unsupported)
        die "Claude Code $version is older than the minimum supported version 2.1.335; refusing without changing any files. Older versions are unsupported: <2.1.214 lacks \$CLAUDE_PID (hook identity checks fail), <2.1.145 lacks Stop background_tasks/session_crons arrays (false Done), and <2.1.335 lacks the Interrupt hook (interrupted turns stay active). Upgrade Claude Code to >= 2.1.335 and re-run the installer."
        ;;
    *) die "could not classify Claude Code version: $version" ;;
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

if ! result=$(run_settings_helper install "$helper_src" "$statusline"); then
    exit 1
fi

events_count=13
events_note="all 13 canonical events, including Interrupt"
if [ "$result" = updated ]; then
    if [ -f "$settings.bak" ]; then
        printf 'Installed DshBar Claude Code hooks (%s) in %s; previous settings saved at %s.\n' "$events_note" "$settings" "$settings.bak"
    else
        printf 'Installed DshBar Claude Code hooks (%s) in %s.\n' "$events_note" "$settings"
    fi
else
    printf 'DshBar Claude Code hooks are already up to date in %s (%s; no changes written).\n' "$settings" "$events_note"
fi
printf 'Helper: %s\n' "$stable_helper"
printf 'Events: %s\n' "$events_count"
if [ "$statusline" = wrap ]; then
    printf 'Statusline: wrap (existing statusLine.command chained with byte-identical stdout passthrough when present; original recorded for --uninstall restoration).\n'
elif [ "$statusline" = replace ]; then
    printf 'Statusline: replace (statusLine replaced; original recorded for --uninstall restoration; --uninstall restores it).\n'
fi
printf 'Restart Claude Code to load the hooks. If Claude Code was running while editing settings.json, quit it and re-run this installer if it rewrites the file.\n'
