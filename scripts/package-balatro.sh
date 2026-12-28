#!/bin/sh
# Reproducible local packager & install-bundle builder for Balatro on BananaOS.
#
# Reads the user's locally purchased Steam Balatro.exe (NEVER committed to Git),
# injects our independent banana/ compatibility layer + minimal 1-line hooks in
# conf.lua and main.lua, and writes:
#   build/balatro-banana.love          (local packaged game archive, gitignored)
#   build/install-bundle/              (ready-to-deploy directory layout)
#
# Usage:
#   ./scripts/package-balatro.sh [/path/to/Balatro.exe]
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
DEFAULT_STEAM="/home/tom/.local/share/Steam/steamapps/common/Balatro/Balatro.exe"
STEAM_EXE="${1:-${BALATRO_STEAM_EXE:-$DEFAULT_STEAM}}"
OUT_ARCHIVE="$ROOT/build/balatro-banana.love"
BUNDLE_DIR="$ROOT/build/install-bundle"
LOVE_BIN="$ROOT/build/runtime/love-banana"

die() { echo "ERROR: $*" >&2; exit 1; }

[ -f "$STEAM_EXE" ] || die "Purchased Balatro.exe not found at: $STEAM_EXE"
command -v python3 >/dev/null 2>&1 || die "python3 is required"

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/balatro-banana-pkg.XXXXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

echo "==> [1/4] Verifying and extracting purchased Balatro.exe (read-only source)"
python3 - "$STEAM_EXE" "$STAGE/game" <<'PYEOF'
import sys, zipfile, os, shutil
# Same validation contract as installer/balatro_setup.py (keep in sync):
# preflight caps + path/dup/type/banana-namespace rejection, streamed extract.
src, dst = sys.argv[1], sys.argv[2]
os.makedirs(dst, exist_ok=True)
MAX_ENTRIES, MAX_TOTAL = 4096, 512 * 1024 * 1024
def fail(m): sys.exit(f"Invalid Balatro archive: {m}")
with zipfile.ZipFile(src, "r") as z:
    infos = z.infolist()
    if len(infos) > MAX_ENTRIES: fail(f"{len(infos)} entries (limit {MAX_ENTRIES})")
    seen, total = set(), 0
    for i in infos:
        raw = i.filename
        if "\\" in raw or ":" in raw or "\x00" in raw: fail(f"unsafe path {raw!r}")
        parts = [p for p in raw.split("/") if p not in ("", ".")]
        if raw.startswith("/") or not parts or any(p == ".." for p in parts): fail(f"unsafe path {raw!r}")
        norm = "/".join(parts)
        if norm in seen: fail(f"duplicate path {raw!r}")
        seen.add(norm)
        if parts[0] == "banana": fail("archive carries reserved banana/ files")
        if i.create_system == 3 and ((i.external_attr >> 16) & 0o170000) not in (0, 0o100000, 0o040000):
            fail(f"non-regular entry {raw!r}")
        total += i.file_size
        if total > MAX_TOTAL: fail(f"unpacks beyond {MAX_TOTAL >> 20} MiB")
    for req in ("conf.lua", "main.lua", "game.lua", "globals.lua"):
        if req not in seen: fail(f"missing {req}")
    dst_real = os.path.realpath(dst)
    written = 0
    for i in infos:
        parts = [p for p in i.filename.split("/") if p not in ("", ".")]
        target = os.path.realpath(os.path.join(dst, *parts))
        if target != dst_real and not target.startswith(dst_real + os.sep): fail(f"unsafe path {i.filename!r}")
        if i.filename.endswith("/"):
            os.makedirs(target, exist_ok=True); continue
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with z.open(i, "r") as s, open(target, "wb") as o:
            while True:
                c = s.read(1 << 20)
                if not c: break
                written += len(c)
                if written > MAX_TOTAL: fail("unpacks beyond cap while streaming (corrupt?)")
                o.write(c)
    print(f"    Extracted {len(seen)} verified entries from {os.path.basename(src)}")
PYEOF

echo "==> [2/4] Injecting independent BananaOS compatibility layer (compat/banana/)"
mkdir -p "$STAGE/game/banana"
cp -a "$ROOT/compat/banana/"*.lua "$STAGE/game/banana/"

# Inject minimal 1-line hooks into conf.lua and main.lua (idempotent)
python3 - "$STAGE/game/conf.lua" "$STAGE/game/main.lua" <<'PYEOF'
import sys, re

conf_path, main_path = sys.argv[1], sys.argv[2]

with open(conf_path, "r", encoding="utf-8") as f:
    conf = f.read()

hook_conf = '\tpcall(function() require("banana.init").on_conf(t) end)\n'
# Match the actual hook call, not any mention of the string (CRC/seeding-safe).
if 'require("banana.init").on_conf' not in conf:
    m = re.search(r'(function\s+love\.conf\s*\(\s*t\s*\).*?)(end\s*)$', conf, re.S)
    if not m:
        sys.exit("Could not locate love.conf(t) ... end in conf.lua")
    conf = conf[:m.start(2)] + hook_conf + conf[m.start(2):]
    with open(conf_path, "w", encoding="utf-8") as f:
        f.write(conf)

with open(main_path, "r", encoding="utf-8") as f:
    main = f.read()

hook_main = '\n-- BananaOS native compatibility layer\nrequire("banana.init").on_main()\n'
if 'require("banana.init").on_main()' not in main:
    main = main + hook_main
    with open(main_path, "w", encoding="utf-8") as f:
        f.write(main)

print("    Injected 1-line hooks into conf.lua and main.lua")
PYEOF

echo "==> [3/4] Packing deterministic local archive: $OUT_ARCHIVE"
mkdir -p "$(dirname "$OUT_ARCHIVE")"
rm -f "$OUT_ARCHIVE"
python3 - "$STAGE/game" "$OUT_ARCHIVE" <<'PYEOF'
import sys, os, zipfile

src_dir, out_zip = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as z:
    for root, dirs, files in os.walk(src_dir):
        dirs.sort()
        files.sort()
        for fn in files:
            full = os.path.join(root, fn)
            if os.path.islink(full):
                sys.exit(f"Refusing to pack symlinked file: {full}")
            rel = os.path.relpath(full, src_dir).replace(os.sep, "/")
            z.write(full, rel)
print(f"    Wrote {out_zip} ({os.path.getsize(out_zip) // (1024*1024)} MiB)")
PYEOF

echo "==> [4/4] Assembling BananaOS install bundle: $BUNDLE_DIR"
rm -rf "$BUNDLE_DIR"
mkdir -p "$BUNDLE_DIR/app/bin" "$BUNDLE_DIR/ports"
cp "$OUT_ARCHIVE" "$BUNDLE_DIR/app/balatro-banana.love"
cp "$ROOT/runtime/alsoft.conf" "$BUNDLE_DIR/app/alsoft.conf"
cp "$ROOT/launcher/balatro-banana.sh" "$BUNDLE_DIR/app/launch.sh"
chmod +x "$BUNDLE_DIR/app/launch.sh"
mkdir -p "$BUNDLE_DIR/app/LICENSES"
cp "$ROOT/.cache/src/love-11.5/license.txt" "$BUNDLE_DIR/app/LICENSES/LOVE-license.txt"
cp "$ROOT/.cache/src/LuaJIT/COPYRIGHT" "$BUNDLE_DIR/app/LICENSES/LUAJIT-COPYRIGHT.txt"

if [ -x "$LOVE_BIN" ]; then
    cp "$LOVE_BIN" "$BUNDLE_DIR/app/bin/love-banana"
    chmod +x "$BUNDLE_DIR/app/bin/love-banana"
else
    echo "    NOTE: $LOVE_BIN not built yet; run scripts/build-love-runtime.sh to include it."
fi

cat > "$BUNDLE_DIR/ports/Balatro-Native.sh" <<'EOF'
#!/bin/sh
# BananaOS Native Balatro Port entry (separate from PortMaster's Balatro.sh)
exec /data/store/apps/balatro-banana/launch.sh "$@"
EOF
chmod +x "$BUNDLE_DIR/ports/Balatro-Native.sh"

sha256sum "$OUT_ARCHIVE" > "$BUNDLE_DIR/SHA256SUMS.local"
# Loud marker: this bundle contains the proprietary game and must never be
# uploaded as the Store package. The distributable payload is built by
# scripts/build-store-package.sh and contains no game files at all.
cat > "$BUNDLE_DIR/DO-NOT-UPLOAD-PROPRIETARY.txt" <<'EOF'
DO NOT UPLOAD. This bundle contains the player's proprietary Balatro game
files (balatro-banana.love) built from a purchased Steam copy.
For the BananaOS Store use scripts/build-store-package.sh output instead;
it ships runtime + compat layer only and builds the game on-device from
the player's own Balatro.exe.
EOF
echo "==> Package complete. Proprietary files remain strictly local (gitignored)."
