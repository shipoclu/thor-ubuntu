#!/usr/bin/env python3
"""Update the packed Thor GTK viewer and its active mirror on a hybrid root."""

from pathlib import Path
import os
import stat
import sys
import tempfile

OLD = """        meta = Gdk.ModifierType.SUPER_MASK | Gdk.ModifierType.META_MASK
        fullscreen_shortcut = (Gdk.keyval_to_lower(keyval) == Gdk.KEY_f
                               and state & Gdk.ModifierType.CONTROL_MASK and state & meta)
        if keyval == Gdk.KEY_F11 or fullscreen_shortcut:
"""
NEW = """        modifiers = Gdk.ModifierType
        required = modifiers.CONTROL_MASK | modifiers.ALT_MASK
        meta = modifiers.SUPER_MASK | modifiers.META_MASK
        if (Gdk.keyval_to_lower(keyval) == Gdk.KEY_q
                and (state & required) == required and state & meta):
            self.close()
            return True
        if keyval == Gdk.KEY_F11:
"""

root = Path(sys.argv[1]).resolve(strict=True)
paths = [
    root / "opt/xnulinux/thor-host-dual-restore/view-with-badges.py",
    root / "var/tmp/thor-dual-view.sXFZmWuZ/view-with-badges.py",
]
changes = []
for path in paths:
    if path == paths[1] and not path.exists():
        continue
    if path.is_symlink() or not path.is_file():
        raise SystemExit(f"Expected a regular viewer source at {path}")
    text = path.read_text()
    if text.count(NEW) == 1 and OLD not in text:
        continue
    if text.count(OLD) != 1 or NEW in text:
        raise SystemExit(f"Unknown viewer shortcut in {path}")
    updated = text.replace(OLD, NEW, 1)
    compile(updated, str(path), "exec")
    changes.append((path, updated, path.stat()))

for path, updated, info in changes:
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as output:
        temporary = Path(output.name)
        try:
            output.write(updated)
            output.flush()
            os.fchown(output.fileno(), info.st_uid, info.st_gid)
            os.fchmod(output.fileno(), stat.S_IMODE(info.st_mode))
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)
