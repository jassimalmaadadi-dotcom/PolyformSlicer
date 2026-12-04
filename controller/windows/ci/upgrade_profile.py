"""Exercise an old release's synthetic DPAPI profile against the newly installed Companion."""
import hashlib
import json
import os
from pathlib import Path
import sys

if os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted":
    raise SystemExit("This qualification runs only in a disposable hosted Windows account.")

app = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(app))
from controller.further_printers import primary_member
from controller.windows.app import startup
from controller.windows.host import Host, new_identity
from controller.windows.vault import Vault

def digest(data):
    return hashlib.sha256(data).hexdigest()

def profile(vault):
    return {name: digest((vault.root / (name + ".dpapi")).read_bytes())
            for name in ("installation", "preferences", "further-printer-routes")}

vault = Vault()
receipt = Path(sys.argv[3])
if sys.argv[2] == "seed":
    state = new_identity()
    primary = {"host": "192.168.42.10", "serial": "FIXTUREMAIN69",
               "name": "Saved shop printer", "access_code": "12345678"}
    state.update(printer=primary, mobile_setup_count=2)
    vault.write("installation", state)
    vault.write("preferences", {"awake": False, "paused": True})
    host = Host(vault, None, lambda *_: None)
    store = host.further_printers(state=host.identity)
    member = primary_member(primary["serial"], primary["host"], primary["name"])
    secondary = primary_member("FIXTURESPARE69", "192.168.42.11", "Saved spare printer")
    store.write_document({"schema_version": 3, "primary": member, "legacy_hosts": [],
                          "owners": [{"owner": "a" * 64, "printers": [member, secondary]}],
                          "paired_devices": ["ipad", "iphone"]})
    sys.argv[0] = str(app / "launch.pyw")
    startup(True)
    receipt.write_text(json.dumps(profile(vault)), encoding="utf-8")
elif sys.argv[2] == "verify":
    if profile(vault) != json.loads(receipt.read_text(encoding="utf-8")):
        raise RuntimeError("An existing encrypted record changed during the branded upgrade")
    host = Host(vault, None, lambda *_: None)
    if host.saved_device_classes() != {"ipad", "iphone"}:
        raise RuntimeError("Saved mobile pairings did not survive the upgrade")
    if host.identity["printer"]["name"] != "Saved shop printer" or vault.read("preferences") != {"awake": False, "paused": True}:
        raise RuntimeError("Previous printer or preferences were not restored")
    record = host.further_printers(host.identity).read_document()
    if record["owners"][0]["printers"][1]["name"] != "Saved spare printer":
        raise RuntimeError("The additional printer was not preserved")
    print("Prior encrypted printer, mobile pairings, additional printer, and preferences passed")
else:
    raise SystemExit(2)
