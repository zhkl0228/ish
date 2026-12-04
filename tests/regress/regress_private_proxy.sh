#!/bin/sh
# Use a second BusyBox inode as the agent, including a self-exec. The
# system /bin/sh and its commands must see no agent proxy.
set -eu
testdir=$(mktemp -d)
trap 'rm -rf "$testdir"' EXIT
cp /bin/busybox "$testdir/busybox"
export HTTP_PROXY=http HTTPS_PROXY=https NO_PROXY=bypass
export http_proxy=http https_proxy=https no_proxy=bypass
export PROXY_TEST_SENTINEL=preserved
cd "$testdir"
cat > agent.sh <<'AGENT'
set -eu
test "$HTTP_PROXY:$HTTPS_PROXY:$NO_PROXY" = http:https:bypass
test "$http_proxy:$https_proxy:$no_proxy" = http:https:bypass
test -z "${ISH_PRIVATE_PROXY+x}"
if [ "$1" = first ]; then
    /bin/sh child.sh
    exec ./busybox sh agent.sh self
fi
if [ "$1" = self ]; then
    exec /bin/sh child.sh
fi
AGENT
cat > child.sh <<'CHILD'
set -eu
test -z "${HTTP_PROXY+x}${HTTPS_PROXY+x}${NO_PROXY+x}"
test -z "${http_proxy+x}${https_proxy+x}${no_proxy+x}"
test "$PROXY_TEST_SENTINEL" = preserved
HTTPS_PROXY=child /bin/sh -ec 'test "$HTTPS_PROXY" = child'
CHILD
ISH_PRIVATE_PROXY=1 ./busybox sh agent.sh first
/bin/sh agent.sh ordinary
echo "PASS private proxy across fork, self-exec and child exec"
