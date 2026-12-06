# Installed by the iSH app, which rewrites this file when it updates the root.
# A command from history is suggested in gray (→ takes it all, Ctrl-F one
# character). A recognized command is green. When editing a command name,
# yellow means one completion, cyan means several, and red means no match.
# Use the arrows in Tab's completion menu. At the prompt, ↑ and ↓ recall
# commands that start with what is typed. /etc/profile (iSH's /etc/profile.d with it)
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

# Count distinct command names with Tab's lowercase-to-uppercase matcher.
# A name shared by an alias, a function and an executable is one completion.
_ish_command_prefix_style() {
    setopt localoptions extendedglob
    local -aU matches
    local prefix="(#l)${(b)1}*" param
    if [[ $2 == builtin ]]; then
        matches=( "${(@k)builtins[(I)$prefix]}" )
    elif [[ $1 == */* ]]; then
        matches=( (#l)"$1"*(N-*,N-/Y2) )
    elif [[ $2 == command || $2 == nohup ]]; then
        matches=( "${(@k)commands[(I)$prefix]}" )
    else
        matches=( "${(@k)commands[(I)$prefix]}" "${(@k)aliases[(I)$prefix]}"
                  "${(@k)functions[(I)$prefix]}" "${(@k)builtins[(I)$prefix]}"
                  "${(@M)reswords:#${~prefix}}" )
        # At command position Tab also offers assignments to writable globals.
        for param in "${(@k)parameters[(I)$prefix]}"; do
            (( $#matches >= 2 )) && break
            [[ $parameters[$param] == *readonly* || $parameters[$param] == *local* ]] ||
                matches+=( "$param=" )
        done
    fi
    case $#matches in
        0) style=fg=red,bold ;;
        1) style=fg=yellow ;;
        *) style=fg=cyan ;;
    esac
}

# ZLE can redraw several times per key. Only rescan command words when the
# line or cursor changes, and only look for completions on the current word.
_ish_highlighted=
_ish_highlighted_cursor=-1
_ish_highlighted_regions=
_ish_highlight_commands() {
    # Listing completions can move highlight ranges even with the same buffer.
    [[ $BUFFER == "$_ish_highlighted" && $CURSOR == $_ish_highlighted_cursor &&
        "${(M)region_highlight:#*memo=ish}" == "$_ish_highlighted_regions" ]] && return
    _ish_highlighted=$BUFFER
    _ish_highlighted_cursor=$CURSOR
    region_highlight=(${region_highlight:#*memo=ish})
    local word name style precommand= at=0 command=1
    for word in ${(z)BUFFER}; do
        # the word's place: the first at or after the last one's end (a
        # parameter in a pattern is matched as it is, GLOB_SUBST being off)
        local rest=${BUFFER:$at}
        local skip=${rest%%${word}*}
        (( at += ${#skip} ))
        case $word in
            '|'|'||'|'&&'|';'|'&'|'|&'|'('|'{'|'!'|'then'|'do'|'else'|'elif')
                command=1 precommand= ;;
            *=*|-*)
                ;;   # an assignment, or a precommand's option: the command after it
            *)
                if (( command )); then
                    name=${(Q)word}
                    [[ $word == '~/'* ]] && name=$HOME/${name#\~/}
                    if whence -- "$name" >/dev/null; then
                        style=fg=green
                    elif [[ -n $name ]] && (( at <= CURSOR && CURSOR <= at + ${#word} )); then
                        _ish_command_prefix_style "$name" "$precommand"
                    else
                        style=fg=red,bold
                    fi
                    region_highlight+=("$at $(( at + ${#word} )) $style memo=ish")
                    case $word in
                        nohup|command|builtin) precommand=$word ;;
                        time|exec|noglob|nocorrect) ;;
                        *) command=0 ;;
                    esac
                fi ;;
        esac
        (( at += ${#word} ))
    done
    _ish_highlighted_regions="${(M)region_highlight:#*memo=ish}"
}
zle -N zle-line-pre-redraw _ish_highlight_commands
