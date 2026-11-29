#!/bin/bash
# Builds ipa-install for iSH's guest, aarch64-unknown-linux-musl, on a Mac: a static binary,
# which the app installs in the root as /usr/local/bin/ipa-install (RootfsPatch.bundle, where
# this puts it). rustup's musl target links it (rust-lld, with its own musl);
# Homebrew's clang compiles the C of its crypto libraries (ring, aws-lc) against musl's
# headers, a sysroot of Alpine's musl-dev and linux-headers, which this downloads once.
#
# usage: tools/ipa-install/build.sh   (on a Mac with rustup and Homebrew's llvm)
set -euo pipefail
cd "$(dirname "$0")/../.."

TARGET=aarch64-unknown-linux-musl
# The root's Alpine (tools/build-rootfs.sh)
ALPINE=https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64
LLVM=/opt/homebrew/opt/llvm/bin

out=build/ipa-install
sysroot=$out/sysroot
[ -x "$LLVM/clang" ] || { echo "tools/ipa-install/build.sh: no $LLVM/clang (brew install llvm)" >&2; exit 1; }
command -v cargo > /dev/null || { echo "tools/ipa-install/build.sh: no cargo (rustup)" >&2; exit 1; }
# Only when rustc has not its standard library: one put there by hand (a mirror rustup
# installed from may lack it) rustup would download again
[ -d "$(rustc --print target-libdir --target "$TARGET")" ] || rustup target add "$TARGET"

if [ ! -f "$sysroot/usr/include/stdio.h" ]; then
    rm -rf "$sysroot"
    mkdir -p "$sysroot"
    curl -fsSL -o "$out/APKINDEX.tar.gz" "$ALPINE/APKINDEX.tar.gz"
    for package in musl-dev linux-headers; do
        # The index's paragraph of the package: P: its name, V: its version (all of the
        # index read: tar fails as a pipe it writes to closes)
        version=$(tar -xzOf "$out/APKINDEX.tar.gz" APKINDEX |
            awk -v package="$package" '$0 == "P:" package { found = 1 } found && !done && /^V:/ { print substr($0, 3); done = 1 }')
        [ -n "$version" ] || { echo "tools/ipa-install/build.sh: $ALPINE lists no $package" >&2; exit 1; }
        curl -fsSL -o "$out/$package.apk" "$ALPINE/$package-$version.apk"
        # An .apk is gzipped tars, one after another: its signature, its metadata, its files
        tar -xzf "$out/$package.apk" -C "$sysroot" --exclude '.*' usr
    done
fi
sysroot=$(cd "$sysroot" && pwd)

export CC_aarch64_unknown_linux_musl="$LLVM/clang"
export CFLAGS_aarch64_unknown_linux_musl="--target=$TARGET --sysroot=$sysroot"
export AR_aarch64_unknown_linux_musl="$LLVM/llvm-ar"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER=rust-lld
# aes_armv8: the aes crate (0.8) uses ARMv8's AES instructions, which iSH has (its HWCAP),
# only behind this cfg, which idevice's .cargo/config.toml sets for its own builds alone:
# without it the tunnel's TLS-PSK encrypts every byte in software
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="-C link-self-contained=yes --cfg aes_armv8"
cargo build --manifest-path tools/ipa-install/Cargo.toml --release --target "$TARGET" \
    --target-dir "$out/target"
binary=app/RootfsPatch.bundle/files/usr/local/bin/ipa-install
cp "$out/target/$TARGET/release/ipa-install" "$binary"
echo "ipa-install: built $binary ($(du -h "$binary" | cut -f1))"
