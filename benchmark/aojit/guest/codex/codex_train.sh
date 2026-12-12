. /tmp/aojit/codex/setup.sh
"$codex" --version
"$codex" --help > /dev/null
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
