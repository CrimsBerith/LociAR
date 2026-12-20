#!/usr/bin/env python3
"""Copies the `shot-…` attachments that `xcresulttool export attachments` wrote into <dest>/<name>.png."""
import json
import re
import shutil
import sys
from pathlib import Path

source, dest = Path(sys.argv[1]), Path(sys.argv[2])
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
        shutil.copyfile(source / item['exportedFileName'], dest / f'{key}.png')
        count += 1
print(f'{dest}: {count} screenshots')
