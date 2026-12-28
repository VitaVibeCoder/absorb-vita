"""Moves flutter-vita's own files from ux0:data/flutter-vita to ux0:data/Absorb.

Usage: vita_folders.py <flutter-vita checkout> <flutter-vita download folder>
"""
import pathlib
import re
import sys

NEW = b'ux0:data/Absorb'
OLD = re.compile(rb'ux0:data/(?:flutter-vita|fvita_gles2)')

checkout, downloads = map(pathlib.Path, sys.argv[1:3])

# Source that is compiled into the app.
for folder in ('templates/vita-app', 'gles2/src'):
    for path in (checkout / folder).rglob('*.c'):
        data = path.read_bytes()
        if OLD.search(data):
            path.write_bytes(OLD.sub(NEW, data))
            print('patched', path)

# The engine is prebuilt, so its strings are rewritten in place. The new path is
# shorter, and NUL padding keeps every string, and the file, the same size.
libraries = list(downloads.rglob('libflutter_engine_vita.a'))
if not libraries:
    sys.exit(f'No Vita engine found under {downloads}')


def rename(match):
    old = match.group(0)
    return OLD.sub(NEW, old).ljust(len(old), b'\0')


for path in libraries:
    data = path.read_bytes()
    patched = re.sub(rb'ux0:data/flutter-vita[^\0]*', rename, data)
    if NEW not in patched or len(patched) != len(data):
        sys.exit(f'Could not patch {path}')
    path.write_bytes(patched)
    print('patched', path)
