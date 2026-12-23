#!/bin/sh
# Render packaging/homebrew/dshbar.rb.template for a release archive and optionally
# write it to a Homebrew tap checkout. No network access and no publishing here.
#
#   sh scripts/update-homebrew-cask.sh VERSION ZIP [--tap-dir DIR | --output FILE]
set -eu

usage() {
  cat <<'EOF'
Usage: update-homebrew-cask.sh VERSION ZIP [--tap-dir DIR | --output FILE]

  VERSION    release version without the leading v (for example 0.2.0)
  ZIP        built DshBar-VERSION-arm64.zip (SHA-256 is computed from it)
  --tap-dir  write DIR/Casks/dshbar.rb (prints Updated/unchanged path)
  --output   write the rendered cask to FILE
  (no target prints the rendered cask to stdout)

The rendered file is syntax-checked with ruby -c when ruby is available.
EOF
}

die() {
  printf 'update-homebrew-cask: %s\n' "$*" >&2
  exit 1
}

case ${1:-} in -h|--help) usage; exit 0 ;; esac
[ $# -ge 2 ] || { usage >&2; exit 2; }
version=$1
zip=$2
shift 2
tap_dir=
output=
while [ $# -gt 0 ]; do
  case $1 in
    --tap-dir) [ $# -ge 2 ] || die "--tap-dir needs a directory"; tap_dir=$2; shift 2 ;;
    --output) [ $# -ge 2 ] || die "--output needs a file"; output=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done
if [ -n "$tap_dir" ] && [ -n "$output" ]; then die "choose either --tap-dir or --output, not both"; fi

printf '%s' "$version" | grep -Eq '^[0-9A-Za-z][0-9A-Za-z._-]*$' \
  || die "invalid release version: $version"
[ -f "$zip" ] || die "release archive not found: $zip"
sha=$(shasum -a 256 "$zip" | awk '{print $1}')
printf '%s' "$sha" | grep -Eq '^[0-9a-f]{64}$' || die "could not compute SHA-256 for $zip"

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
repo_dir=$(dirname -- "$script_dir")
template="$repo_dir/packaging/homebrew/dshbar.rb.template"
[ -f "$template" ] || die "missing cask template: $template"

tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/dshbar-cask.XXXXXX")
trap 'rm -rf "$tmp_dir"' EXIT
rendered="$tmp_dir/dshbar.rb"
sed -e "s/__VERSION__/$version/g" -e "s/__SHA256__/$sha/g" "$template" > "$rendered"
if grep -q '__VERSION__\|__SHA256__' "$rendered"; then
  die "template still contains an unreplaced placeholder"
fi
if command -v ruby >/dev/null 2>&1; then
  ruby -c "$rendered" >/dev/null || die "rendered cask failed ruby syntax check"
fi

if [ -n "$output" ]; then
  mkdir -p "$(dirname -- "$output")"
  cp "$rendered" "$output.tmp.$$"
  mv "$output.tmp.$$" "$output"
  printf 'Wrote %s\n' "$output"
elif [ -n "$tap_dir" ]; then
  target="$tap_dir/Casks/dshbar.rb"
  mkdir -p "$tap_dir/Casks"
  if [ -f "$target" ] && cmp -s "$rendered" "$target"; then
    printf 'Cask unchanged: %s\n' "$target"
  else
    cp "$rendered" "$target.tmp.$$"
    mv "$target.tmp.$$" "$target"
    printf 'Updated %s\n' "$target"
  fi
else
  cat "$rendered"
fi
