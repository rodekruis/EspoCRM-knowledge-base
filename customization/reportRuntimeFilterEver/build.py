"""Builds the installable extension ZIP from ./extension (run: python build.py)."""

import json
import zipfile
from pathlib import Path

here = Path(__file__).parent
source = here / "extension"
version = json.loads((source / "manifest.json").read_text(encoding="utf-8"))["version"]
target = here / f"report-runtime-filter-ever-{version}.zip"

# EspoCRM expects forward slashes in archive paths, so don't use PowerShell's Compress-Archive.
with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as archive:
    for path in sorted(source.rglob("*")):
        if path.is_file():
            archive.write(path, path.relative_to(source).as_posix())

print(target)
