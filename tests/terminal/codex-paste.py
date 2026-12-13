"""Check Codex attachment recognition in a disposable AOJIT guest, without sending a prompt."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

# Use the same realfs mount point as AppDelegate and the same paste frames
# as testPasteFilesAsSeparateArguments. Codex looks up the files itself.
GUEST = r"""
mkdir -p /tmp/ish-paste
mount -t real "$1" /tmp/ish-paste
. /tmp/aojit/codex/setup.sh
SCREEN_TIMEOUT=20 python3 -c "$2" "$codex"
"""

PROBE = r"""
import sys
from pathlib import Path
sys.path.insert(0, '/tmp/aojit/app')
from screen import Terminal

paths = sorted(Path('/tmp/ish-paste/batch').iterdir())
assert len(paths) == 2
terminal = Terminal([sys.argv[1]])
terminal.until('Ask Codex')
# The placeholder appears before startup finishes processing input modes.
terminal.quiet(1)
quoted = ["'" + str(p).replace("'", "'\\''") + "'" for p in paths]
terminal.send(''.join('\x1b[200~' + piece + '\x1b[201~' for piece in (quoted[0], ' ', quoted[1])))
terminal.until('[Image #2]')
prompt = '\n'.join(terminal.screen.text(False))
if '[Image #1]' not in prompt or '/tmp/ish-paste' in prompt:
    terminal.fail('expected two attachments and no literal paths', waited=False)
terminal.send('\x03')
terminal.send('\x03')
terminal.end()
print('PASS Codex recognized both images')
"""


def main():
    ish, root = sys.argv[1:]
    fixture = Path(__file__).resolve().parents[2] / "app/Assets.xcassets/AppIcon.appiconset/Icon20x20@1x.png"
    with tempfile.TemporaryDirectory() as directory:
        batch = Path(directory) / "batch"
        batch.mkdir()
        for name in ("1-中文 截图.png", "2-user's $photo.png"):
            shutil.copyfile(fixture, batch / name)
        subprocess.run([ish, "-f", root, "/bin/sh", "-ec", GUEST, "sh", directory, PROBE],
                       env=dict(os.environ, ISH_JIT="1", ISH_JIT_PIC="1"), check=True, timeout=120)


if __name__ == "__main__":
    main()
