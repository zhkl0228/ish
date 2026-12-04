# Installed by the iSH app, which rewrites this file when it updates the root.
# Claude and Codex memories. Gemini CLI also uses GEMINI.md, so only
# agy-wrapper manages that file, when Antigravity CLI actually starts.

agent=claude
. /usr/libexec/ish-agent-memory
agent=codex
. /usr/libexec/ish-agent-memory
unset agent

# v69 could put away Gemini CLI's own rules on login, before agy was
# installed. Restore that backup if the active path is still vacant.
if [ ! -x /opt/antigravity/bin/agy ] && [ -f "$HOME/.gemini/.ish-sharing-memory" ] &&
        [ -f "$HOME/.gemini/.ish-independent-GEMINI.md" ] &&
        [ ! -e "$HOME/.gemini/GEMINI.md" ] && [ ! -L "$HOME/.gemini/GEMINI.md" ]; then
    mv "$HOME/.gemini/.ish-independent-GEMINI.md" "$HOME/.gemini/GEMINI.md" &&
        rm -f "$HOME/.gemini/.ish-sharing-memory"
fi
