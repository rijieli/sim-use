#!/bin/bash
# Build, sign, notarize, and upload macOS release binaries for sim-use.
# Requires macOS, Xcode/Swift, gh, asc (profile sm), jq, and a Developer ID Application certificate.
#
#   ./scripts/release.sh v0.1.0
set -euo pipefail

TAG=${1:?usage: scripts/release.sh <vMAJOR.MINOR.PATCH>}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
RELEASE_REPO=rijieli/sim-use
ASC_PROFILE=${ASC_PROFILE:-sm}
export ASC_PROFILE
cd "$ROOT"

for cmd in swift git gh asc jq codesign security ditto shasum tar; do
  command -v "$cmd" >/dev/null || { echo "Missing command: $cmd" >&2; exit 1; }
done
gh auth status >/dev/null

if [ -z "${SIGNING_IDENTITY:-}" ]; then
  IDENTITIES=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p')
  [ "$(printf '%s\n' "$IDENTITIES" | grep -c 'Developer ID Application:' || true)" -eq 1 ] || {
    echo 'Set SIGNING_IDENTITY to your Developer ID Application certificate.' >&2; exit 1; }
  SIGNING_IDENTITY=$IDENTITIES
fi

AUTH_STATUS=$(asc auth status --output json)
STORED_IN=$(printf '%s' "$AUTH_STATUS" | jq -er --arg p "$ASC_PROFILE" '.credentials[] | select(.name == $p) | .storedIn') || {
  echo "Missing asc profile: $ASC_PROFILE" >&2; exit 1; }
if [ "$STORED_IN" != keychain ]; then export ASC_BYPASS_KEYCHAIN=1; fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/dist" "$WORK/notary/arm64" "$WORK/notary/x86_64"
swift package clean

for arch in arm64 x86_64; do
  swift build -c release --arch "$arch"
  bin_path=$(swift build -c release --arch "$arch" --show-bin-path)/sim-use
  dist_arch=$arch
  [ "$arch" = x86_64 ] && dist_arch=amd64
  name="sim-use_${TAG}_darwin_${dist_arch}"
  mkdir -p "$WORK/$name"
  cp "$bin_path" "$WORK/$name/sim-use"
  cp README.md "$WORK/$name/"
  codesign --force --sign "$SIGNING_IDENTITY" --options runtime --timestamp "$WORK/$name/sim-use"
  codesign --verify --strict --verbose=2 "$WORK/$name/sim-use"
  cp "$WORK/$name/sim-use" "$WORK/notary/$arch/sim-use"
done

ditto -c -k --keepParent "$WORK/notary" "$WORK/notary.zip"
asc notarization submit --file "$WORK/notary.zip" --wait

for dist_arch in arm64 amd64; do
  name="sim-use_${TAG}_darwin_${dist_arch}"
  tar -C "$WORK" -czf "$WORK/dist/$name.tar.gz" "$name"
done
(cd "$WORK/dist" && shasum -a 256 *.tar.gz > checksums.txt)

if gh release view "$TAG" --repo "$RELEASE_REPO" >/dev/null 2>&1; then
  gh release upload "$TAG" "$WORK"/dist/* --repo "$RELEASE_REPO" --clobber
else
  git tag -f "$TAG"
  git push origin "$TAG"
  gh release create "$TAG" "$WORK"/dist/* --repo "$RELEASE_REPO" --verify-tag --title "$TAG" \
    --notes "Source commit: $(git rev-parse HEAD)"
fi
echo "Uploaded notarized binaries for $TAG to https://github.com/$RELEASE_REPO/releases/tag/$TAG"
