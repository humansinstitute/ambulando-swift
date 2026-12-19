"""Run the isolated Mac Test executable with a synthetic two-member private NSite."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid
import zipfile


def main(executable):
    if executable.name != "Ambulando Test":
        raise SystemExit("Supply the AmbulandoMacTest executable")
    with tempfile.TemporaryDirectory(prefix="private-links-") as directory:
        package = Path(directory) / "tracker.zip"
        record = Path(directory) / "file.json"
        manifest = {"version": 1, "name": "Tracker", "alias": "tracker.ambulando", "origins": []}
        with zipfile.ZipFile(package, "w") as archive:
            archive.writestr("index.html", "<!doctype html><title>Tracker</title><p>Disposable fixture</p>")
            archive.writestr("nsite.json", json.dumps(manifest))
        row = {
            "id": str(uuid.uuid4()), "workspace_id": "f1c70000-0000-4000-8000-000000000001",
            "channel_id": "f1c70000-0000-4000-8000-0000000000c1", "row_version": 3,
            "storage_object_id": str(uuid.uuid4()), "size_bytes": package.stat().st_size,
            "display_name": package.name, "content_type": "application/zip",
            "current_version": {"id": str(uuid.uuid4()), "sha256_hex": hashlib.sha256(package.read_bytes()).hexdigest()},
        }
        record.write_text(json.dumps({"file": row}))
        for mode in ("-CheckPrivateLinks", "-CheckStalePrivateLink", "-CheckPrivateCreate"):
            subprocess.run([executable, "-AmbulandoUITestFixture", "-AmbulandoMacThreadRegression",
                            "-AmbulandoMacPrivateSiteCheck", mode],
                           env=dict(os.environ, AMBULANDO_SITE_ROW=str(record), AMBULANDO_SITE_ZIP=str(package)),
                           check=True)


if __name__ == "__main__":
    main(Path(sys.argv[1]))
