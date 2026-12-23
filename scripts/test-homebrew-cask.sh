#!/bin/sh
# CI-friendly smoke test for the Homebrew cask template renderer (no network, no brew state).
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
repo_dir=$(dirname -- "$script_dir")
render="$script_dir/update-homebrew-cask.sh"
template="$repo_dir/packaging/homebrew/dshbar.rb.template"

[ -x "$render" ] || { printf 'missing executable: %s\n' "$render" >&2; exit 1; }
[ -f "$template" ] || { printf 'missing template: %s\n' "$template" >&2; exit 1; }

scratch=$(mktemp -d "${TMPDIR:-/tmp}/dshbar-cask-test.XXXXXX")
trap 'rm -rf "$scratch"' EXIT

fail() {
  printf 'homebrew cask test failed: %s\n' "$*" >&2
  exit 1
}

# The template carries the required app/zap contract and placeholders.
grep -Fq 'version "__VERSION__"' "$template" || fail "version placeholder"
grep -Fq 'sha256 "__SHA256__"' "$template" || fail "sha256 placeholder"
grep -Fq 'app "DshBar.app"' "$template" || fail "app stanza"
grep -Fq '~/Library/Application Support/DshBar' "$template" || fail "zap generations path"
grep -Fq 'install-harness-plugin.sh' "$template" || fail "installer discoverability"
if grep -Fq 'dshbar-status-writer' "$template"; then fail "cask must not embed helper binary path"; fi

zip_name="DshBar-1.2.3-arm64.zip"
zip="$scratch/$zip_name"
printf 'fake release archive for cask renderer test\n' > "$zip"
expected_sha=$(shasum -a 256 "$zip" | awk '{print $1}')

sh "$render" 1.2.3 "$zip" --output "$scratch/out/Casks/dshbar.rb" >/dev/null
rendered="$scratch/out/Casks/dshbar.rb"
[ -f "$rendered" ] || fail "rendered output missing"
grep -Fq 'version "1.2.3"' "$rendered" || fail "rendered version"
grep -Fq "sha256 \"$expected_sha\"" "$rendered" || fail "rendered sha256"
grep -Fq 'releases/download/v#{version}/DshBar-#{version}-arm64.zip' "$rendered" || fail "release url"
if grep -Fq '__VERSION__' "$rendered" || grep -Fq '__SHA256__' "$rendered"; then fail "placeholder left in rendered cask"; fi
if command -v ruby >/dev/null 2>&1; then
  ruby -c "$rendered" >/dev/null || fail "rendered cask ruby syntax"
fi

# Invalid inputs fail before writing anything.
set +e
sh "$render" "../evil" "$zip" --output "$scratch/evil.rb" >/dev/null 2>&1
code=$?
set -e
[ "$code" -ne 0 ] || fail "invalid version accepted"
[ ! -e "$scratch/evil.rb" ] || fail "invalid version wrote output"

set +e
sh "$render" 1.2.3 "$scratch/missing.zip" --output "$scratch/missing.rb" >/dev/null 2>&1
code=$?
set -e
[ "$code" -ne 0 ] || fail "missing archive accepted"
[ ! -e "$scratch/missing.rb" ] || fail "missing archive wrote output"

set +e
sh "$render" 1.2.3 "$zip" --tap-dir "$scratch/tap" --output "$scratch/both.rb" >/dev/null 2>&1
code=$?
set -e
[ "$code" -ne 0 ] || fail "two targets accepted"

# Tap mode writes Casks/dshbar.rb and is idempotent on a repeat render.
tap="$scratch/tap"
out1=$(sh "$render" 1.2.3 "$zip" --tap-dir "$tap")
[ -f "$tap/Casks/dshbar.rb" ] || fail "tap cask missing"
cmp -s "$rendered" "$tap/Casks/dshbar.rb" || fail "tap cask differs from rendered cask"
case $out1 in Updated*) ;; *) fail "first tap render output: $out1" ;; esac
out2=$(sh "$render" 1.2.3 "$zip" --tap-dir "$tap")
case $out2 in "Cask unchanged:"*) ;; *) fail "second tap render output: $out2" ;; esac

# A new version rewrites the tap cask with the new sha256.
zip2="$scratch/DshBar-1.2.4-arm64.zip"
printf 'next release archive\n' > "$zip2"
sh "$render" 1.2.4 "$zip2" --tap-dir "$tap" >/dev/null
grep -Fq 'version "1.2.4"' "$tap/Casks/dshbar.rb" || fail "tap version bump"
expected2=$(shasum -a 256 "$zip2" | awk '{print $1}')
grep -Fq "sha256 \"$expected2\"" "$tap/Casks/dshbar.rb" || fail "tap sha bump"

# Help and script syntax.
sh "$render" --help >/dev/null
sh -n "$render"
sh -n "$0"
printf 'homebrew cask template test passed\n'
