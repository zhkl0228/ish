#!/bin/sh
# Run on macOS with Xcode and Homebrew libarchive.
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
archive=$(brew --prefix libarchive)
clang -fobjc-arc -I. -I"$archive/include" -L"$archive/lib" \
    app/Roots.m app/NSObject+SaneKVO.m tools/fakefs.c util/fchdir.c \
    tests/root-backup/Backup.m -framework Foundation -lsqlite3 -larchive -o "$work/test"
cd "$work"
mkdir -p old/root/.cache old/home/user old/bin old/etc old/usr/local old/opt old/var old/tmp
echo personal > old/root/.cache/file
chmod 600 old/root/.cache/file
ln old/root/.cache/file old/root/link
echo user > old/home/user/file
echo installed > old/opt/package
echo installed > old/usr/local/program
echo old > old/bin/system
echo hidden > old/.hidden
COPYFILE_DISABLE=1 tar -C old -czf old.tar.gz .
mkdir -p new/root new/home new/bin new/usr new/etc
echo new > new/bin/system
COPYFILE_DISABLE=1 tar -C new -czf root.tar.gz .
echo current > root.version
./test
