#!/usr/bin/env bash
# Release build of the desktop .deb. Run it on the OLDEST supported distribution (Debian 12) so the binaries run
# on everything newer: glibc symbols are taken from the build system.
#   ./build.sh            -> target/release/bundle/deb/Phasmoor_<version>_amd64.deb
set -euo pipefail
cd "$(dirname "$0")"

SINGBOX_VERSION=1.14.11
SINGBOX_SHA256=4ee312005becc6cdb9315508f42238d2908eac62cde895d2000aa278ec7feeec   # sing-box-$V-linux-amd64.tar.gz

mkdir -p vendor
if ! [ -x vendor/sing-box ] || ! vendor/sing-box version 2>/dev/null | grep -q "$SINGBOX_VERSION"; then
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  curl -fsSL -o "$tmp/sb.tgz" \
    "https://github.com/SagerNet/sing-box/releases/download/v$SINGBOX_VERSION/sing-box-$SINGBOX_VERSION-linux-amd64.tar.gz"
  echo "$SINGBOX_SHA256  $tmp/sb.tgz" | sha256sum -c --quiet
  tar -xzf "$tmp/sb.tgz" -C "$tmp"
  install -m 0755 "$tmp/sing-box-$SINGBOX_VERSION-linux-amd64/sing-box" vendor/sing-box
fi

cargo test -q -p phasmoor-core
cargo build --release -p phasmoor-helper
(cd desktop && npm ci --no-audit --no-fund && npx tauri build)

deb=$(ls -t target/release/bundle/deb/*.deb | head -1)
echo "built $deb"
for b in target/release/phasmoor-desktop target/release/phasmoor-helper; do
  printf '%s needs glibc %s\n' "$(basename "$b")" "$(objdump -T "$b" | grep -o 'GLIBC_[0-9.]*' | sort -uV | tail -1)"
done
sha256sum "$deb"
