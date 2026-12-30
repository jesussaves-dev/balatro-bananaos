#!/usr/bin/env python3
"""On-device Balatro installer for the BananaOS Store package.

Legally clean by construction: this script ships WITHOUT any Balatro code or
assets. On the player's own device it builds balatro-banana.love from the
player's legitimately purchased Balatro files (Steam Balatro.exe, a .love
archive, or an already-unpacked game folder) by:
  1. extracting the fused LOVE zip embedded in Balatro.exe (read-only),
  2. copying our independent compat/banana/ layer in beside the game,
  3. injecting the same minimal 1-line hooks scripts/package-balatro.sh uses,
  4. repacking deterministically and atomically renaming into place.
It never touches saves, never downloads anything, and never modifies the
source files.

Usage: balatro_setup.py [--app-dir DIR] [--source PATH] [--force]
Exit codes: 0 built/up-to-date, 2 no source found, 3 invalid source, 4 IO error.
"""
import fcntl
import hashlib
import os
import re
import shutil
import sys
import tempfile
import zipfile

REQUIRED = ("conf.lua", "main.lua", "game.lua", "globals.lua")
MAX_ENTRIES = 4096
MAX_UNCOMPRESSED = 512 * 1024 * 1024  # Balatro is ~60 MiB unpacked; hard cap vs zip bombs
STAMP_NAME = "game-source.sha256"

# Where a player's purchased files are looked for, in order. The portable,
# documented location is <app-dir>/Balatro.exe; the rest cover cards where the
# user copied the Steam folder or kept a PortMaster-era install.
SEARCH_REL = (
    "Balatro.exe",
    "balatro/Balatro.exe",
    "roms/ports/balatro/Balatro.exe",
    "roms/ports/Balatro/Balatro.exe",
    "balatro.love",
    "balatro-banana-source.love",
)


def die(code, msg):
    print("balatro-setup: ERROR: %s" % msg, file=sys.stderr)
    sys.exit(code)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def layer_digest(app_dir):
    # Store updates keep the generated archive and stamp but replace these inputs.
    digest = hashlib.sha256()
    digest.update(sha256_file(__file__).encode())
    root = os.path.join(app_dir, "compat", "banana")
    for directory, dirs, files in os.walk(root):
        dirs.sort()
        for name in sorted(files):
            path = os.path.join(directory, name)
            digest.update(os.fsencode(os.path.relpath(path, root)) + b"\0")
            digest.update(sha256_file(path).encode())
    return digest.hexdigest()


def find_source(app_dir, explicit):
    if explicit:
        return explicit if os.path.exists(explicit) else None
    env = os.environ.get("BANANA_BALATRO_EXE", "")
    if env and os.path.exists(env):
        return env
    candidates = [os.path.join(app_dir, "Balatro.exe")]
    data_root = "/data"
    for rel in SEARCH_REL:
        candidates.append(os.path.join(data_root, rel))
    candidates.append(os.path.join(os.path.expanduser("~"), "Balatro.exe"))
    for c in candidates:
        if os.path.isfile(c):
            return c
    # An already-unpacked game folder next to us.
    for name in ("balatro-source", "Balatro"):
        d = os.path.join(app_dir, name)
        if os.path.isfile(os.path.join(d, "main.lua")):
            return d
    return None


def validate_and_extract(zf, dst):
    """Preflight every member, then stream-extract with a running byte cap.

    Rejects (never silently remaps): absolute/drive/backslash paths, `.`/`..`/
    empty components, duplicates after normalisation, non-regular entries
    (symlink/hardlink/fifo/device via unix mode), our own reserved banana/
    namespace, and anything beyond entry/total size caps. No extractall.
    """
    infos = zf.infolist()
    if len(infos) > MAX_ENTRIES:
        die(3, "archive has %d entries (limit %d)" % (len(infos), MAX_ENTRIES))
    dst_real = os.path.realpath(dst)
    seen = set()
    total = 0
    for info in infos:
        raw = info.filename
        if "\\" in raw or ":" in raw or "\x00" in raw:
            die(3, "unsafe path in archive: %r" % raw)
        name = raw
        parts = [p for p in name.split("/") if p not in ("", ".")]
        if name.startswith("/") or not parts or any(p == ".." for p in parts):
            die(3, "unsafe path in archive: %r" % raw)
        norm = "/".join(parts)
        if norm in seen:
            die(3, "duplicate path in archive: %r" % raw)
        seen.add(norm)
        if parts[0] == "banana":
            die(3, "archive carries reserved banana/ files; refusing (namespace is ours)")
        if info.create_system == 3:  # unix: check file-type bits
            mode = (info.external_attr >> 16) & 0o170000
            if mode not in (0, 0o100000, 0o040000):
                die(3, "non-regular entry in archive: %r" % raw)
        total += info.file_size
        if total > MAX_UNCOMPRESSED:
            die(3, "archive unpacks beyond %d MiB; refusing" % (MAX_UNCOMPRESSED >> 20))
    written = 0
    for info in infos:
        parts = [p for p in info.filename.split("/") if p not in ("", ".")]
        target = os.path.realpath(os.path.join(dst, *parts))
        if target != dst_real and not target.startswith(dst_real + os.sep):
            die(3, "unsafe path in archive: %r" % info.filename)
        if info.filename.endswith("/"):
            os.makedirs(target, exist_ok=True)
            continue
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with zf.open(info, "r") as src, open(target, "wb") as out:
            while True:
                chunk = src.read(1 << 20)
                if not chunk:
                    break
                written += len(chunk)
                if written > MAX_UNCOMPRESSED:
                    die(3, "archive unpacks beyond %d MiB; refusing" % (MAX_UNCOMPRESSED >> 20))
                out.write(chunk)


def inject_hooks(game_dir):
    conf_path = os.path.join(game_dir, "conf.lua")
    main_path = os.path.join(game_dir, "main.lua")
    with open(conf_path, encoding="utf-8", errors="strict") as f:
        conf = f.read()
    if "banana.init" not in conf:
        hook = '\tpcall(function() require("banana.init").on_conf(t) end)\n'
        m = re.search(r"(function\s+love\.conf\s*\(\s*t\s*\).*?)(end\s*)$", conf, re.S)
        if not m:
            die(3, "could not locate love.conf(t) ... end in conf.lua (game version changed?)")
        conf = conf[: m.start(2)] + hook + conf[m.start(2):]
        with open(conf_path, "w", encoding="utf-8") as f:
            f.write(conf)
    with open(main_path, encoding="utf-8", errors="strict") as f:
        main = f.read()
    if "banana.init" not in main:
        main = main + '\n-- BananaOS native compatibility layer\nrequire("banana.init").on_main()\n'
        with open(main_path, "w", encoding="utf-8") as f:
            f.write(main)


def pack_tree(game_dir, out_path):
    tmp = out_path + ".%d.new" % os.getpid()
    with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=1) as z:
        for root, dirs, files in os.walk(game_dir):
            dirs.sort()
            for fn in sorted(files):
                full = os.path.join(root, fn)
                arc = os.path.relpath(full, game_dir).replace(os.sep, "/")
                z.write(full, arc)
    os.replace(tmp, out_path)


def build(app_dir, source):
    """Build balatro-banana.love in app_dir from source. Returns the stamp hash."""
    is_dir = os.path.isdir(source)
    stamp = sha256_file(source) if not is_dir else "dir:" + str(os.path.getmtime(source))
    tmp_root = tempfile.mkdtemp(prefix=".balatro-setup-", dir=app_dir)
    try:
        game_dir = os.path.join(tmp_root, "game")
        os.makedirs(game_dir)
        if is_dir:
            # Copy only the game tree (never the app dir itself / saves).
            # Same caps as the zip path; symlinks are refused, never followed.
            copied = 0
            copied_bytes = 0
            for root, dirs, files in os.walk(source):
                dirs.sort()
                if any(os.path.islink(os.path.join(root, d)) for d in dirs):
                    die(3, "symlinked directory in source folder; refusing")
                rel = os.path.relpath(root, source)
                for fn in files:
                    src = os.path.join(root, fn)
                    if os.path.islink(src):
                        die(3, "symlinked file in source folder: %s" % fn)
                    copied += 1
                    if copied > MAX_ENTRIES:
                        die(3, "source folder has more than %d files" % MAX_ENTRIES)
                    dst = os.path.join(game_dir, rel, fn) if rel != "." else os.path.join(game_dir, fn)
                    os.makedirs(os.path.dirname(dst), exist_ok=True)
                    with open(src, "rb") as fsrc, open(dst, "wb") as fdst:
                        while True:
                            chunk = fsrc.read(1 << 20)
                            if not chunk:
                                break
                            copied_bytes += len(chunk)
                            if copied_bytes > MAX_UNCOMPRESSED:
                                die(3, "source folder unpacks beyond %d MiB; refusing" % (MAX_UNCOMPRESSED >> 20))
                            fdst.write(chunk)
            names = []
            for root, _, files in os.walk(game_dir):
                for fn in files:
                    names.append(os.path.relpath(os.path.join(root, fn), game_dir).replace(os.sep, "/"))
        else:
            try:
                zf = zipfile.ZipFile(source, "r")
            except zipfile.BadZipFile:
                die(3, "%s is not a zip/.love/Balatro.exe archive" % source)
            with zf:
                names = [n.replace("\\", "/") for n in zf.namelist()]
                missing = [r for r in REQUIRED if r not in names]
                if missing:
                    die(3, "source archive is missing %s; not a Balatro game archive" % ", ".join(missing))
                validate_and_extract(zf, game_dir)
        compat_src = os.path.join(app_dir, "compat", "banana")
        if not os.path.isdir(compat_src):
            die(4, "compat layer missing next to installer: %s" % compat_src)
        compat_dst = os.path.join(game_dir, "banana")
        if os.path.lexists(compat_dst):  # folder sources: our namespace always wins cleanly
            shutil.rmtree(compat_dst)
        shutil.copytree(compat_src, compat_dst)
        inject_hooks(game_dir)
        out = os.path.join(app_dir, "balatro-banana.love")
        pack_tree(game_dir, out)
        print("balatro-setup: built %s from %s" % (out, source))
        return stamp
    finally:
        shutil.rmtree(tmp_root, ignore_errors=True)


def main(argv):
    app_dir = os.path.dirname(os.path.abspath(__file__)) + os.sep + ".."
    app_dir = os.path.realpath(app_dir)
    explicit = None
    force = False
    i = 1
    while i < len(argv):
        a = argv[i]
        if a == "--app-dir" and i + 1 < len(argv):
            app_dir = os.path.realpath(argv[i + 1]); i += 1
        elif a == "--source" and i + 1 < len(argv):
            explicit = argv[i + 1]; i += 1
        elif a == "--force":
            force = True
        elif a in ("-h", "--help"):
            print(__doc__); return 0
        else:
            die(2, "unknown argument: %s" % a)
        i += 1

    # Serialize concurrent launches: two tiles/taps must never pack at once.
    lock_path = os.path.join(app_dir, ".balatro-setup.lock")
    lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o644)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        return _main_locked(app_dir, explicit, force)
    finally:
        os.close(lock_fd)


def _main_locked(app_dir, explicit, force):
    source = find_source(app_dir, explicit)
    if not source:
        die(2, "no purchased Balatro files found. Copy Balatro.exe (from your "
               "Steam Balatro folder) into %s and launch again. "
               "Nothing was downloaded or changed." % app_dir)
    stamp_path = os.path.join(app_dir, STAMP_NAME)
    love_path = os.path.join(app_dir, "balatro-banana.love")
    try:
        layer = layer_digest(app_dir)
        if not force and os.path.isfile(love_path) and os.path.isfile(stamp_path):
            with open(stamp_path, "rb") as f:
                saved = f.read(256).splitlines()
            # A legacy one-line stamp cannot identify the embedded layer.
            if len(saved) == 2 and saved[1] == layer.encode():
                untouched = os.path.getmtime(source) <= os.path.getmtime(stamp_path)
                if untouched or (not os.path.isdir(source) and saved[0] == sha256_file(source).encode()):
                    print("balatro-setup: up to date")
                    return 0
        stamp = build(app_dir, source)
        tmp_stamp = stamp_path + ".%d.new" % os.getpid()
        with open(tmp_stamp, "w") as f:
            f.write(stamp + "\n" + layer + "\n")
        os.replace(tmp_stamp, stamp_path)
    except OSError as e:
        die(4, "I/O error building game archive (disk full?): %s" % e)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
