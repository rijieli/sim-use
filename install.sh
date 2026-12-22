#!/bin/bash
set -euo pipefail

REPO="rijieli/sim-use"
[ "$(uname -s)" = "Darwin" ] || { echo "sim-use only supports macOS." >&2; exit 1; }

ARCH=$(uname -m)
case "$ARCH" in
  arm64)  ARCH=arm64 ;;
  x86_64) ARCH=amd64 ;;
  *) echo "Unsupported architecture: $ARCH" >&2; exit 1 ;;
esac

TAG=${VERSION:-$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest" | sed -n 's|.*/tag/\([^/?#]*\).*|\1|p')}
[ -n "$TAG" ] || { echo "Failed to resolve latest release tag." >&2; exit 1; }

NAME="sim-use_${TAG}_darwin_${ARCH}"
BASE="https://github.com/$REPO/releases/download/$TAG"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

curl -fsSL "$BASE/$NAME.tar.gz" -o "$WORK/$NAME.tar.gz"
curl -fsSL "$BASE/checksums.txt" -o "$WORK/checksums.txt"
(cd "$WORK" && grep "  $NAME.tar.gz$" checksums.txt | shasum -a 256 -c - >/dev/null)
tar -C "$WORK" -xzf "$WORK/$NAME.tar.gz"

if [ -n "${INSTALL_DIR:-}" ]; then
  DIR="$INSTALL_DIR"
elif [ -w /usr/local/bin ]; then
  DIR=/usr/local/bin
else
  DIR="$HOME/.local/bin"
fi

mkdir -p "$DIR"
install -m 755 "$WORK/$NAME/sim-use" "$DIR/sim-use"
echo "Installed sim-use $TAG to $DIR/sim-use"
case ":$PATH:" in
  *":$DIR:"*) ;;
  *) echo "Add $DIR to your PATH: export PATH=\"$DIR:\$PATH\"" ;;
esac
