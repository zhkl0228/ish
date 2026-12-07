# The app's login shell: startup, native shell scripting and ZLE in a terminal.
set -e
for i in 1 2 3 4 5; do /bin/zsh -lc 'print -r -- "$ZSH_VERSION"'; done
/bin/zsh -c '
    typeset -a words
    typeset -A counts
    for i in {1..2000}; do
        word="item-$i"
        words+=(${(U)word})
        [[ $word == *5 ]] && words+=(${word/item/five})
    done
    for word in "${words[@]}"; do (( ++counts[${word%%-*}] )); done
    print -r -- "${#words} ${counts[ITEM]} ${counts[five]}"
    [[ ${#words} == 2200 && ${counts[ITEM]} == 2000 && ${counts[five]} == 200 ]] || exit 1
    files=(/usr/bin/*(N:t))
    print -rl -- ${(o)files[1,5]} | sort
'
# Give the terminal driver a known prompt and keep history local to the workload.
zdot=$(mktemp -d)
trap 'rm -rf "$zdot"' EXIT
printf '%s\n' 'PROMPT="zsh-aot> "' 'bindkey -e' > "$zdot/.zshrc"
tab=$(printf '\t')
ZDOTDIR="$zdot" python3 /tmp/aojit/claude/screen.py /bin/zsh -il -- \
    'until:zsh-aot>' 'say:print -r -- result-$((6 * 7))' 'until:result-42' \
    press:up press:enter 'until:result-42' \
    "say:print -r -- /etc/passw$tab" 'until:/etc/passwd' say:exit end
