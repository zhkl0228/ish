# Let Codex start its own codex-code-mode-host and drive it over stdio.
. /tmp/aojit/codex/setup.sh
"$codex" exec --enable code_mode --json 'Double the limit in code mode' -o "$work/answer" < /dev/null
grep -Fx 'Code mode complete' "$work/answer"
grep -Fx 'limit = 20' app.py
git diff --no-color -- app.py | grep -Fx '+limit = 20'
