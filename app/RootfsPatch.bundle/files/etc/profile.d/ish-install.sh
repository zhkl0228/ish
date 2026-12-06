# Installed by the iSH app, which rewrites this file when it updates the root.
# Until one of the development tools ish-install installs is there, every
# login shell says how to install them; and of what is installed, what the
# app's AOT images serve at another version (ish-install --outdated), which
# ish-install -u upgrades. The login update preference controls iSH release checks.
ish_install_hint=1
for ish_install_cmd in python3 node kimi go java gcc clang redis-server mariadb gh shellcheck 7z svn thrift; do
    if command -v "$ish_install_cmd" > /dev/null; then
        ish_install_hint=
        break
    fi
done
# The app installs these wrappers before it installs their binaries.
if [ -x /opt/claude-code/bin/claude ] || [ -x /opt/antigravity/bin/agy ]; then
    ish_install_hint=
fi
if [ -n "$ish_install_hint" ]; then
    echo "Python, Node.js, Claude Code, Kimi Code, Codex, Antigravity CLI, Go, Java, C/C++ and more are not installed yet:"
    echo "  ish-install              installs them all"
    echo "  ish-install go python    installs only those (ish-install -l lists them)"
    echo "  ish-install --cn ...     the same, from Alibaba Cloud's mirrors (in China)"
    echo
fi
unset ish_install_hint ish_install_cmd
# What the app's AOT images serve at another version than is installed (an app
# updated with images of newer versions): named, and ish-install -u, which
# installs theirs
/usr/local/bin/ish-install --outdated
ish_update_pref=/proc/ish/defaults/check_for_updates_on_login
if [ -r "$ish_update_pref" ] && [ "$(cat "$ish_update_pref")" = true ]; then
    /usr/local/bin/ish-update --check --quiet
elif [ -d /var/cache/ish-update ]; then
    /usr/local/bin/ish-update --clean-installed
fi
unset ish_update_pref
