#!/bin/sh
# Exercise the bundled commands in a disposable guest, never the caller's homes.
set -eu
cd "$(dirname "$0")/../.."
jit=${AOT_JIT_BUILD:-build-arm64-jit}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
guest() { "$jit/ish" -f "$work/root" /bin/sh -eu "$@"; }
"$jit/tools/fakefsify" deps/rootfs/arm64-root.tar.gz "$work/root"
guest -c 'mkdir -p /usr/local/bin; cat > /usr/local/bin/ish-backup; chmod 755 /usr/local/bin/ish-backup' \
    < app/RootfsPatch.bundle/files/usr/local/bin/ish-backup
guest -c 'mkdir -p /usr/libexec; cat > /usr/libexec/ish-backup-git; chmod 755 /usr/libexec/ish-backup-git' \
    < app/RootfsPatch.bundle/files/usr/libexec/ish-backup-git
guest -s <<'GUEST'
mkdir -p /root/zword/samples /root/Documents /root/.config /home/user/tmp /opt/example
mkdir -p /root/.m2/repository /home/user/.m2/repository /root/project/.m2/repository
truncate -s 1M /root/.m2/repository/skip.jar /home/user/.m2/repository/skip.jar
for user in /root /home/user; do
    mkdir -p "$user/.cache" "$user/.codex/.tmp"
    git -C "$user/.cache" init -q
    git -C "$user/.codex/.tmp" init -q
    truncate -s 1M "$user/.cache/test" "$user/.codex/.tmp/test"
    echo keep > "$user/.codex/config.toml"
    for skip in .gradle/caches .gradle/wrapper/dists .codex/packages/app-server-daemon .codex/plugins/cache; do
        mkdir -p "$user/$skip"
        git -C "$user/$skip" init -q
        truncate -s 1M "$user/$skip/download"
    done
    logdb="$user/.codex/logs_2.sqlite"
    truncate -s 1M "$logdb" "$logdb-wal" "$logdb-shm"
    echo plugin > "$user/.codex/plugins/settings"
    echo history > "$user/.codex/thread_history_1.sqlite"
    echo settings > "$user/.gradle/gradle.properties"
    mkdir -p "$user/archive.ipa"
    echo keep > "$user/archive.ipa/notes"
    truncate -s 1M "$user/skip.ipa" "$user/archive.ipa/An App.IpA"
    echo keep > "$user/keep.ipa.txt"
done
echo config > /root/.m2/settings.xml
echo user-config > /home/user/.m2/settings.xml
echo project > /root/project/.m2/repository/keep.jar
mkdir -p /root/multi/module/target /root/project/target
touch /root/multi/module/pom.xml /root/multi/module/target/build.jar /root/project/target/keep
echo original > /root/zword/samples/sample
echo keep > /root/.config/example
chmod 600 /root/.config/example
ln /root/.config/example /root/link
ln -s /tmp /home/user/symlink
echo user > "/home/user/tmp/a file"
echo skip > /tmp/system
echo skip > /opt/example/tool
echo skip > /root/Documents/shared
file=$(ish-backup 2>/tmp/create.log)
grep -q 'Scanned' /tmp/create.log
grep -Fq 'Estimated input: 64.0 KiB' /tmp/create.log
grep -q 'Backing up  0%' /tmp/create.log
grep -q 'Backing up  100% .*compressed' /tmp/create.log
ish-backup verify "$file" 2>/tmp/verify.log
grep -q 'Verifying  100%' /tmp/verify.log
tar -tzf "$file" > /tmp/list
if grep -E '^(tmp|opt|root/multi/module/target|root/Documents|root/\.m2/repository|home/user/\.m2/repository)(/|$)' /tmp/list; then exit 1; fi
if grep -E '^(root|home/user)/(\.cache|\.codex/\.tmp)(/|$)' /tmp/list; then exit 1; fi
if grep -E '^(root|home/user)/(\.gradle/(caches|wrapper/dists)|\.codex/packages/app-server-daemon)(/|$)' /tmp/list; then exit 1; fi
if grep -E '^(root|home/user)/\.codex/(plugins/cache(/|$)|logs_2\.sqlite(-wal|-shm)?$)' /tmp/list; then exit 1; fi
if grep -i '\.ipa$' /tmp/list; then exit 1; fi
for user in /root /home/user; do
    rm "$user/.codex/plugins/settings" "$user/.codex/thread_history_1.sqlite"
    rm "$user/.gradle/gradle.properties" "$user/archive.ipa/notes" "$user/keep.ipa.txt"
done
rm /root/.codex/config.toml /home/user/.codex/config.toml
rm /root/.m2/settings.xml /home/user/.m2/settings.xml /root/project/.m2/repository/keep.jar
rm /root/zword/samples/sample /root/project/target/keep
echo changed > /root/.config/example
echo later > /root/extra
rm "/home/user/tmp/a file" /home/user/symlink /root/link
head -c -8 "$file" > /tmp/bad.tar.gz
if echo y | ish-backup /tmp/bad.tar.gz; then exit 1; fi
test "$(cat /root/.config/example)" = changed
tar -czf /tmp/other.tar.gz -C / opt
if ish-backup verify /tmp/other.tar.gz; then exit 1; fi
if echo y | ish-backup "$file" "$file"; then exit 1; fi
if echo n | ish-backup "$file"; then exit 1; fi
test "$(cat /root/.config/example)" = changed
mv "$file" "/root/Documents/home backup.tar.gz"
file="/root/Documents/home backup.tar.gz"
echo y | ish-backup "$file" 2>/tmp/restore.log
grep -q 'Verifying  100%' /tmp/restore.log
grep -q 'Restoring  100%' /tmp/restore.log
test "$(cat /root/.config/example)" = keep
test "$(stat -c %a /root/.config/example)" = 600
test /root/link -ef /root/.config/example
test "$(readlink /home/user/symlink)" = /tmp
test "$(cat "/home/user/tmp/a file")" = user
test "$(cat /root/zword/samples/sample)" = original
test "$(cat /root/.codex/config.toml)" = keep
test "$(cat /home/user/.codex/config.toml)" = keep
test "$(cat /root/.m2/settings.xml)" = config
test "$(cat /home/user/.m2/settings.xml)" = user-config
test "$(cat /root/project/.m2/repository/keep.jar)" = project
test "$(cat /root/extra)" = later
test "$(cat /root/Documents/shared)" = skip
test -f /root/project/target/keep
for user in /root /home/user; do
    test "$(cat "$user/.codex/plugins/settings")" = plugin
    test "$(cat "$user/.codex/thread_history_1.sqlite")" = history
    test "$(cat "$user/.gradle/gradle.properties")" = settings
    test "$(cat "$user/archive.ipa/notes")" = keep
    test "$(cat "$user/keep.ipa.txt")" = keep
done
echo "Home backup round trip passed"
GUEST

# Publish only a synthetic repository on loopback for real ls-remote and pull.
mkdir "$work/remote"
git init -q --bare --initial-branch=main "$work/remote/demo.git"
git -C "$work/remote/demo.git" fast-import --quiet <<'FIXTURE'
commit refs/heads/main
committer Fixture <fixture@example.org> 1730000000 +0000
data 5
first
M 100644 inline source
data 5
hello
M 100644 inline pom.xml
data 6
<xml/>
M 100644 inline .gitignore
data 7
secret

FIXTURE
git clone -q --bare "$work/remote/demo.git" "$work/remote/lib.git"
lib=$(git -C "$work/remote/lib.git" rev-parse HEAD)
git -C "$work/remote/demo.git" fast-import --quiet <<FIXTURE
commit refs/heads/main
committer Fixture <fixture@example.org> 1730000000 +0000
data 7
modules
from refs/heads/main^0
M 160000 $lib lib
M 100644 inline .gitmodules
data <<MODULE
[submodule "lib"]
    path = lib
    url = ../lib.git
MODULE

FIXTURE
port=$((20000 + $$ % 30000))
git daemon --reuseaddr --listen=127.0.0.1 --port="$port" --base-path="$work/remote" \
    --export-all "$work/remote" &
daemon=$!
trap 'kill "$daemon" 2>/dev/null || :; rm -rf "$work"' EXIT
for _ in 1 2 3 4 5; do
    if git ls-remote "git://127.0.0.1:$port/demo.git" >/dev/null 2>&1; then break; fi
    sleep 1
done
guest -c "git clone -q git://127.0.0.1:$port/demo.git '/root/git demo'"
guest -s <<'GUEST'
cd '/root/git demo'
git submodule update --init
git config user.name 'Local Setting'
git branch local-only
git branch --unset-upstream
ish-backup >/tmp/no-upstream
git config branch.main.remote origin
git config branch.main.merge refs/heads/other
echo private > secret
echo local > untracked.txt
echo local > lib/untracked.txt
echo changed > lib/source
if ish-backup >/tmp/result 2>/tmp/error; then exit 1; fi
grep -q 'Git backup blocked: /root/git demo' /tmp/error
git -C lib restore source
mkdir target
echo built > target/untracked.jar
file=$(ish-backup)
echo "$file" > /tmp/archive
tar -tzf "$file" > /tmp/list
grep -qx ish-git/1/config /tmp/list
if grep -q '^root/git demo/' /tmp/list; then exit 1; fi
echo changed > source
git add source
mkdir /root/other
git -C /root/other init -q
touch /root/other/untracked
if ish-backup >/tmp/result 2>/tmp/error; then exit 1; fi
grep -q 'Git backup blocked: /root/other' /tmp/error
grep -q 'Git backup blocked: /root/git demo' /tmp/error
test ! -s /tmp/result
mv /root/other /tmp/other
git restore --source=HEAD --staged --worktree source
git switch -q local-only
if ish-backup; then exit 1; fi
git switch -q main
git branch --set-upstream-to=origin/main local-only
git fast-import --quiet <<'FIXTURE'
commit refs/heads/local-only
committer Fixture <fixture@example.org> 1730000001 +0000
data 5
local
from refs/heads/main

FIXTURE
git switch -q local-only
if ish-backup; then exit 1; fi
git switch -q main
ish-backup >/tmp/local-branch-ok
cd /
mv '/root/git demo' /tmp/old
GUEST
git -C "$work/remote/demo.git" fast-import --quiet <<'FIXTURE'
commit refs/heads/main
committer Fixture <fixture@example.org> 1730000002 +0000
data 4
next
from refs/heads/main^0
M 100644 inline source
data 5
later

FIXTURE
guest -s <<'GUEST'
file=$(cat /tmp/archive)
mv /tmp/old '/root/git demo'
git -C '/root/git demo' config branch.main.merge refs/heads/main
ish-backup >/tmp/remote-advanced
mv '/root/git demo' /tmp/old
echo y | ish-backup "$file"
cd '/root/git demo'
test "$(cat source)" = later
test "$(cat lib/source)" = hello
test "$(git config user.name)" = 'Local Setting'
test "$(git branch --show-current)" = main
test ! -f secret
test ! -e untracked.txt
test ! -e lib/untracked.txt
test ! -e target
test -z "$(git status --porcelain)"
echo local > source
if echo y | ish-backup "$file"; then exit 1; fi
test "$(cat source)" = local
echo "Git backup round trip passed"
GUEST
