#!/bin/sh
# Installs or updates DshBar:
#   curl -fsSL https://raw.githubusercontent.com/riesbri/dshbar/main/install.sh | sh
# Set DSHBAR_VERSION=0.3.1 to choose a version, or DSHBAR_APP_DIR to choose a folder.
set -eu

app=
work=
stopped=0
releases=${DSHBAR_RELEASES_URL:-https://github.com/riesbri/dshbar/releases}

die() {
    printf 'DshBar was not installed: %s\n' "$*" >&2
    exit 1
}

open_app() {
    [ "${DSHBAR_NO_OPEN:-0}" = 1 ] || open "$app"
}

# Also runs after Ctrl-C or a failure: put the old app back unless a new one is in place.
cleanup() {
    if [ ! -e "$app" ] && [ -e "$work/old" ]; then
        mv "$work/old" "$app"
    fi
    if [ "$stopped" = 1 ] && [ -e "$app" ]; then
        open_app
    fi
    rm -rf "$work"
}

# Everything runs from main, so a download that stops halfway does nothing.
main() {
    [ "$(uname -s)" = Darwin ] || die "it needs macOS."
    [ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" = 1 ] || die "it needs a Mac with Apple silicon."
    [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || die "it needs macOS 14 or newer."
    for caskroom in /opt/homebrew/Caskroom /usr/local/Caskroom; do
        [ ! -d "$caskroom/dshbar" ] || die "Homebrew manages this copy. Run: brew upgrade --cask dshbar"
    done

    folder=${DSHBAR_APP_DIR:-}
    if [ -z "$folder" ]; then
        folder=/Applications
        if [ -e "$folder/DshBar.app" ]; then
            [ -w "$folder" ] || die "you cannot change $folder/DshBar.app. Ask an administrator to update it."
        elif [ -e "$HOME/Applications/DshBar.app" ] || [ ! -w "$folder" ]; then
            folder="$HOME/Applications"
        fi
    fi
    mkdir -p "$folder"
    app="$folder/DshBar.app"

    version=${DSHBAR_VERSION:-}
    if [ -z "$version" ]; then
        # The "latest" page redirects to .../tag/v<version>.
        latest=$(curl -fsSL -o /dev/null -w '%{url_effective}' "$releases/latest") ||
            die "could not reach $releases"
        version=${latest##*/v}
    fi
    printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$' ||
        die "could not find the latest version."

    work=$(mktemp -d "$folder/.dshbar-install.XXXXXX") || die "cannot write to $folder"
    trap cleanup EXIT
    trap 'exit 1' HUP INT TERM

    archive="DshBar-$version-arm64.zip"
    printf 'Downloading DshBar %s...\n' "$version"
    for file in "$archive" "$archive.sha256"; do
        curl -fsSL -o "$work/$file" "$releases/download/v$version/$file" || die "could not download $file"
    done
    (cd "$work" && shasum -a 256 -c "$archive.sha256" >/dev/null 2>&1) || die "the download is damaged."
    ditto -x -k "$work/$archive" "$work/new" || die "could not unpack the download."
    codesign --verify --strict "$work/new/DshBar.app" 2>/dev/null || die "the app in the download is damaged."

    if pkill -x -U "$(id -u)" DshBar; then
        stopped=1
        sleep 1
    fi
    if [ -e "$app" ]; then
        mv "$app" "$work/old" || die "could not replace $app"
    fi
    mv "$work/new/DshBar.app" "$app" || die "could not write to $folder"
    stopped=0

    printf 'Installed %s\n' "$app"
    open_app
    printf 'Look for DshBar in the menu bar, then connect your agents there.\n'
}

main "$@"
