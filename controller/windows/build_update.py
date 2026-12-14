"""Make the update ZIP from the exact verified portable ZIP and extracted Setup."""
import argparse
import os
from pathlib import Path
import shutil
import sys
import tempfile
import zipfile

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from controller.windows.update_package import MANIFEST, PRODUCT, UNINSTALL, payload_receipt, read_payload
from controller.windows.verify_previous import digest


def build_update(archive, installed, output):
    if output.exists():
        raise FileExistsError(output)
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="make-update-", dir=output.parent) as work:
        folder = Path(work) / PRODUCT
        paths = read_payload(archive, folder)
        receipt = payload_receipt(installed)
        if digest(folder / MANIFEST) != receipt["hashes"][1]:
            raise ValueError("Setup does not match portable ZIP")
        shutil.copyfile(installed / UNINSTALL, folder / UNINSTALL)
        payload_receipt(folder, expected=receipt)
        temporary = Path(work) / "update.zip"
        with zipfile.ZipFile(temporary, "w", compression=zipfile.ZIP_DEFLATED) as package:
            for path in sorted([*paths, UNINSTALL]):
                entry = zipfile.ZipInfo(f"{PRODUCT}/{path}", (2024, 1, 1, 0, 0, 0))
                entry.compress_type = zipfile.ZIP_DEFLATED
                entry.external_attr = (0o100755 if path.endswith(".exe") else 0o100644) << 16
                with (folder / path).open("rb") as source, package.open(entry, "w") as dest:
                    shutil.copyfileobj(source, dest)
        os.link(temporary, output)
    print(receipt["release"]["version"], output.name, digest(output))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("zip", "installed", "output"):
        parser.add_argument("--" + name, type=lambda value: Path(value).resolve(), required=True)
    args = parser.parse_args()
    build_update(args.zip, args.installed, args.output)
