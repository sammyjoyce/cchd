#!/usr/bin/env bash
# Packs the binaries in dist/ into the archives that `install` downloads, and signs them.
# Needs minisign, MINISIGN_SECRET_KEY (the content of the key file) and MINISIGN_PASSWORD.
set -euo pipefail

cd "$(dirname "$0")/../../.."
# Every release is signed with this key. PUBLIC_KEY_FILE is for trying the script with another one.
public_key=$(realpath "${PUBLIC_KEY_FILE:-.github/cchd-minisign.pub}")

cd dist

pack() { # name of the binary, platform in the archive's name
    # Artifacts lose the executable bit.
    chmod 755 "$1"
    mkdir "pack-$2"
    mv "$1" "pack-$2/cchd"
    tar -czf "cchd-$2.tar.gz" -C "pack-$2" cchd
    rm -r "pack-$2"
}
pack cchd-linux-amd64 linux-x64
pack cchd-darwin-arm64 darwin-arm64
sha256sum ./*.tar.gz | sed 's| \./| |' > checksums.txt

secret_key=$(mktemp)
trap 'rm -f "$secret_key"' EXIT
printf '%s\n' "$MINISIGN_SECRET_KEY" > "$secret_key"
for file in *.tar.gz checksums.txt; do
    printf '%s\n' "$MINISIGN_PASSWORD" | minisign -S -s "$secret_key" -m "$file" > /dev/null
    # Fails if the secret key isn't the one that belongs to the published public key.
    minisign -V -p "$public_key" -m "$file"
done
cp "$public_key" minisign.pub
