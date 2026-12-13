#!/bin/sh
# Run inside an Alpine ARM64 guest with GNU time and the build toolchains.
set -eu
here=$(CDPATH='' cd "$(dirname "$0")" && pwd)
root=${SWIPTERM_BENCH_DIR:-/opt/swipterm-bench}
mkdir -p "$root/input" "$root/cache"
root=$(cd "$root" && pwd)
export LC_ALL=C GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GOMODCACHE="$root/cache/go" CARGO_HOME="$root/cache/cargo" GOTOOLCHAIN=local
if [ "${1:-}" = fetch ]; then
    cd "$root/input"
    while read -r name sha url; do
        if [ ! -f "$name" ]; then
            curl -fLsS --retry 2 "$url" -o "$name.part"
            printf '%s  %s\n' "$sha" "$name.part" | sha256sum -c -
            mv "$name.part" "$name"
        else
            printf '%s  %s\n' "$sha" "$name" | sha256sum -c -
        fi
    done < "$here/sources.tsv"
    exit
fi

work=$(mktemp -d "$root/run.XXXXXX")
trap 'rm -rf "$work"' EXIT
cd "$work"
export GOCACHE="$work/gocache" CARGO_TARGET_DIR="$work/target"
if [ "${1:-}" = prefetch ]; then
    tar -xf "$root/input/sing-box-1.14.4.tar.gz"
    (cd sing-box-1.14.4 && go list -mod=readonly -deps ./cmd/sing-box >/dev/null)
    tar -xf "$root/input/ripgrep-14.1.1.tar.gz"
    (cd ripgrep-14.1.1 && cargo fetch --locked --target aarch64-unknown-linux-musl)
    exit
fi

timed() {
    /usr/bin/time -f '%e' -o "$work/seconds" "$@"
}
export GOPROXY=off CARGO_NET_OFFLINE=true
case "${1:-}" in
    lua)
        tar -xf "$root/input/lua-5.4.9.tar.gz"
        cd lua-5.4.9
        timed make -j6
        src/lua -e 'assert(_VERSION == "Lua 5.4" and 2+2 == 4)'
        ;;
    git)
        mkdir project
        cd project
        git init -q --object-format=sha1
        timed sh -ec 'tar -xf "$1" --strip-components=1 && git add .' sh "$root/input/git-2.52.0.tar.gz"
        # The official release staged on a native Linux case-sensitive filesystem.
        test "$(git write-tree)" = c220ec1aa0803e1dd9db8eae8476ba64bba431d8
        ;;
    ninja)
        tar -xf "$root/input/ninja-1.12.1.tar.gz"
        cd ninja-1.12.1
        timed sh -ec 'cmake -S . -B build -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF && cmake --build build -j6'
        test "$(build/ninja --version)" = 1.12.1
        ;;
    sing-box)
        tar -xf "$root/input/sing-box-1.14.4.tar.gz"
        cd sing-box-1.14.4
        timed go build -p 6 -mod=readonly -o sing-box ./cmd/sing-box
        ./sing-box version
        ;;
    ripgrep)
        tar -xf "$root/input/ripgrep-14.1.1.tar.gz"
        cd ripgrep-14.1.1
        timed cargo build --release -j6 --locked
        "$CARGO_TARGET_DIR/release/rg" --version > "$work/version"
        grep -Fx 'ripgrep 14.1.1' "$work/version"
        ;;
    *)
        echo "Usage: $0 fetch|prefetch|lua|git|ninja|sing-box|ripgrep" >&2
        exit 2
        ;;
esac
printf 'RESULT %s %s\n' "$1" "$(cat "$work/seconds")"
