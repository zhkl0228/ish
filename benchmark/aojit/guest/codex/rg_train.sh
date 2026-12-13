# Exercise the ripgrep binary Codex puts on PATH, including parallel walking,
# ignore files, fixed strings, regexes, context and structured output.
set -eu
root=/opt/codex/lib/node_modules/@openai/codex
rg=$root/node_modules/@openai/codex-linux-arm64/vendor/aarch64-unknown-linux-musl/codex-path/rg
work=$(mktemp -d)
cleanup() {
    status=$?
    if [ "$status" -ne 0 ]; then echo "FAIL Codex rg workload exited $status" >&2; fi
    rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$work/project/src" "$work/project/tests" "$work/project/build"
cd "$work/project"
git init -q
echo 'build/' > .gitignore
echo 'limit = 0' > build/generated.py
echo 'limit = 42' > .hidden.py
echo 'from app import limit' > tests/test_app.py
printf 'def run():\n    limit = 10\n    return limit\n' > src/app.py

"$rg" --files > "$work/files"
test "$(wc -l < "$work/files")" -eq 2
grep -Fx src/app.py "$work/files"
grep -Fx tests/test_app.py "$work/files"
"$rg" -n -F 'limit = ' . > "$work/hits"
test "$(wc -l < "$work/hits")" -eq 1
grep -F 'src/app.py:2:    limit = 10' "$work/hits"
"$rg" -n -C 1 -t py '^\s+limit\s*=\s*\d+' src > "$work/context"
grep -F 'return limit' "$work/context"
"$rg" --hidden -g '!.git' -l 'limit = 42' . > "$work/hidden"
grep -Fx ./.hidden.py "$work/hidden"
"$rg" --json -i 'FROM.*IMPORT' tests > "$work/events"
grep -F '"type":"match"' "$work/events" > /dev/null
