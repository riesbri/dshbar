#!/bin/sh
# Runs install.sh against a local folder that looks like the GitHub releases page.
#   scripts/test-install.sh <archive.zip>
set -eu

archive=$1
name=$(basename -- "$archive")
version=${name#DshBar-}
version=${version%-arm64.zip}
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/dshbar-install-test.XXXXXX")
trap 'rm -rf "$scratch"' EXIT

fail() {
    printf 'test-install: FAIL: %s\n' "$*" >&2
    exit 1
}

release="$scratch/releases/download/v$version"
mkdir -p "$release" "$scratch/apps" "$scratch/bin"
cp "$archive" "$archive.sha256" "$release/"
# Never stop a copy of DshBar that is running on this Mac.
printf '#!/bin/sh\nexit 1\n' > "$scratch/bin/pkill"
chmod 755 "$scratch/bin/pkill"

run() {
    env PATH="$scratch/bin:$PATH" DSHBAR_RELEASES_URL="file://$scratch/releases" DSHBAR_VERSION="$version" \
        DSHBAR_APP_DIR="$scratch/apps" DSHBAR_NO_OPEN=1 sh < "$repo/install.sh" > "$scratch/out" 2>&1
}

app="$scratch/apps/DshBar.app"
run || fail "install: $(cat "$scratch/out")"
[ -x "$app/Contents/MacOS/DshBar" ] || fail "the app is missing"
! xattr -p com.apple.quarantine "$app" >/dev/null 2>&1 || fail "the app is quarantined"

touch "$app/old-copy"
run || fail "update: $(cat "$scratch/out")"
[ ! -e "$app/old-copy" ] || fail "the old copy was not replaced"

# Interrupted right after the old app was moved away.
touch "$app/old-copy"
cat > "$scratch/bin/mv" <<'SH'
#!/bin/sh
/bin/mv "$@"
case "$2" in */old) kill -TERM "$PPID" ;; esac
SH
chmod 755 "$scratch/bin/mv"
! run || fail "an interrupted update reported success"
rm "$scratch/bin/mv"
[ -e "$app/old-copy" ] || fail "an interrupted update lost the installed app"

printf 'x' >> "$release/$name"
! run || fail "a damaged download was installed"
grep -q 'the download is damaged' "$scratch/out" || fail "a damaged download is not explained"
[ -e "$app/old-copy" ] || fail "a failed update changed the installed app"
[ "$(ls -A "$scratch/apps")" = DshBar.app ] || fail "temporary files were left behind"
printf 'test-install: passed\n'
