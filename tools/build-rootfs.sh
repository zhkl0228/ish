#!/bin/bash
# Build the arm64 guest's root filesystem: Alpine's aarch64 minirootfs, brought
# up to date, with the packages the app preinstalls. The result is the tarball
# the app imports on first launch (root.tar.gz in the app bundle).
#
# Only everyday tools are preinstalled, to keep the root small. The development
# tools (Python, Node.js and Claude Code, Go, Java, C/C++, clang, databases)
# are installed when wanted with ish-install, which the app puts in the root
# (app/RootfsPatch.bundle/files/usr/local/bin/ish-install).
#
# usage: tools/build-rootfs.sh <meson build dir> <out.tar.gz>
#
# The ARM64 app targets copy deps/rootfs/arm64-root.tar.gz (ROOTFS_FILE in
# app/GuestARM64.xcconfig), so the usual run is
#   tools/build-rootfs.sh build-arm64 deps/rootfs/arm64-root.tar.gz
#
# The build dir is any build of ish (meson setup)
# with ish, tools/fakefsify and tools/unfakefsify built:
#   ninja -C <build dir> ish tools/fakefsify tools/unfakefsify
# Packages are installed by running apk inside iSH, so this needs network
# access. It runs wherever that build runs (macOS, aarch64 Linux).
set -euo pipefail

ALPINE_BRANCH=v3.24
ALPINE_RELEASE=3.24.4
PACKAGES=(
    curl wget git vim jq xz openssh iputils bind-tools iproute2 net-tools procps-ng
    # telnet: busybox-extras has one too, but only as `busybox-extras telnet`
    inetutils-telnet
    # user accounting (w, who, last): its daemons, which ish-sysinit starts
    utmps
    # zsh is root's login shell. Bash is also used by scripts and AOT workloads.
    bash zsh zsh-autosuggestions
    # captures what iSH's processes send and receive (tcpdump -i any), which
    # the app makes up from their socket calls (kernel/netcap.c)
    tcpdump
    # The GNU tools in place of busybox's applets of them: the options that
    # scripts and AI agents' commands take for granted (ls --time-style,
    # grep -P, find -printf, date -d, stat -c, sort -V, sed's and tar's own),
    # where busybox's said "unrecognized option" (2026-11-29). coreutils is one
    # binary (/bin/coreutils) the commands link to; busybox stays /bin/sh
    # (ash) and the applets none of these have.
    coreutils findutils grep sed gawk diffutils less tar file
    # and of the everyday applets left (2026-11-29): Alpine keeps coreutils'
    # env, sha512sum and fmt out of the one binary, in packages of their own
    # (env's -S, which shebangs take, busybox's has not); util-linux's
    # hexdump and flock, in packages of their own too (not util-linux-misc,
    # whose dmesg, mount and the rest would take busybox's working ones' place).
    # busybox's gzip stays: its workload records it with tar's z (the busybox
    # image), and GNU's gunzip and zcat are scripts, a shell more each time.
    coreutils-env coreutils-sha512sum coreutils-fmt which psmisc netcat-openbsd
    hexdump flock bzip2 tree bc lsof
)

[ $# -eq 2 ] || { sed -n '2,16p' "$0"; exit 2; }
build=$(cd "$1" && pwd)
out=$2
mkdir -p "$(dirname "$out")"
for tool in ish tools/fakefsify tools/unfakefsify; do
    [ -x "$build/$tool" ] || { echo "missing $build/$tool; build it first (see usage)" >&2; exit 1; }
done

work=$(mktemp -d -t ish-rootfs.XXXXXX)
trap 'rm -rf "$work"' EXIT
name=alpine-minirootfs-$ALPINE_RELEASE-aarch64.tar.gz
url=https://dl-cdn.alpinelinux.org/alpine/$ALPINE_BRANCH/releases/aarch64/$name

echo "downloading $name"
curl -fsSL -o "$work/$name" "$url"
curl -fsSL -o "$work/$name.sha256" "$url.sha256"
(cd "$work" && shasum -a 256 -c "$name.sha256")

"$build/tools/fakefsify" "$work/$name" "$work/fs"
guest() { "$build/ish" -f "$work/fs" "$@" < /dev/null; }

# apk needs DNS. The app writes its own /etc/resolv.conf at runtime, so the
# build host's is removed again below; the minirootfs ships none.
grep '^nameserver' /etc/resolv.conf | "$build/ish" -f "$work/fs" /bin/sh -c 'cat > /etc/resolv.conf'
guest /sbin/apk upgrade --no-cache
guest /sbin/apk add --no-cache "${PACKAGES[@]}"
# root logs in to zsh: the app's launch command, login -f root, runs root's
# shell. /bin/sh (busybox ash) stays the scripts'.
guest /bin/sed -i 's|^\(root:.*:\)/bin/sh$|\1/bin/zsh|' /etc/passwd
guest /bin/grep -q '^root:.*:/bin/zsh$' /etc/passwd
# vi is vim's, which has no vi of its own; busybox's link was to its applet
# (busybox's post-upgrade, `busybox --install -s`, links only the names there
# are none of)
guest /bin/ln -sf vim /usr/bin/vi
guest /bin/sh -c '[ "$(readlink /usr/bin/vi)" = vim ]'
guest /bin/rm /etc/resolv.conf
# A fakefs keeps regular files' contents under data/, so the package database
# can be read from here.
awk '/^P:/ { name = substr($0, 3) } /^V:/ { print name "-" substr($0, 3) }' \
    "$work/fs/data/lib/apk/db/installed" | sort > "$work/packages.txt"

"$build/tools/unfakefsify" "$work/fs" "$out"
echo "wrote $out ($(du -h "$out" | cut -f1)), $(wc -l < "$work/packages.txt") packages:"
grep -E "^($(IFS='|'; echo "${PACKAGES[*]}"))-[0-9]" "$work/packages.txt" | sed 's/^/  /'
