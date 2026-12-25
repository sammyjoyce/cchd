#!/usr/bin/env bash
# Builds the release binaries for BUILD_TARGETS into dist/. Each platform builds its own.
set -euo pipefail

TARGETS="${BUILD_TARGETS:-$1}"

mkdir -p dist

for target in $TARGETS; do
    echo "Building $target..."

    # A build without -Dtarget is tuned to this machine's CPU, and takes its glibc and its loader. It
    # may not start anywhere else. With -Dtarget, Zig doesn't look for libcurl in the system's
    # folders, so give it a folder that has nothing else in it.
    deps=$(mktemp -d)
    mkdir "$deps/bin" "$deps/include" "$deps/lib"
    case $target in
        x86_64-linux-gnu | aarch64-linux-gnu)
            os_version=2.31 # glibc
            ln -s "$(pkg-config --variable=includedir libcurl)/curl" "$deps/include/curl"
            ln -s "$(pkg-config --variable=libdir libcurl)/libcurl.so" "$deps/lib/libcurl.so"
            ;;
        x86_64-macos | aarch64-macos)
            os_version=13.0
            # Link the libcurl that macOS ships, not Homebrew's. Newer SDKs list only arm64e for it,
            # but the library in macOS also has arm64.
            sdk=$(xcrun --show-sdk-path)
            ln -s "$sdk/usr/include/curl" "$deps/include/curl"
            cp "$sdk/usr/lib/libcurl.4.tbd" "$deps/lib/libcurl.tbd"
            if ! grep -q 'arm64-macos' "$deps/lib/libcurl.tbd"; then
                sed 's/arm64e-macos/arm64-macos, arm64e-macos/' "$sdk/usr/lib/libcurl.4.tbd" > "$deps/lib/libcurl.tbd"
            fi
            # Zig 0.15.2 can't link anything against those SDKs, not even its own build program.
            # When xcode-select fails, it uses the system files that come with Zig instead.
            printf '#!/bin/sh\nexit 1\n' > "$deps/bin/xcode-select"
            chmod +x "$deps/bin/xcode-select"
            ;;
        *)
            echo "Unknown target: $target"
            exit 1
            ;;
    esac
    PATH="$deps/bin:$PATH" PKG_CONFIG=false \
        zig build -Doptimize=ReleaseSafe "-Dtarget=$target.$os_version" --search-prefix "$deps"
    rm -r "$deps"

    case $target in
        x86_64-linux-gnu) name=linux-amd64 ;;
        aarch64-linux-gnu) name=linux-arm64 ;;
        x86_64-macos) name=darwin-amd64 ;;
        aarch64-macos) name=darwin-arm64 ;;
    esac
    cp ./zig-out/bin/cchd "dist/cchd-$name"
done

echo "Build complete!"
