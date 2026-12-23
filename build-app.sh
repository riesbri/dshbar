#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s [--demo | --test | --release VERSION]\n' "$0"
  printf 'Build a local DshBar.app bundle.\n'
  printf '  --demo           build, then launch with simulated states\n'
  printf '  --test           run the Swift tests instead\n'
  printf '  --release VER    build, version, sign and write DshBar-VER-arm64.zip (+ .sha256)\n'
}

mode=build
release_version=
case ${1:-} in
  '') ;;
  --demo) mode=demo ;;
  --test) mode=test ;;
  --release)
    [[ $# -eq 2 ]] || { usage >&2; exit 2; }
    release_version=$2
    [[ $release_version =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ ]] || {
      printf 'Invalid release version: %s\n' "$release_version" >&2
      exit 2
    }
    mode=release
    ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
if [[ $mode != release && $# -gt 1 ]]; then usage >&2; exit 2; fi

app_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
widget_plist="$app_dir/packaging/widget/DshBarWidget-Info.plist"
app_entitlements="$app_dir/packaging/widget/DshBar.entitlements"
widget_entitlements="$app_dir/packaging/widget/DshBarWidget.entitlements"
for required in "$widget_plist" "$app_entitlements" "$widget_entitlements"; do
  [[ -f "$required" ]] || { printf 'Missing widget packaging file: %s\n' "$required" >&2; exit 1; }
done
if [[ $(uname -s) != Darwin ]]; then
  printf 'DshBar requires macOS and the Swift toolchain.\n' >&2
  exit 1
fi
[[ -f "$app_dir/INSTALL.txt" ]] || {
  printf 'Missing release install instructions: %s/INSTALL.txt\n' "$app_dir" >&2
  exit 1
}

# Keep compiler/package caches alongside the build; the app has no dependencies.
cache="$app_dir/.build/local-cache"
mkdir -p "$cache/clang" "$cache/swift"
export CLANG_MODULE_CACHE_PATH="$cache/clang"
flags=(--package-path "$app_dir" --cache-path "$cache/packages" --config-path "$cache/config"
  --security-path "$cache/security" --manifest-cache local -Xswiftc -module-cache-path -Xswiftc "$cache/swift")
# Some externally sandboxed CI runners cannot start SwiftPM's nested sandbox.
if [[ ${DSHBAR_SWIFTPM_DISABLE_SANDBOX:-0} == 1 ]]; then flags+=(--disable-sandbox); fi
if [[ $mode == test ]]; then
  # Some standalone Command Line Tools installs do not discover the Swift Testing plugin.
  swift_path=$(xcrun --no-cache --find swift)
  testing_plugins="$(dirname -- "$swift_path")/../lib/swift/host/plugins/testing"
  if [[ -f "$testing_plugins/libTestingMacros.dylib" ]]; then
    flags+=(-Xswiftc -plugin-path -Xswiftc "$testing_plugins")
  fi
  exec swift test "${flags[@]}" --disable-xctest
fi
swift build "${flags[@]}" --configuration release
bin_dir=$(swift build "${flags[@]}" --configuration release --show-bin-path)
bundle="$app_dir/.build/DshBar.app"
# Start clean so a file removed from the source cannot survive into a release.
rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Helpers" "$bundle/Contents/Resources/harness-plugin" "$bundle/Contents/PlugIns/DshBarWidget.appex/Contents/MacOS"
install -m 755 "$bin_dir/DshBar" "$bundle/Contents/MacOS/DshBar"
# Generate the standard 1x and Retina Finder sizes from the approved 1024 px master.
icons="$app_dir/packaging/icons"
iconset="$app_dir/.build/Ripple.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
  sips -Z "$size" "$icons/Ripple.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  sips -Z "$((size * 2))" "$icons/Ripple.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$bundle/Contents/Resources/Ripple.icns"
install -m 644 "$icons/RippleTemplate.svg" "$bundle/Contents/Resources/RippleTemplate.svg"
# Optional Harness status plugin writer (plugin/README.md); inert unless a profile opts in.
install -m 755 "$bin_dir/dshbar-status-writer" "$bundle/Contents/Helpers/dshbar-status-writer"
# Read-only CLI (SwiftPM product is dshbar-cli to avoid a case-insensitive output collision
# with the app product DshBar); installed under its command name.
install -m 755 "$bin_dir/dshbar-cli" "$bundle/Contents/Helpers/dshbar"
# One WidgetKit extension (small + medium) reads the app-group projection written by the app.
install -m 755 "$bin_dir/DshBarWidget" "$bundle/Contents/PlugIns/DshBarWidget.appex/Contents/MacOS/DshBarWidget"
install -m 644 "$widget_plist" "$bundle/Contents/PlugIns/DshBarWidget.appex/Contents/Info.plist"
# Strip the bundle copies, never the SwiftPM build products. The Release binaries keep a large
# local symbol/string table useful only to debuggers; SwiftPM's separate dSYM retains symbolication.
# This must happen before codesign: changing a Mach-O invalidates its code signature.
for binary in "$bundle/Contents/MacOS/DshBar" "$bundle/Contents/Helpers/dshbar-status-writer" "$bundle/Contents/Helpers/dshbar" "$bundle/Contents/PlugIns/DshBarWidget.appex/Contents/MacOS/DshBarWidget"; do
  strip -x "$binary" || {
    printf 'Failed to strip release binary: %s\n' "$binary" >&2
    exit 1
  }
done
# Bundle the plugin source so the explicit installer can add it with `file:`.
install -m 644 "$app_dir/plugin/package.json" "$bundle/Contents/Resources/harness-plugin/package.json"
install -m 644 "$app_dir/plugin/cordis.patch.yml" "$bundle/Contents/Resources/harness-plugin/cordis.patch.yml"
install -m 644 "$app_dir/plugin/README.md" "$bundle/Contents/Resources/harness-plugin/README.md"
cp -R "$app_dir/plugin/src" "$bundle/Contents/Resources/harness-plugin/src"
# Make the release installer and its instructions available without a repository checkout.
install -m 755 "$app_dir/scripts/install-harness-plugin.sh" "$bundle/Contents/Resources/install-harness-plugin.sh"
install -m 755 "$app_dir/scripts/install-claude-code-hooks.sh" "$bundle/Contents/Resources/install-claude-code-hooks.sh"
install -m 755 "$app_dir/scripts/install-codex-hooks.sh" "$bundle/Contents/Resources/install-codex-hooks.sh"
install -m 755 "$app_dir/scripts/install-cli.sh" "$bundle/Contents/Resources/install-cli.sh"
install -m 644 "$app_dir/INSTALL.txt" "$bundle/Contents/Resources/INSTALL.txt"
install -m 644 "$app_dir/LICENSE" "$bundle/Contents/Resources/LICENSE"
install -m 644 "$app_dir/LICENSE" "$bundle/Contents/Resources/harness-plugin/LICENSE"
install -m 644 "$app_dir/Info.plist" "$bundle/Contents/Info.plist"
codesign --force --sign - "$bundle/Contents/Helpers/dshbar-status-writer"
codesign --force --sign - "$bundle/Contents/Helpers/dshbar"
codesign --force --sign - --entitlements "$widget_entitlements" "$bundle/Contents/PlugIns/DshBarWidget.appex"
codesign --force --sign - --entitlements "$app_entitlements" "$bundle"
printf 'Built %s\n' "$bundle"

if [[ $mode == release ]]; then
  # Derived from the version so the build number always increases between releases, no matter
  # who builds them: 0.3.1 -> 301, 1.2.0 -> 10200.
  if [[ $release_version =~ ^([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
    bundle_version=$((10#${BASH_REMATCH[1]} * 10000 + 10#${BASH_REMATCH[2]} * 100 + 10#${BASH_REMATCH[3]}))
  else
    printf 'Release version must start with MAJOR.MINOR.PATCH: %s\n' "$release_version" >&2
    exit 2
  fi
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $release_version" "$bundle/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $bundle_version" "$bundle/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $release_version" "$bundle/Contents/PlugIns/DshBarWidget.appex/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $bundle_version" "$bundle/Contents/PlugIns/DshBarWidget.appex/Contents/Info.plist"
  codesign --force --sign - --entitlements "$widget_entitlements" "$bundle/Contents/PlugIns/DshBarWidget.appex"
  codesign --force --sign - --entitlements "$app_entitlements" "$bundle"
  codesign --verify --strict "$bundle"
  codesign --verify --strict "$bundle/Contents/PlugIns/DshBarWidget.appex"
  codesign --verify --strict "$bundle/Contents/Helpers/dshbar-status-writer"
  codesign --verify --strict "$bundle/Contents/Helpers/dshbar"
  for binary in "$bundle/Contents/MacOS/DshBar" "$bundle/Contents/Helpers/dshbar-status-writer" "$bundle/Contents/Helpers/dshbar" "$bundle/Contents/PlugIns/DshBarWidget.appex/Contents/MacOS/DshBarWidget"; do
    [[ $(lipo -archs "$binary") == *arm64* ]] || {
      printf 'Release binary is not arm64: %s\n' "$binary" >&2
      exit 1
    }
  done

  stage="$app_dir/.build/release/DshBar-$release_version"
  rm -rf "$stage"
  mkdir -p "$stage"
  cp -R "$bundle" "$stage/DshBar.app"
  install -m 644 "$app_dir/INSTALL.txt" "$stage/INSTALL.txt"
  install -m 644 "$app_dir/LICENSE" "$stage/LICENSE"
  install -m 755 "$app_dir/scripts/install-harness-plugin.sh" "$stage/install-harness-plugin.sh"
  install -m 755 "$app_dir/scripts/install-claude-code-hooks.sh" "$stage/install-claude-code-hooks.sh"
  install -m 755 "$app_dir/scripts/install-codex-hooks.sh" "$stage/install-codex-hooks.sh"
  install -m 755 "$app_dir/scripts/install-cli.sh" "$stage/install-cli.sh"

  zip="$app_dir/DshBar-$release_version-arm64.zip"
  checksum="$zip.sha256"
  rm -f "$zip" "$checksum"
  (cd "$stage" && ditto -c -k --norsrc . "$zip")
  (cd "$app_dir" && shasum -a 256 "$(basename -- "$zip")" > "$(basename -- "$checksum")")

  # Extract and verify the archive a user downloads, not just the staging tree.
  verify="$app_dir/.build/release/verify-$release_version"
  rm -rf "$verify"
  mkdir -p "$verify"
  ditto -x -k "$zip" "$verify"
  for required in \
    DshBar.app/Contents/MacOS/DshBar \
    DshBar.app/Contents/Helpers/dshbar-status-writer \
    DshBar.app/Contents/Helpers/dshbar \
    DshBar.app/Contents/Resources/Ripple.icns \
    DshBar.app/Contents/Resources/RippleTemplate.svg \
    DshBar.app/Contents/Resources/harness-plugin/package.json \
    DshBar.app/Contents/Resources/harness-plugin/src/index.js \
    DshBar.app/Contents/Resources/install-harness-plugin.sh \
    DshBar.app/Contents/Resources/install-claude-code-hooks.sh \
    DshBar.app/Contents/Resources/install-codex-hooks.sh \
    DshBar.app/Contents/Resources/install-cli.sh \
    DshBar.app/Contents/Resources/INSTALL.txt \
    DshBar.app/Contents/PlugIns/DshBarWidget.appex/Contents/MacOS/DshBarWidget \
    DshBar.app/Contents/PlugIns/DshBarWidget.appex/Contents/Info.plist \
    INSTALL.txt \
    LICENSE \
    DshBar.app/Contents/Resources/LICENSE \
    DshBar.app/Contents/Resources/harness-plugin/LICENSE \
    install-harness-plugin.sh \
    install-claude-code-hooks.sh \
    install-codex-hooks.sh \
    install-cli.sh; do
    [[ -e "$verify/$required" ]] || { printf 'Archive is missing %s\n' "$required" >&2; exit 1; }
  done
  [[ -x "$verify/DshBar.app/Contents/MacOS/DshBar" ]]
  [[ -x "$verify/DshBar.app/Contents/Helpers/dshbar-status-writer" ]]
  [[ -x "$verify/DshBar.app/Contents/Helpers/dshbar" ]]
  [[ -x "$verify/DshBar.app/Contents/PlugIns/DshBarWidget.appex/Contents/MacOS/DshBarWidget" ]]
  [[ -x "$verify/DshBar.app/Contents/Resources/install-harness-plugin.sh" ]]
  [[ -x "$verify/DshBar.app/Contents/Resources/install-claude-code-hooks.sh" ]]
  [[ -x "$verify/DshBar.app/Contents/Resources/install-codex-hooks.sh" ]]
  [[ -x "$verify/DshBar.app/Contents/Resources/install-cli.sh" ]]
  [[ -x "$verify/install-harness-plugin.sh" ]]
  [[ -x "$verify/install-claude-code-hooks.sh" ]]
  [[ -x "$verify/install-codex-hooks.sh" ]]
  [[ -x "$verify/install-cli.sh" ]]
  cmp -s "$verify/install-harness-plugin.sh" "$app_dir/scripts/install-harness-plugin.sh"
  cmp -s "$verify/DshBar.app/Contents/Resources/install-harness-plugin.sh" "$app_dir/scripts/install-harness-plugin.sh"
  cmp -s "$verify/install-claude-code-hooks.sh" "$app_dir/scripts/install-claude-code-hooks.sh"
  cmp -s "$verify/DshBar.app/Contents/Resources/install-claude-code-hooks.sh" "$app_dir/scripts/install-claude-code-hooks.sh"
  cmp -s "$verify/install-codex-hooks.sh" "$app_dir/scripts/install-codex-hooks.sh"
  cmp -s "$verify/DshBar.app/Contents/Resources/install-codex-hooks.sh" "$app_dir/scripts/install-codex-hooks.sh"
  cmp -s "$verify/install-cli.sh" "$app_dir/scripts/install-cli.sh"
  cmp -s "$verify/DshBar.app/Contents/Resources/install-cli.sh" "$app_dir/scripts/install-cli.sh"
  cmp -s "$verify/INSTALL.txt" "$app_dir/INSTALL.txt"
  cmp -s "$verify/DshBar.app/Contents/Resources/INSTALL.txt" "$app_dir/INSTALL.txt"
  [[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$verify/DshBar.app/Contents/Info.plist") == "$release_version" ]]
  [[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$verify/DshBar.app/Contents/PlugIns/DshBarWidget.appex/Contents/Info.plist") == "$release_version" ]]
  [[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$verify/DshBar.app/Contents/Info.plist") == "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$verify/DshBar.app/Contents/PlugIns/DshBarWidget.appex/Contents/Info.plist")" ]]
  [[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$verify/DshBar.app/Contents/PlugIns/DshBarWidget.appex/Contents/Info.plist") == dev.dshline.dshbar.widget ]]
  [[ $(/usr/libexec/PlistBuddy -c 'Print :LSUIElement' "$verify/DshBar.app/Contents/Info.plist") == true ]]
  codesign --verify --strict "$verify/DshBar.app"
  codesign --verify --strict "$verify/DshBar.app/Contents/PlugIns/DshBarWidget.appex"
  codesign --verify --strict "$verify/DshBar.app/Contents/Helpers/dshbar-status-writer"
  codesign --verify --strict "$verify/DshBar.app/Contents/Helpers/dshbar"
  for marker in 'DSHLINE_STATUS_EXPORT=1' 'install-harness-plugin.sh --uninstall' \
    '0.3.0-rc.4' '0.3.0-rc.5' '0.4.0-alpha.1' 'cordis.patch.yml' 'pnpm'; do
    grep -Fq -- "$marker" "$verify/INSTALL.txt" || {
      printf 'INSTALL.txt is missing: %s\n' "$marker" >&2
      exit 1
    }
  done
  (cd "$app_dir" && shasum -a 256 -c "$(basename -- "$checksum")")
  printf 'Wrote %s\n' "$zip"
  printf 'Wrote %s\n' "$checksum"
fi

if [[ $mode == demo ]]; then
  exec "$bundle/Contents/MacOS/DshBar" --demo
fi
