"""List the app's image parts, ignoring files left by earlier manifests."""

import json
from pathlib import Path
import sys

LIST = Path(__file__).with_name('images-app.json')


def image_modules(listing):
    return {part: image['module'] for name, image in listing['images'].items()
            for part in image.get('parts', [name])}


if __name__ == '__main__':
    directory, suffix = sys.argv[1:]
    # Local builds can use a subset. Publishing requires every part.
    for name in sorted(image_modules(json.loads(LIST.read_text()))):
        path = Path(directory) / f'aot_{name}{suffix}'
        if path.is_file():
            print(path)
