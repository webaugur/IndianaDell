#!/usr/bin/env bash
# Download the pinned Ubuntu live-server ISO and verify it against SHA256SUMS
# (and the SHA256SUMS signature when the Ubuntu archive keyring is available).
set -euo pipefail
cd "$(dirname "$0")/.."
source versions.env
mkdir -p cache; cd cache
curl -fsSLO "$UBUNTU_URL/SHA256SUMS"; curl -fsSLO "$UBUNTU_URL/SHA256SUMS.gpg"
KR=/usr/share/keyrings/ubuntu-archive-keyring.gpg
if command -v gpgv >/dev/null && [[ -f $KR ]]; then
  gpgv --keyring "$KR" SHA256SUMS.gpg SHA256SUMS && echo "[iso] SHA256SUMS signature OK"
else echo "[iso] WARNING: gpgv/keyring missing, signature not checked"; fi
if ! grep " \*$UBUNTU_ISO\$" SHA256SUMS | sha256sum -c --quiet - 2>/dev/null; then
  curl -fL --retry 5 -C - -O "$UBUNTU_URL/$UBUNTU_ISO"
  grep " \*$UBUNTU_ISO\$" SHA256SUMS | sha256sum -c -
else echo "[iso] $UBUNTU_ISO verified"; fi
