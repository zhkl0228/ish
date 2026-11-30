#!/bin/bash
# Builds idevice's C library (its FFI) for iOS, which the app links: for its
# on-device pairing (app/OnDevicePairing.m): iOS 27 pairs a device with a host
# it finds advertised on the network, iSH, and the pairing file that comes of
# it is the built-in JIT's (BuiltinJIT.m); and for the installs a program asks
# of it (app/AppInstaller.m, /proc/ish/install: ipa-install's), an app's upload
# (AFC) and install (installation_proxy) through the RemotePairing tunnel to the
# device's services (RSD over the tunnel's TCP stack), done natively; and for
# the device's crash reports, system log and screen a program reads, through
# the same tunnel (app/DeviceServices.m, /proc/ish/crashlogs, syslog, screen).
#
# idevice from deps/idevice, zhkl0228's fork (MIT), its stikjit branch, the JIT
# helper's (app/StikJIT/build.sh), built in its own workspace: its jktcp (a
# sliding window) and its aes_armv8 (ARMv8's AES instructions for TLS-PSK) are
# what make the tunnel fast. With rustcrypto (pure Rust: no cmake, no bindgen).
#
# usage: app/idevice/build.sh   (on a Mac with Xcode and rustup, the target:
#                                 rustup target add aarch64-apple-ios)
#   IDEVICE_SRC=<checkout>: built from that instead, as its working tree is
#
# Writes build/idevice/libidevice_ffi.a and idevice.h, where the app's build
# finds them (AppARM64.xcconfig), and does nothing when those were built from
# the same tree by this script.
set -euo pipefail
cd "$(dirname "$0")/../.."

idevice="${IDEVICE_SRC:-deps/idevice}"
TARGET=aarch64-apple-ios
# remote_pairing: pairable_host_*, rp_pairing_file_*; tunnel_tcp_stack:
# tunnel_create_rppairing; rsd, afc, installation_proxy: the install's;
# crashreportcopymobile, syslog_relay, dvt (instruments): the device's crash reports,
# its system log and its screen, for programs (app/DeviceServices.m); device_info,
# sysmontap: instruments' processes, their CPU and memory (ish-top)
FEATURES=remote_pairing,rustcrypto,rsd,tunnel_tcp_stack,afc,installation_proxy,crashreportcopymobile,syslog_relay,dvt,device_info,sysmontap

# A checkout's commit and what its working tree changed of it, untracked
# files included (app/StikJIT/build.sh's)
tree_state() {
    git -C "$1" rev-parse HEAD
    git -C "$1" diff HEAD
    git -C "$1" ls-files --others --exclude-standard -z | (cd "$1" && xargs -0 cat)
}
git -C "$idevice" rev-parse HEAD > /dev/null ||
    { echo "app/idevice/build.sh: $idevice is no checkout (git submodule update --init)" >&2; exit 1; }

out=build/idevice
stamp="idevice $(git -C "$idevice" rev-parse --short HEAD) \
$({ tree_state "$idevice"; cat app/idevice/build.sh; } | shasum -a 256 | cut -c1-16)"
if [ -f "$out/libidevice_ffi.a" ] && [ "$(cat "$out/stamp" 2>/dev/null)" = "$stamp" ]; then
    echo "libidevice_ffi.a: built from $stamp already"
    exit 0
fi
command -v cargo > /dev/null || { echo "app/idevice/build.sh: no cargo (rustup)" >&2; exit 1; }
rustc --print target-list | grep -qx "$TARGET" ||
    { echo "app/idevice/build.sh: rustc has no $TARGET (rustup target add $TARGET)" >&2; exit 1; }

# The app's deployment target, for objects the app's link takes as its own;
# no LTO, which leaves LLVM bitcode in the archive that Xcode's linker does
# not read (tctiSH's experience). Its lints capped, as cargo caps a registry
# dependency's: with a few of its features, code the others use is unused
# here (an import, a function), which it warned of. RUSTFLAGS takes the place
# of the workspace's own (.cargo/config.toml), so its aes_armv8 is given here
# too. In a target directory of its own, as app/StikJIT/build.sh's features
# are others.
cargo_target="$(pwd)/$out-cargo"
(cd "$idevice/ffi" &&
    IPHONEOS_DEPLOYMENT_TARGET=18.0 CARGO_PROFILE_RELEASE_LTO=false CARGO_TARGET_DIR="$cargo_target" \
    RUSTFLAGS="--cap-lints allow --cfg aes_armv8" \
    cargo build --locked --release --target "$TARGET" --no-default-features --features "$FEATURES")

library="$cargo_target/$TARGET/release/libidevice_ffi.a"
symbols=$(nm -g "$library" 2> /dev/null || true)
for symbol in _pairable_host_prepare _pairable_host_accept_fd _pairable_host_free _rp_pairing_file_to_bytes \
        _rp_pairing_file_read _tunnel_create_rppairing _afc_client_connect_rsd _afc_file_write \
        _installation_proxy_connect_rsd _installation_proxy_upgrade_with_callback; do
    grep -q " T $symbol\$" <<< "$symbols" ||
        { echo "app/idevice/build.sh: $library exports no $symbol" >&2; exit 1; }
done
rm -rf "$out"
mkdir -p "$out"
cp "$library" "$out/libidevice_ffi.a"
# libplist's libplist_version() is declared with no prototype, which the
# app's -Wstrict-prototypes warned of in OnDevicePairing.m: (void), as it is
sed 's/^    PLIST_API const char\* libplist_version();$/    PLIST_API const char* libplist_version(void);/' \
    "$idevice/ffi/idevice.h" > "$out/idevice.h"
grep -q "^    PLIST_API const char\* libplist_version(void);$" "$out/idevice.h" ||
    { echo "app/idevice/build.sh: idevice.h declares no libplist_version() to give a prototype" >&2; exit 1; }
echo "$stamp" > "$out/stamp"
echo "libidevice_ffi.a: built from $stamp ($(du -h "$out/libidevice_ffi.a" | cut -f1))"
