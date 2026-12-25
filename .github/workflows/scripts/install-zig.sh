#!/usr/bin/env bash
# Puts the Zig version that builds cchd into PATH for the next steps.
set -euo pipefail

version=0.15.2
case "$(uname -s)-$(uname -m)" in
    Linux-x86_64)
        name=zig-x86_64-linux-$version
        sha256=02aa270f183da276e5b5920b1dac44a63f1a49e55050ebde3aecc9eb82f93239
        check=(sha256sum -c -)
        ;;
    Darwin-arm64)
        name=zig-aarch64-macos-$version
        sha256=3cc2bab367e185cdfb27501c4b30b1b0653c28d9f73df8dc91488e66ece5fa6b
        check=(shasum -a 256 -c -)
        ;;
    *)
        echo "No pinned Zig for $(uname -s)-$(uname -m)"
        exit 1
        ;;
esac

cd "$RUNNER_TEMP"
curl -fsSL --retry 3 -O "https://ziglang.org/download/$version/$name.tar.xz"
echo "$sha256  $name.tar.xz" | "${check[@]}"
tar -xf "$name.tar.xz"
echo "$PWD/$name" >> "$GITHUB_PATH"
