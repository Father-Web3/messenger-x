# Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
"""Builds a Father Lab app: a clean base IPA plus our libraries.

Usage: python3 -I package_ipa.py <config.json>
config: {
  "base": "<clean base IPA>", "output": "<IPA to write>", "app": "Messenger.app",
  "display_name": "Messenger X",
  "info": {"UIFileSharingEnabled": true, ...},      (optional extra Info.plist keys)
  "libraries": [
    {"file": "<built dylib>", "into": "Frameworks/MessengerX.dylib",
     "binary": "Messenger", "load": "@rpath/MessengerX.dylib"},
    ...
  ]
}
Every entry of the base IPA that isn't changed is copied byte for byte.
"""
import hashlib, json, os, plistlib, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from ipa_tool import read_entries, read_file, rewrite_zip, add_dylib, dylib_names

config = json.load(open(sys.argv[1]))
app = config["app"]
data = open(config["base"], "rb").read()
entries = {e["name"]: e for e in read_entries(data)}

replace, add = {}, []
for lib in config["libraries"]:
    binary_name = f"Payload/{app}/{lib['binary']}"
    current = replace.get(binary_name) or read_file(data, entries[binary_name])
    replace[binary_name] = add_dylib(current, lib["load"])
    target = f"Payload/{app}/{lib['into']}"
    assert target not in entries, f"{target} is already in the base IPA"
    add.append((target, open(lib["file"], "rb").read(), 0o100755))

info_name = f"Payload/{app}/Info.plist"
raw = read_file(data, entries[info_name])
fmt = plistlib.FMT_BINARY if raw.startswith(b"bplist") else plistlib.FMT_XML
info = plistlib.loads(raw)
info["CFBundleDisplayName"] = config["display_name"]
for key, value in config.get("info", {}).items():
    info[key] = value
replace[info_name] = plistlib.dumps(info, fmt=fmt, sort_keys=False)

rewrite_zip(config["base"], config["output"], replace=replace, add=add)

out = open(config["output"], "rb").read()
check = {e["name"]: e for e in read_entries(out)}
for lib in config["libraries"]:
    names = dylib_names(read_file(out, check[f"Payload/{app}/{lib['binary']}"]))
    assert names[-1] == lib["load"], names[-1]
    assert f"Payload/{app}/{lib['into']}" in check
print(config["output"], len(out), "bytes")
print("sha256", hashlib.sha256(out).hexdigest())
