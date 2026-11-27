#!/usr/bin/env bash
# Builds the KernelSU module zip: out/s24plus-wifi7-<version>.zip
set -euo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
M=$ROOT/module

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
if command -v sha256sum >/dev/null; then
  sha() { sha256sum "$1" | cut -d' ' -f1; }
else
  sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
fi

command -v zip >/dev/null || die "zip not found"

# Syntax-check all shell scripts before packaging
sh -n "$ROOT/device/wifi7.sh" "$M/customize.sh" "$M/service.sh" "$M/action.sh" "$M/uninstall.sh"
bash -n "$0"

VER=$(sed -n 's/^version=//p' "$M/module.prop" | head -n 1)
[ -n "$VER" ] || die "no version= in module/module.prop"
[ -f "$M/webroot/index.html" ] || die "module/webroot/index.html missing"

W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

S=$W/stage
mkdir -p "$S"
for f in module.prop customize.sh service.sh action.sh uninstall.sh skip_mount; do
  [ -f "$M/$f" ] || die "module/$f missing"
  cp "$M/$f" "$S/"
done
cp -R "$M/webroot" "$S/webroot"
cp "$ROOT/device/wifi7.sh" "$S/wifi7.sh"

find "$S" \( -name '._*' -o -name .DS_Store -o -name __MACOSX \) -prune -exec rm -rf {} +
find "$S" -type d -exec chmod 755 {} +
find "$S" -type f -exec chmod 644 {} +
for f in customize.sh service.sh action.sh uninstall.sh wifi7.sh; do
  chmod 755 "$S/$f"
done

mkdir -p "$ROOT/out"
Z="$ROOT/out/s24plus-wifi7-$VER.zip"
rm -f "$Z"

(
  cd "$S"
  find . -exec touch -h -t 202601010000 {} +
  find . -mindepth 1 | sed 's|^\./||' | LC_ALL=C sort |
    COPYFILE_DISABLE=1 zip -q -X -9 -@ "$Z"
)

size=$(wc -c < "$Z" | tr -d ' ')
echo "Built $Z"
echo "  size:   $size bytes ($(( (size + 1023) / 1024 )) KB)"
echo "  sha256: $(sha "$Z")"
