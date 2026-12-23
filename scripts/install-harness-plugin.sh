#!/bin/sh
# Explicit installer for the DshBar Harness status plugin.
#
#   ./scripts/install-harness-plugin.sh [--app PATH] [--dsh PATH] [--home PATH]
#                                       [--profile NAME] [--uninstall]
#
# The plugin is installed with the standard `dsh plugin` command from a stable
# per-profile copy under ~/Library/Application Support/DshBar. The copy's own
# bundle patch names the helper, so the installer never reads or rewrites the
# user's cordis.patch.yml. Moving or replacing DshBar.app therefore cannot
# invalidate the profile; re-run the installer after replacing the app to
# refresh both copies.
#
# By default the installer targets the DeepSeek Harness Desktop app's bundled
# `dsh` and its home (${DSH_HOME:-$HOME/.dsh}) when the app is installed. Without
# the app, or with DSHRS_HARNESS=managed, it falls back to dshrs's managed root.
# Explicit --dsh/--home options override the selected layout, and --root selects
# the managed layout. DSHRS_DESKTOP_APP names a Desktop app outside Applications.
# Before changing a profile, the installer verifies that the selected `dsh
# --version` satisfies the bundled plugin's engines.dsh requirement (a list
# of exact versions); stale or incompatible managed selections fail early with
# remediation instead of falling through to `dsh plugin add`.
#
# Nothing is installed automatically. This script never edits a profile unless
# it is run explicitly, and it does not start a Harness or DshBar process.

set -eu

usage() {
    cat <<'USAGE'
Usage: scripts/install-harness-plugin.sh [options]

Install the DshBar status plugin for DeepSeek Harness Desktop or dshrs. Run it after building/installing DshBar.

Options:
  --app PATH       DshBar.app to use (default: the enclosing app when this
                   script is under Contents/Resources, then /Applications/
                   DshBar.app, then ./.build/DshBar.app)
  --dsh PATH       Harness `dsh` executable (default: the DeepSeek Harness
                   Desktop app's bundled dsh when installed, otherwise the
                   selected runtime in dshrs's managed root)
  --home PATH      Harness home (default: ${DSH_HOME:-$HOME/.dsh} for the
                   Desktop app, otherwise <root>/harness-home)
  --profile NAME   Harness profile (default: with the Desktop app, its own
                   `desktop` profile, plus `sdk` if that exists; otherwise sdk)
  --root PATH      dshrs managed root (default: the macOS application-support
                   path, or $XDG_DATA_HOME/dshrs); passing --root selects the
                   managed layout instead of the Desktop app
  --uninstall      remove the plugin and its stable copies
  -h, --help       show this help

Defaults:
  Without --dsh/--home/--root, the installer uses the installed DeepSeek
  Harness Desktop app (checking /Applications/DeepSeek Harness.app and
  $HOME/Applications/DeepSeek Harness.app, or DSHRS_DESKTOP_APP) and its
  bundled runtime with home ${DSH_HOME:-$HOME/.dsh}. When the app is absent or
  DSHRS_HARNESS=managed is set, it uses dshrs's managed root instead.

Compatibility:
  The selected Harness executable must report a version listed in the bundled
  plugin's engines.dsh (0.3.0-rc.4, 0.3.0-rc.5 or 0.4.0-alpha.1).
  An incompatible or missing runtime is refused before the profile is changed.
USAGE
}

die() {
    printf 'install-harness-plugin: %s\n' "$*" >&2
    exit 1
}

# A downloaded app that macOS has not approved yet gets its helpers killed with SIGKILL.
require_runnable() {
    run_status=$( { "$1" --help >/dev/null 2>&1 </dev/null && echo 0 || echo "$?"; } 2>/dev/null )
    [ "$run_status" != 137 ] ||
        die "macOS blocked DshBar because it is not notarized. Allow it with: xattr -dr com.apple.quarantine \"${app:-/Applications/DshBar.app}\" and run this again"
}

app=
dsh=
home=
profile=sdk
profile_given=0
root=
uninstall=0
plugin=
helper=
expected_dsh=
plugin_remedy='Use the DeepSeek Harness Desktop runtime and ~/.dsh (or pass a compatible --dsh PATH), or update the managed runtime with: DSHRS_HARNESS=managed dshrs setup'

while [ $# -gt 0 ]; do
    case "$1" in
        --app) [ $# -ge 2 ] || die "--app needs a value"; app=$2; shift 2 ;;
        --dsh) [ $# -ge 2 ] || die "--dsh needs a value"; dsh=$2; shift 2 ;;
        --home) [ $# -ge 2 ] || die "--home needs a value"; home=$2; shift 2 ;;
        --profile) [ $# -ge 2 ] || die "--profile needs a value"; profile=$2; profile_given=1; shift 2 ;;
        --root) [ $# -ge 2 ] || die "--root needs a value"; root=$2; shift 2 ;;
        --uninstall) uninstall=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown argument: $1" ;;
    esac
done

[ -n "$profile" ] || die "--profile needs a non-empty name"
case "$profile" in
    .|..|*/*) die "invalid profile name: $profile" ;;
esac

harness_choice=${DSHRS_HARNESS:-auto}
desktop_app=

find_desktop_app() {
    desktop_app=
    if [ -n "${DSHRS_DESKTOP_APP:-}" ]; then
        candidate=$DSHRS_DESKTOP_APP
        if [ -x "$candidate/Contents/Resources/runtime/cli/bin/dsh" ]; then
            desktop_app=$candidate
        fi
        return 0
    fi
    for candidate in "/Applications/DeepSeek Harness.app" "$HOME/Applications/DeepSeek Harness.app"; do
        if [ -x "$candidate/Contents/Resources/runtime/cli/bin/dsh" ]; then
            desktop_app=$candidate
            break
        fi
    done
}

harness_version() {
    if ! version_output=$("$1" --version 2>/dev/null </dev/null); then
        return 1
    fi
    printf '%s\n' "$version_output" | tr -d '\r' | sed -n '1{s/[[:space:]]*$//; s/^.*[[:space:]]//; p;}'
}

# engines.dsh is a list of exact versions joined by " || "; no other range syntax is used.
is_supported_version() {
    case " || $expected_dsh || " in
        *" || $1 || "*) return 0 ;;
    esac
    return 1
}

if [ -n "$root" ]; then
    # Explicit --root keeps the managed layout; --dsh/--home still override it.
    layout=managed
elif [ -n "$dsh" ] && [ -n "$home" ]; then
    layout=explicit
else
    case "$harness_choice" in
        auto|managed|desktop) ;;
        *) die "DSHRS_HARNESS must be auto, desktop or managed, not: $harness_choice" ;;
    esac
    if [ "$harness_choice" = managed ]; then
        layout=managed
    else
        find_desktop_app
        if [ -n "$desktop_app" ]; then
            layout=desktop
        elif [ "$harness_choice" = desktop ]; then
            die "DSHRS_HARNESS=desktop, but DeepSeek Harness Desktop was not found; install it or set DSHRS_DESKTOP_APP"
        else
            layout=managed
        fi
    fi
fi

if [ "$layout" = desktop ]; then
    if [ -z "$dsh" ]; then
        dsh="$desktop_app/Contents/Resources/runtime/cli/bin/dsh"
    fi
    if [ -z "$home" ]; then
        home=${DSH_HOME:-$HOME/.dsh}
    fi
    [ -d "$home" ] || die "Harness home not found: $home (start DeepSeek Harness or dshrs once first, or pass --home PATH)"
elif [ "$layout" = explicit ]; then
    [ -d "$home" ] || die "Harness home not found: $home (run Harness once first or pass a valid --home PATH)"
else
    if [ -z "$root" ]; then
        if [ -n "${XDG_DATA_HOME:-}" ]; then
            base="$XDG_DATA_HOME"
        else
            base="$HOME/Library/Application Support"
        fi
        root="$base/dshrs"
    fi
    [ -d "$root" ] || die "dshrs managed root not found: $root (pass --root, --dsh and --home, or install DeepSeek Harness Desktop)"

    if [ -z "$home" ]; then
        home="$root/harness-home"
    fi
    [ -d "$home" ] || die "Harness home not found: $home (run dshrs setup or dshrs once first)"
fi

if [ "$uninstall" = 0 ]; then
    if [ -z "$app" ]; then
        # Invoked from a copy at DshBar.app/Contents/Resources, perhaps with the app
        # outside /Applications and from an arbitrary cwd.
        script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P) || die "cannot resolve this script's directory"
        bundled_app="$script_dir/../.."
        if [ -x "$bundled_app/Contents/MacOS/DshBar" ] && [ -f "$bundled_app/Contents/Info.plist" ]; then
            app=$bundled_app
        fi
    fi
    if [ -z "$app" ]; then
        cwd=$(pwd -P)
        for candidate in /Applications/DshBar.app "$cwd/.build/DshBar.app"; do
            if [ -d "$candidate" ]; then
                app=$candidate
                break
            fi
        done
    fi
    [ -n "$app" ] || die "DshBar.app not found; pass --app /path/to/DshBar.app"
    [ -d "$app" ] || die "not a DshBar.app: $app"
    app=$(cd -- "$app" && pwd -P) || die "cannot resolve the app path: $app"
    plugin="$app/Contents/Resources/harness-plugin"
    helper="$app/Contents/Helpers/dshbar-status-writer"
    [ -f "$plugin/package.json" ] || die "the app has no bundled status plugin: $plugin"
    [ -d "$plugin/src" ] || die "the app's bundled status plugin has no source: $plugin/src"
    [ -x "$helper" ] || die "the app has no executable status helper: $helper"
    helper=$(cd -- "$(dirname -- "$helper")" && pwd -P)/$(basename -- "$helper")
    require_runnable "$helper"
    expected_dsh=$(awk '
        /"engines"[[:space:]]*:[[:space:]]*\{/ { in_engines=1 }
        in_engines && match($0, /"dsh"[[:space:]]*:[[:space:]]*"[^"]*"/) {
            value = substr($0, RSTART, RLENGTH)
            sub(/^"dsh"[[:space:]]*:[[:space:]]*"/, "", value)
            sub(/"$/, "", value)
            print value
            exit
        }
        in_engines && /\}/ { in_engines=0 }
    ' "$plugin/package.json")
    [ -n "$expected_dsh" ] || die "cannot read engines.dsh from the bundled plugin manifest: $plugin/package.json"
fi

if [ "$layout" = managed ] && [ -z "$dsh" ]; then
    active=
    if [ -f "$root/state/selection.json" ]; then
        active=$(sed -n 's/.*"active"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
            "$root/state/selection.json" | head -1)
    fi
    active_dsh=
    if [ -n "$active" ]; then
        active_dsh="$root/runtimes/harness-$active/node_modules/.bin/dsh"
    fi
    if [ -z "$expected_dsh" ]; then
        # Uninstall does not run `dsh plugin add`; keep the existing selection.
        if [ -n "$active" ] && [ -x "$active_dsh" ]; then
            dsh=$active_dsh
        else
            candidates=$(find "$root/runtimes" -path '*/node_modules/.bin/dsh' -print 2>/dev/null || true)
            count=$(printf '%s\n' "$candidates" | sed '/^$/d' | wc -l | tr -d ' ')
            [ "$count" = 1 ] || die "cannot choose a managed Harness runtime; pass --dsh PATH"
            dsh=$candidates
        fi
    else
        active_version=
        active_version_read=0
        if [ -n "$active_dsh" ] && [ -x "$active_dsh" ]; then
            if active_version=$(harness_version "$active_dsh" 2>/dev/null) && [ -n "$active_version" ]; then
                active_version_read=1
            fi
        fi
        if [ "$active_version_read" = 1 ] && is_supported_version "$active_version"; then
            dsh=$active_dsh
        else
            compatible_dsh=
            compatible_count=0
            compatible_note=
            incompatible_note=
            candidates=$(find "$root/runtimes" -path '*/node_modules/.bin/dsh' -print 2>/dev/null | sort || true)
            while IFS= read -r candidate; do
                [ -n "$candidate" ] || continue
                [ -x "$candidate" ] || continue
                if candidate_version=$(harness_version "$candidate" 2>/dev/null) && [ -n "$candidate_version" ]; then
                    if is_supported_version "$candidate_version"; then
                        if [ -n "$compatible_note" ]; then
                            compatible_note="$compatible_note; $candidate"
                        else
                            compatible_note=$candidate
                        fi
                        compatible_dsh=$candidate
                        compatible_count=$((compatible_count + 1))
                    elif [ -z "$incompatible_note" ]; then
                        incompatible_note="$candidate (version $candidate_version)"
                    fi
                elif [ -z "$incompatible_note" ]; then
                    incompatible_note="$candidate (version unknown)"
                fi
            done <<EOF
$candidates
EOF
            if [ "$compatible_count" = 1 ]; then
                dsh=$compatible_dsh
            elif [ "$compatible_count" -gt 1 ]; then
                if [ -n "$active" ]; then
                    printf 'install-harness-plugin: the selected managed runtime %s is missing or not supported (supported: %s).\n' \
                        "$active" "$expected_dsh" >&2
                fi
                die "multiple compatible managed Harness runtimes found under $root/runtimes ($compatible_note); pass --dsh PATH. $plugin_remedy"
            elif [ -n "$active" ]; then
                if [ "$active_version_read" = 1 ]; then
                    die "selected managed Harness runtime $active_version ($active_dsh) is stale or incompatible with the bundled plugin's engines.dsh $expected_dsh; refusing to modify the profile. $plugin_remedy"
                elif [ -n "$active_dsh" ] && [ -x "$active_dsh" ]; then
                    die "could not determine the version of the selected managed Harness runtime $active_dsh (--version failed); the bundled plugin requires engines.dsh $expected_dsh; refusing to modify the profile. $plugin_remedy"
                fi
                die "managed Harness runtime $active selected in $root/state/selection.json is not installed at $active_dsh (plugin requires engines.dsh $expected_dsh); refusing to modify the profile. $plugin_remedy"
            elif [ -n "$incompatible_note" ]; then
                die "no compatible managed Harness runtime found in $root/runtimes (found incompatible $incompatible_note; plugin requires engines.dsh $expected_dsh); refusing to modify the profile. $plugin_remedy"
            else
                die "no compatible managed Harness runtime found in $root/runtimes (plugin requires engines.dsh $expected_dsh); refusing to modify the profile. $plugin_remedy"
            fi
        fi
    fi
fi
[ -x "$dsh" ] || die "Harness executable not found: $dsh"

if [ "$uninstall" = 0 ]; then
    if ! actual_version=$(harness_version "$dsh"); then
        die "cannot determine Harness version from $dsh (--version failed); the bundled plugin requires engines.dsh $expected_dsh. $plugin_remedy"
    fi
    if [ -z "$actual_version" ]; then
        die "cannot determine Harness version from $dsh (--version printed no version); the bundled plugin requires engines.dsh $expected_dsh. $plugin_remedy"
    fi
    if ! is_supported_version "$actual_version"; then
        die "Harness runtime $dsh reports version $actual_version, but the bundled plugin requires engines.dsh $expected_dsh; refusing to modify the profile. $plugin_remedy"
    fi
fi

if [ "${DSHLINE_STATUS_EXPORT:-}" = 1 ]; then
    printf 'Note: DSHLINE_STATUS_EXPORT=1 enables the old dshline-rust exporter.\n' >&2
    printf 'Unset it for this host; the plugin publishes v2 and the old exporter would duplicate sessions.\n' >&2
fi

# The Desktop app loads only its own reserved profile, while dshrs and the SDK use `sdk`.
if [ "$layout" = desktop ] && [ "$profile_given" = 0 ] && [ -f "$home/profiles/desktop/package.json" ]; then
    profile=desktop
fi
if [ "$profile" = desktop ]; then
    [ -n "$desktop_app" ] || find_desktop_app
    desktop_executable="$desktop_app/Contents/MacOS/DeepSeek Harness"
    if [ -n "$desktop_app" ] && ps -axo command= | grep -Fxq -- "$desktop_executable"; then
        die "quit DeepSeek Harness first, then run this again"
    fi
    if [ "$uninstall" = 0 ] && [ ! -f "$home/profiles/desktop/package.json" ]; then
        die "DeepSeek Harness Desktop has no profile in $home yet; open the app once, quit it, then run this again"
    fi
    if [ "$profile_given" = 0 ] && [ -f "$home/profiles/sdk/package.json" ]; then
        set -- --profile sdk --dsh "$dsh" --home "$home"
        [ -z "$app" ] || set -- "$@" --app "$app"
        [ "$uninstall" = 0 ] || set -- "$@" --uninstall
        /bin/sh "$0" "$@" || die "could not update the sdk profile; the desktop profile was not changed"
    fi
fi

# Trailing slashes would derive a different profile key for the same home.
while :; do
    case "$home" in
        ?*/) home=${home%/} ;;
        *) break ;;
    esac
done

support_root="${DSHBAR_SUPPORT_DIR:-$HOME/Library/Application Support/DshBar}"
mkdir -p "$support_root" || die "cannot create the DshBar support directory: $support_root"
support_root=$(cd -- "$support_root" && pwd -P) || die "cannot resolve the DshBar support directory"
# Scope the stable copies to this home/profile so uninstalling one profile cannot
# break the helper or source used by another.
profile_key=$(printf '%s\n%s' "$home" "$profile" | cksum | awk '{print $1}')
[ -n "$profile_key" ] || die "could not derive a profile key"
support="$support_root/$profile_key"
package="$home/profiles/$profile/package.json"
installed_plugin="$home/profiles/$profile/node_modules/dsh-plugin-dshbar"

# The dependency spec recorded by `dsh plugin`. Only read; this script never
# rewrites package.json.
dependency_spec() {
    [ -f "$package" ] || return 0
    sed -n 's/.*"dsh-plugin-dshbar"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$package" | head -1
}

helper_tmp=
plugin_dir=
dump_file=

cleanup() {
    if [ -n "$helper_tmp" ]; then
        rm -f "$helper_tmp"
    fi
    if [ -n "$dump_file" ]; then
        rm -f "$dump_file"
    fi
    if [ -n "$plugin_dir" ]; then
        # Keep a copy that the profile still references, so a failed rollback
        # leaves a diagnosable path rather than a dangling dependency.
        if [ "$(dependency_spec 2>/dev/null || true)" = "file:$plugin_dir" ]; then
            printf 'Kept %s because the profile still references it.\n' "$plugin_dir" >&2
        else
            rm -rf "$plugin_dir"
        fi
    fi
}
trap cleanup 0

# `dsh --dump-config` refuses the reserved desktop profile, so read the bundle list that
# `dsh plugin` maintains in its manifest instead.
desktop_bundles_have_status() {
    [ -f "$package" ] && [ -f "$installed_plugin/cordis.patch.yml" ] || return 1
    tr -d '\n' < "$package" | sed -n 's/.*"bundles"[[:space:]]*:[[:space:]]*\[\([^]]*\)\].*/\1/p' \
        | grep -q '"dsh-plugin-dshbar"'
}

composition_has_status() {
    if [ "$profile" = desktop ]; then
        desktop_bundles_have_status
        return
    fi
    DSH_HOME="$home" "$dsh" --profile "$profile" --dump-config 2>/dev/null | grep -q 'dshbar-status'
}

remove_plugin() {
    DSH_HOME="$home" "$dsh" plugin --profile "$profile" remove dsh-plugin-dshbar
}

add_plugin() {
    DSH_HOME="$home" "$dsh" plugin --profile "$profile" add "$1"
}

# Write the bundle-owned patch. This is our own copied file, never the user's
# profile patch. Single-quoted YAML only needs the quote doubled, so the helper
# path needs no JSON/YAML library.
write_bundle_patch() {
    destination=$1
    helper_path=$2
    if printf '%s' "$helper_path" | LC_ALL=C grep -q '[[:cntrl:]]'; then
        die "the helper path contains a control character: $helper_path"
    fi
    quoted=$(printf '%s' "$helper_path" | sed "s/'/''/g")
    {
        printf '%s\n' '- insert:'
        printf '%s\n' '    - id: dshbar-status'
        printf '%s\n' '      name: dsh-plugin-dshbar'
        printf '%s\n' '      config:'
        printf '        helper: '
        printf "'%s'\n" "$quoted"
    } > "$destination"
}

# Remove earlier stable copies once the new one is installed. The profile now
# references $1, so these are unreachable.
cleanup_generations() {
    current=$1
    for stale in "$support"/HarnessPlugin "$support"/HarnessPlugin.*; do
        [ -d "$stale" ] || continue
        [ "$stale" = "$current" ] && continue
        rm -rf "$stale"
    done
}

# Put back the dependency spec recorded before this run. The previous stable
# copy is still on disk, so this uses the standard plugin command rather than
# direct package.json edits.
restore_previous() {
    previous=$1
    removed=$2
    if [ -n "$previous" ] && [ "$removed" = 0 ] \
        && [ "$(dependency_spec)" = "$previous" ] \
        && [ -f "$installed_plugin/package.json" ] \
        && [ -f "$installed_plugin/src/index.js" ] \
        && composition_has_status; then
        printf 'The previous dsh-plugin-dshbar install is still composed; leaving it in place.\n' >&2
        return 0
    fi
    if [ -n "$previous" ]; then
        printf 'Restoring the previous dsh-plugin-dshbar install: %s\n' "$previous" >&2
        remove_plugin >/dev/null 2>&1 || true
        if add_plugin "$previous" >/dev/null 2>&1 && composition_has_status; then
            printf 'Previous install restored.\n' >&2
            return 0
        fi
        printf 'Could not restore the previous install automatically. Reinstall it with:\n' >&2
        printf '  DSH_HOME=%s %s plugin --profile %s add %s\n' "$home" "$dsh" "$profile" "$previous" >&2
        return 1
    fi
    remove_plugin >/dev/null 2>&1 || true
    printf 'No previous dsh-plugin-dshbar install to restore.\n' >&2
    return 1
}

if [ "$uninstall" = 1 ]; then
    previous=$(dependency_spec)
    if [ -n "$previous" ]; then
        if ! remove_plugin; then
            die "could not remove dsh-plugin-dshbar; the profile was not changed"
        fi
    fi
    rm -rf "$support"
    rmdir "$support_root" 2>/dev/null || true
    if [ -n "$previous" ]; then
        printf 'Removed dsh-plugin-dshbar and its stable copies.\n'
    else
        printf 'dsh-plugin-dshbar was not installed in profile %s; removed any stable copies.\n' "$profile"
    fi
    exit 0
fi

mkdir -p "$support"
plugin_dir=$(mktemp -d "$support/HarnessPlugin.XXXXXX") || die "cannot create the stable plugin directory"
# The helper belongs to this generation, so restoring the previous plugin also
# restores its exact helper. A failed upgrade can never pair old code with a new
# helper (or leave a new helper behind).
helper_dir="$plugin_dir/Helpers"
installed_helper="$helper_dir/dshbar-status-writer"
mkdir -p "$helper_dir"
helper_tmp=$(mktemp "$helper_dir/.dshbar-status-writer.XXXXXX") || die "cannot stage the status helper"
install -m 755 "$helper" "$helper_tmp" || die "cannot copy the status helper"
# macOS has just allowed this helper inside the app, but judges a copy outside it separately.
xattr -d com.apple.quarantine "$helper_tmp" 2>/dev/null || true
mv -f "$helper_tmp" "$installed_helper" || die "cannot install the status helper"
helper_tmp=

install -m 644 "$plugin/package.json" "$plugin_dir/package.json"
[ ! -f "$plugin/README.md" ] || install -m 644 "$plugin/README.md" "$plugin_dir/README.md"
cp -R "$plugin/src" "$plugin_dir/src"
write_bundle_patch "$plugin_dir/cordis.patch.yml" "$installed_helper"

previous=$(dependency_spec)
removed=0
if [ -n "$previous" ]; then
    stale=0
    case "$previous" in
        file:*|link:*)
            previous_path=${previous#*:}
            [ -e "$previous_path" ] || stale=1
            ;;
    esac
    # A dependency whose bundle row no longer composes is already broken; remove
    # it so pnpm can replace it. A working install is left in place until the new
    # copy is installed, so a failed upgrade cannot leave the profile empty.
    if [ "$stale" = 1 ] || ! composition_has_status; then
        printf 'Removing the previous dsh-plugin-dshbar install (its source is missing or it is not composed).\n' >&2
        if ! remove_plugin; then
            die "could not remove the previous dsh-plugin-dshbar; the profile was not changed"
        fi
        removed=1
    fi
fi

printf 'Installing %s\n' "$plugin_dir"
printf '  into profile %s at %s\n' "$profile" "$home"
if ! add_plugin "file:$plugin_dir"; then
    restore_previous "$previous" "$removed"
    exit 1
fi

dump_file=$(mktemp "${TMPDIR:-/tmp}/dshbar-dump.XXXXXX") || die "cannot create a temporary file"
# --dump-config parses the profile layers and proves the row and helper config
# are composed. It does not import src/index.js; the keyless installer
# integration test is the load proof. Do not claim a runtime load here.
composed=1
if [ "$profile" = desktop ]; then
    desktop_bundles_have_status || composed=0
elif ! DSH_HOME="$home" "$dsh" --profile "$profile" --dump-config > "$dump_file" \
    || ! grep -q 'dshbar-status' "$dump_file" \
    || ! grep -q 'dshbar-status-writer' "$dump_file"; then
    composed=0
fi
if [ "$composed" = 0 ] \
    || ! cmp -s "$plugin_dir/cordis.patch.yml" "$installed_plugin/cordis.patch.yml" \
    || [ ! -f "$installed_plugin/src/index.js" ]; then
    rm -f "$dump_file"
    dump_file=
    printf 'The new plugin did not compose; rolling back.\n' >&2
    restore_previous "$previous" "$removed"
    exit 1
fi
rm -f "$dump_file"
dump_file=

cleanup_generations "$plugin_dir"
plugin_dir=
printf 'Installed. dshbar-status is composed in profile %s.\n' "$profile"
if [ "$profile" = desktop ]; then
    printf 'Open DeepSeek Harness to load it.\n'
else
    printf 'Restart dshrs (or your Harness host) to load it.\n'
fi
if [ "$layout" = desktop ] && [ "$profile_given" = 0 ] && [ "$profile" != desktop ]; then
    printf 'To connect the DeepSeek Harness Desktop app as well, open it once, quit it, then run this again.\n'
fi
