"""Register Horizon in Steam Flatpak while Steam is stopped."""
import os
import pathlib
import struct
import subprocess
import tempfile
import zlib
import shutil

home = pathlib.Path.home()
launcher = home / ".local/bin/horizon-launcher"
exe = home / ".local/bin/horizon-steam"
root = home / ".var/app/com.valvesoftware.Steam/.local/share/Steam/userdata"

def install_wrapper():
    """Keep the Steam target stable across Horizon game updates."""
    script = r'''#!/usr/bin/env bash
set -euo pipefail
shopt -s nullglob

versions="${XDG_DATA_HOME:-$HOME/.local/share}/horizon-launcher/versions"
client=""
for candidate in "$versions"/*/horizon-client; do
    [[ -f "$candidate" && -x "$candidate" ]] || continue
    if [[ -z "$client" || "$candidate" -nt "$client" ]]; then
        client="$candidate"
    fi
done

# Before the game is installed, let the user sign in and prepare it.
if [[ -z "$client" ]]; then
    exec "$HOME/.local/bin/horizon-launcher" "$@"
fi

cd "$(dirname "$client")"
exec "$client" "$@"
'''
    exe.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=exe.parent, delete=False, mode="w") as out:
        tmp = pathlib.Path(out.name)
        out.write(script)
        out.flush()
        os.fchmod(out.fileno(), 0o755)
    try:
        os.replace(tmp, exe)
    finally:
        tmp.unlink(missing_ok=True)


def cstr(data, pos):
    end = data.index(b"\0", pos)
    return data[pos:end], end + 1

def parse(data, pos=0):
    entries = []
    while True:
        kind = data[pos]
        pos += 1
        if kind == 8:
            return entries, pos
        key, pos = cstr(data, pos)
        if kind == 0:
            value, pos = parse(data, pos)
        elif kind == 1:
            value, pos = cstr(data, pos)
        elif kind in (2, 3, 4, 6):
            value, pos = data[pos:pos+4], pos+4
        elif kind in (7, 10):
            value, pos = data[pos:pos+8], pos+8
        else:
            raise ValueError(f"Unsupported VDF type {kind}")
        entries.append((kind, key, value))

def encode(entries):
    return b"".join(bytes([kind]) + key + b"\0" +
                    (encode(value) if kind == 0 else value + (b"\0" if kind == 1 else b""))
                    for kind, key, value in entries) + b"\x08"

def register(path):
    if path.exists():
        data = path.read_bytes()
        tree, end = parse(data)
        if end != len(data):
            raise ValueError("Unexpected trailing VDF data")
    else:
        tree = [(0, b"shortcuts", [])]
    if len(tree) != 1 or tree[0][:2] != (0, b"shortcuts"):
        raise ValueError("Unexpected shortcuts root")
    shortcuts = tree[0][2]
    target = b'"/usr/bin/flatpak-spawn"'
    args = ('--host "' + str(exe) + '"').encode()
    old_args = ('--host "' + str(launcher) + '"').encode()
    for kind, _, fields in shortcuts:
        if kind != 0:
            continue
        values = {key.lower(): value for _, key, value in fields}
        if values.get(b"appname", b"").lower() == b"horizon":
            if values.get(b"exe") == target and values.get(b"launchoptions") == old_args:
                # Migrate only the shortcut previously managed by this script.
                # Keep the app ID, tags, play time and existing artwork.
                for i, (field_kind, key, value) in enumerate(fields):
                    if field_kind == 1 and key.lower() == b"launchoptions":
                        fields[i] = (field_kind, key, args)
                save(path, tree)
                print("Horizon shortcut migrated:", path)
            else:
                print("Horizon already registered:", path)
            return
    index = max((int(key) for _, key, _ in shortcuts if key.isdigit()), default=-1) + 1
    appid = zlib.crc32(target + b"Horizon") | 0x80000000
    def string(key, value):
        return (1, key.encode(), value)
    def integer(key, value):
        return (2, key.encode(), struct.pack("<I", value))
    fields = [
        integer("appid", appid), string("AppName", b"Horizon"), string("Exe", target),
        string("StartDir", b'"/usr/bin"'), string("icon", b""),
        string("ShortcutPath", b""), string("LaunchOptions", args),
        integer("IsHidden", 0), integer("AllowDesktopConfig", 1),
        integer("AllowOverlay", 0), integer("OpenVR", 0),
        integer("Devkit", 0), string("DevkitGameID", b""),
        integer("DevkitOverrideAppID", 0), integer("LastPlayTime", 0),
        string("FlatpakAppID", b""), (0, b"tags", [])
    ]
    shortcuts.append((0, str(index).encode(), fields))
    save(path, tree)
    print("Horizon registered:", path)


def save(path, tree):
    if path.exists():
        shutil.copy2(path, path.with_name("shortcuts.vdf.horizon-backup"))
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
        tmp = pathlib.Path(out.name)
        out.write(encode(tree))
        out.flush()
        os.fsync(out.fileno())
    try:
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)

def main():
    if not launcher.is_file():
        return
    install_wrapper()
    result = subprocess.run(["flatpak", "ps", "--columns=application"], capture_output=True, text=True, check=True)
    if "com.valvesoftware.Steam" in result.stdout.splitlines():
        print("Close Steam; registration will be retried at next Big Picture startup.")
        return
    profiles = [p for p in root.glob("*/config") if p.parent.name.isdigit() and p.parent.name != "0"]
    if len(profiles) != 1:
        print("Horizon: waiting for a single initialized Steam profile.")
        return
    register(profiles[0] / "shortcuts.vdf")

if __name__ == "__main__":
    main()
