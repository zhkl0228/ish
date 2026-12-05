# Installed by the iSH app, which rewrites this file when it updates the root.
# zsh as ish-install zsh sets it up, for typing on a phone: a command you ran
# before that starts with what is typed, suggested in gray (→ takes it all,
# Ctrl-F a character); commands colored as they are typed (red: no such
# command); tab's
# completions in a menu the arrows go through; ↑ and ↓ through the commands
# that start with what is typed. /etc/profile (iSH's /etc/profile.d with it)
# comes before this, from /etc/zsh/zprofile; your own settings go in ~/.zshrc,
# which comes after.

# emacs keys, as bash's: zsh would take vi's where $EDITOR or $VISUAL is vi
bindkey -e

# Each command written to the history as it is run, as ish-session.sh has
# bash do: the app can end without its shells exiting
HISTFILE=~/.zsh_history
HISTSIZE=10000
SAVEHIST=10000
setopt INC_APPEND_HISTORY HIST_IGNORE_DUPS

# compinit's dump of the completions it found, which a start reads instead of
# looking through them all again (40,000 lines of zsh, and 16 processes),
# where it can be written: compinit's own place, $ZDOTDIR, is ~/.config/zsh
# where ~ has no .zshrc (Alpine's zshenv), a directory nothing makes
zcompdump=${XDG_CACHE_HOME:-$HOME/.cache}/zsh/zcompdump
[[ -d ${zcompdump:h} ]] || mkdir -p ${zcompdump:h}
autoload -Uz compinit && compinit -d $zcompdump
unset zcompdump
zstyle ':completion:*' menu select
# A lowercase letter typed completes an uppercase one too
zstyle ':completion:*' matcher-list 'm:{a-z}={A-Z}'

# ↑ and ↓ as the terminal sends them, and in application cursor mode
autoload -Uz up-line-or-beginning-search down-line-or-beginning-search
zle -N up-line-or-beginning-search
zle -N down-line-or-beginning-search
bindkey '^[[A' up-line-or-beginning-search
bindkey '^[OA' up-line-or-beginning-search
bindkey '^[[B' down-line-or-beginning-search
bindkey '^[OB' down-line-or-beginning-search

source /usr/share/zsh/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh
# → takes the whole suggestion; Ctrl-F, and the letter pad's a→ key, one
# character. The plugin accepts as far as this widget moves the cursor.
_ish_forward_one_char() { zle .forward-char }
zle -N ish-forward-one-char _ish_forward_one_char
ZSH_AUTOSUGGEST_PARTIAL_ACCEPT_WIDGETS+=(ish-forward-one-char)
_zsh_autosuggest_bind_widgets
bindkey '^F' ish-forward-one-char
# Suggestions found in this shell: its async mode starts a process for each
# key typed (a process substitution), which in iSH costs more than the search
unset ZSH_AUTOSUGGEST_USE_ASYNC

# Each command colored as it is typed: green, or red where there is no such
# command. Not zsh-syntax-highlighting, which colored every word: its shell
# functions, run emulated three times a key (each redraw), took 20.7 ms a key
# on the phone, 11% of a core at 6 keys a second (2026-12-01); this takes
# about 4 ms, the words looked at again only when the line has changed. The
# redraw widget itself, not add-zle-hook-widget's (2 ms a key more), which
# keeps it and calls it first if a hook is added to it later.
_ish_highlighted=
_ish_highlight_commands() {
    [[ $BUFFER == "$_ish_highlighted" ]] && return
    _ish_highlighted=$BUFFER
    region_highlight=(${region_highlight:#*memo=ish})
    local word at=0 command=1
    for word in ${(z)BUFFER}; do
        # the word's place: the first at or after the last one's end (a
        # parameter in a pattern is matched as it is, GLOB_SUBST being off)
        local rest=${BUFFER:$at}
        local skip=${rest%%${word}*}
        (( at += ${#skip} ))
        case $word in
            '|'|'||'|'&&'|';'|'&'|'|&'|'('|'{'|'!'|'then'|'do'|'else'|'elif')
                command=1 ;;
            *=*|-*)
                ;;   # an assignment, or a precommand's option: the command after it
            *)
                if (( command )); then
                    if whence -- ${(Q)word} >/dev/null; then
                        region_highlight+=("$at $(( at + ${#word} )) fg=green memo=ish")
                    else
                        region_highlight+=("$at $(( at + ${#word} )) fg=red,bold memo=ish")
                    fi
                    case $word in
                        nohup|time|exec|command|builtin|noglob|nocorrect) ;;
                        *) command=0 ;;
                    esac
                fi ;;
        esac
        (( at += ${#word} ))
    done
}
zle -N zle-line-pre-redraw _ish_highlight_commands
