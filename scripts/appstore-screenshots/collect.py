#!/usr/bin/env python3
"""Copies the `shot-…` attachments that `xcresulttool export attachments` wrote into <dest>/<name>.png."""
import json
import os
import re
import shutil
import sys
from pathlib import Path

ROOT = os.path.realpath(Path(__file__).resolve().parents[2])


def inside_repo(arg):
    """Only folders inside the repository (build/…) are read or written."""
    path = os.path.realpath(arg)
    if not path.startswith(ROOT + os.sep):
        raise SystemExit(f'{arg}: use a folder inside the repository')
    return Path(path)


source, dest = inside_repo(sys.argv[1]), inside_repo(sys.argv[2])
dest.mkdir(parents=True, exist_ok=True)
manifest = json.loads((source / 'manifest.json').read_text())
count = 0
for test in manifest:
    for item in test.get('attachments', []):
        name = item.get('suggestedHumanReadableName', '')
        # e.g. "shot-en-01-map_0_<UUID>.png"; shot names use only letters, digits and hyphens.
        if not name.startswith('shot-'):
            continue
        key = re.split(r'[_.]', name)[0]
        # Only a file name inside the export folder is accepted, never a path.
        exported = source / Path(item['exportedFileName']).name
        if not re.fullmatch(r'shot-[A-Za-z0-9-]+', key) or not exported.is_file():
            continue
        shutil.copyfile(exported, dest / f'{key}.png')
        count += 1
print(f'{dest}: {count} screenshots')
