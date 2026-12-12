# The native binary and settings used by codex-wrapper, with a local Responses
# provider and an isolated project, home and session history for every run.
set -eu
work=$(mktemp -d)
cleanup() {
    status=$?
    if [ "$status" -ne 0 ]; then echo "FAIL Codex workload exited $status" >&2; fi
    if [ -n "${mock:-}" ]; then kill "$mock" 2>/dev/null || :; fi
    rm -rf "$work"
}
trap cleanup EXIT
export HOME="$work/home" CODEX_HOME="$work/home/.codex" TMPDIR="$work/tmp" SHELL=/bin/zsh
export NPM_CONFIG_PREFIX=/opt/codex CODEX_MANAGED_BY_NPM=1
export CODEX_MANAGED_PACKAGE_ROOT=/opt/codex/lib/node_modules/@openai/codex
codex=$CODEX_MANAGED_PACKAGE_ROOT/node_modules/@openai/codex-linux-arm64/vendor/aarch64-unknown-linux-musl/bin/codex
mkdir -p "$CODEX_HOME" "$TMPDIR" "$work/project"
cd "$work/project"
git init -q
echo 'limit = 10' > app.py
printf '%s\n' 'from app import limit' 'assert limit == 20' > test_app.py
git add app.py test_app.py
# Let the server reserve its own port before the CLI starts.
python3 /tmp/aojit/llm/mock_llm.py 0 > "$work/port" &
mock=$!
"$codex" --version
"$codex" --help > /dev/null
until [ -s "$work/port" ]; do
    kill -0 "$mock"
    sleep 1
done
read -r port < "$work/port"
cat > "$CODEX_HOME/config.toml" <<EOF
model = "gpt-5.4"
model_provider = "aojit"
check_for_update_on_startup = false
approval_policy = "never"
sandbox_mode = "danger-full-access"
[features]
daemon_auto_start = false
[shell_environment_policy]
exclude = ["NPM_CONFIG_PREFIX"]
[model_providers.aojit]
name = "AOJIT"
base_url = "http://127.0.0.1:$port/v1"
wire_api = "responses"
request_max_retries = 0
stream_max_retries = 0
[projects."$PWD"]
trust_level = "trusted"
EOF
"$codex" exec --json 'Plan the change' -o "$work/answer" < /dev/null
grep -F 'Plan complete' "$work/answer"

# Exercise streaming, command output, history, wheel scrolling and resume.
export SCREEN_TIMEOUT="${SCREEN_TIMEOUT:-90}"
screen=/tmp/aojit/app/screen.py
python3 "$screen" "$codex" 'Raise the limit to 20' -- \
    'until:Tests passed' wheel:up:12 wheel:down:12 say:/quit end
grep -Fx 'limit = 20' app.py
python3 "$screen" "$codex" resume --last -- \
    'until:Tests passed' 'say:Summarize the change' 'until:Review complete' say:/quit end
