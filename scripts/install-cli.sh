#!/bin/sh
# Install a symlink to the DshBar CLI (`dshbar`) into a directory on PATH.
#
#   ./scripts/install-cli.sh [--app PATH] [--bin DIR] [--uninstall]
#
# The CLI lives inside DshBar.app at Contents/Helpers/dshbar. Existing foreign
# `dshbar` entries are preserved and reported, never overwritten. Uninstall
# removes only a symlink that points at a DshBar CLI.

set -eu

usage() {
    cat <<'USAGE'
Usage: scripts/install-cli.sh [options]

Install (or remove) the `dshbar` symlink for the DshBar CLI.

Options:
  --app PATH       DshBar.app to use (default: the enclosing app when this
                   script is under Contents/Resources, then /Applications/
                   DshBar.app, then ./.build/DshBar.app)
  --bin DIR        directory for the symlink (default: $DSHBAR_BIN_DIR when
                   set, then /usr/local/bin if you can write to it, otherwise
                   ~/.local/bin)
  --uninstall      remove the DshBar CLI symlink if it is ours
  -h, --help       show this help
USAGE
}

die() {
    printf 'install-cli: %s\n' "$*" >&2
    exit 1
}

# A downloaded app that macOS has not approved yet gets its helpers killed with SIGKILL.
require_runnable() {
    run_status=$( { "$1" --help >/dev/null 2>&1 </dev/null && echo 0 || echo "$?"; } 2>/dev/null )
    [ "$run_status" != 137 ] ||
        die "macOS blocked DshBar because it is not notarized. Allow it with: xattr -dr com.apple.quarantine \"${app:-/Applications/DshBar.app}\" and run this again"
}

app=
bin=${DSHBAR_BIN_DIR:-}
bin_given=0
uninstall=0

while [ $# -gt 0 ]; do
    case "$1" in
        --app) [ $# -ge 2 ] || die "--app needs a value"; app=$2; shift 2 ;;
        --bin) [ $# -ge 2 ] || die "--bin needs a value"; bin=$2; bin_given=1; shift 2 ;;
        --uninstall) uninstall=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown argument: $1" ;;
    esac
done

if [ -z "$app" ]; then
    script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
    contents_dir=$(dirname -- "$script_dir")
    bundle_dir=$(dirname -- "$contents_dir")
    if [ "$(basename -- "$script_dir")" = Resources ] &&
       [ "$(basename -- "$contents_dir")" = Contents ] &&
       [ -d "$bundle_dir" ]; then
        app=$bundle_dir
    elif [ -d /Applications/DshBar.app ]; then
        app=/Applications/DshBar.app
    elif [ -d ./.build/DshBar.app ]; then
        app=./.build/DshBar.app
    fi
fi

[ "$bin_given" = 0 ] || [ -n "$bin" ] || die "--bin needs a non-empty path"
if [ -z "$bin" ]; then
    # /usr/local/bin belongs to root on most Apple silicon Macs. Uninstall looks where the link is.
    bin=/usr/local/bin
    if [ "$uninstall" = 1 ]; then
        [ -L "$bin/dshbar" ] || bin="$HOME/.local/bin"
    elif [ ! -d "$bin" ] || [ ! -w "$bin" ]; then
        bin="$HOME/.local/bin"
    fi
fi
if [ ! -d "$bin" ] && [ "$uninstall" = 1 ]; then
    printf 'install-cli: no dshbar entry at %s\n' "$bin/dshbar"
    exit 0
fi
case "$bin" in
    "$HOME"/*) mkdir -p "$bin" || die "cannot create destination directory: $bin" ;;
esac
if [ ! -d "$bin" ]; then
    parent=$(dirname -- "$bin")
    if [ ! -d "$parent" ]; then
        die "destination directory does not exist: $bin (try --bin \"\$HOME/.local/bin\")"
    fi
    [ -w "$parent" ] || die "destination directory is not writable: $parent (try --bin \"\$HOME/.local/bin\")"
    mkdir -p "$bin" || die "cannot create destination directory: $bin"
fi
[ -d "$bin" ] || die "destination is not a directory: $bin"
link="$bin/dshbar"

is_dshbar_link() {
    [ -L "$link" ] || return 1
    target=$(readlink "$link" 2>/dev/null || true)
    case "$target" in
        */DshBar.app/Contents/Helpers/dshbar) return 0 ;;
        */Contents/Helpers/dshbar) return 0 ;;
        *) return 1 ;;
    esac
}

if [ "$uninstall" = 1 ]; then
    if [ ! -e "$link" ] && [ ! -L "$link" ]; then
        printf 'install-cli: no dshbar entry at %s\n' "$link"
        exit 0
    fi
    if is_dshbar_link; then
        [ -w "$bin" ] || die "destination directory is not writable: $bin"
        rm -f "$link"
        printf 'Removed %s\n' "$link"
        exit 0
    fi
    die "preserving foreign entry at $link"
fi

[ -n "$app" ] || die "cannot find DshBar.app; pass --app PATH"
[ -d "$app" ] || die "DshBar.app not found: $app"
app=$(CDPATH= cd -- "$app" && pwd -P) || die "cannot resolve app path: $app"
cli="$app/Contents/Helpers/dshbar"
[ -x "$cli" ] || die "DshBar CLI not found or not executable: $cli"
require_runnable "$cli"
if [ -e "$link" ] || [ -L "$link" ]; then
    if is_dshbar_link; then
        [ -w "$bin" ] || die "destination directory is not writable: $bin"
        rm -f "$link"
    else
        die "refusing to replace existing foreign entry: $link"
    fi
fi
[ -w "$bin" ] || die "destination directory is not writable: $bin"
ln -s "$cli" "$link" || die "cannot create symlink: $link"
printf 'Installed %s -> %s\n' "$link" "$cli"
case ":$PATH:" in
    *":$bin:"*) ;;
    *)
        printf '%s is not on your PATH. To add it for zsh, run:\n' "$bin"
        printf "  echo 'export PATH=\"%s:\$PATH\"' >> ~/.zshrc\n" "$bin"
        printf 'Then open a new terminal.\n'
        ;;
esac
