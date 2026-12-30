#!/bin/sh
# Build the legally distributable BananaOS Store package for Balatro Native.
#
# The payload contains ONLY free/redistributable components:
#   - bin/love-banana        (LOVE 11.5 zlib + LuaJIT MIT + system libs by SONAME)
#   - compat/banana/*.lua    (our independent compatibility layer)
#   - installer/             (builds the game on-device from the player's files)
#   - launch.sh, alsoft.conf, LICENSES/, app.json, VERSION
# It contains NO Balatro code or assets. The game .love is generated on the
# player's device by installer/balatro_setup.py from their own purchased
# Balatro.exe. This script ASSERTS that (fails if any .love/.exe/.dll sneaks in).
#
# Output: build/store-package/balatro-banana-<VERSION>-bananaos-aarch64.tar.gz
#         (+ .sha256) for a GitHub release asset consumed by the Store catalog.
#
# Usage: ./scripts/build-store-package.sh [VERSION]
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
VERSION="${1:-1.0.2}"
LOVE_BIN="$ROOT/build/runtime/love-banana"
OUT_DIR="$ROOT/build/store-package"
STAGE="$OUT_DIR/balatrobanana"
ASSET="balatro-banana-$VERSION-bananaos-aarch64.tar.gz"

die() { echo "ERROR: $*" >&2; exit 1; }

[ -x "$LOVE_BIN" ] || die "love-banana missing at $LOVE_BIN (run scripts/build-love-runtime.sh)"
[ -f "$ROOT/.cache/src/love-11.5/license.txt" ] || die "LOVE license not found in .cache/src/love-11.5"
[ -f "$ROOT/assets/balatrobanana-icon.png" ] || die "original icon missing at assets/balatrobanana-icon.png (run tools/make-icon.py)"

rm -rf "$STAGE"
mkdir -p "$STAGE/bin" "$STAGE/compat/banana" "$STAGE/installer" "$STAGE/LICENSES" "$STAGE/images"

cp "$LOVE_BIN" "$STAGE/bin/love-banana"
cp -a "$ROOT/compat/banana/"*.lua "$STAGE/compat/banana/"
cp "$ROOT/installer/balatro_setup.py" "$STAGE/installer/balatro_setup.py"
cp "$ROOT/launcher/balatro-banana.sh" "$STAGE/launch.sh"
cp "$ROOT/runtime/alsoft.conf" "$STAGE/alsoft.conf"
cp "$ROOT/.cache/src/love-11.5/license.txt" "$STAGE/LICENSES/LOVE-license.txt"
cp "$ROOT/.cache/src/LuaJIT/COPYRIGHT" "$STAGE/LICENSES/LUAJIT-COPYRIGHT.txt"
cp "$ROOT/assets/balatrobanana-icon.png" "$STAGE/images/balatrobanana-icon.png"
cat > "$STAGE/LICENSES/GLSLANG-LICENSE.txt" <<'EOF'
glslang — 3-Clause BSD License

Copyright (C) 2013-2016 LunarG, Inc.
Copyright (C) 2002-2005 3Dlabs Inc. Ltd.
Copyright (C) 2017 ARM Limited.
Copyright (C) 2015-2018 Google, Inc.
Copyright (c) 2013 The Khronos Group Inc.
Copyright (c) 2002-2010 The ANGLE Project Authors.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice,
   this list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
   contributors may be used to endorse or promote products derived from
   this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE
LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.

Note: the vendored glslang tree inside the LÖVE 11.5 source tarball carries
no LICENSE file of its own; the text above is the canonical glslang
3-Clause BSD license with the copyright holders recorded in the bundled
sources. See THIRD-PARTY-NOTICES.txt.
EOF
printf '%s\n' "$VERSION" > "$STAGE/VERSION"
chmod +x "$STAGE/bin/love-banana" "$STAGE/launch.sh" "$STAGE/installer/balatro_setup.py"

# Third-party notices: full texts in LICENSES/ (LOVE-license.txt,
# LUAJIT-COPYRIGHT.txt); this file records what this specific binary
# contains, including components upstream's text does not list.
cat > "$STAGE/LICENSES/THIRD-PARTY-NOTICES.txt" <<'EOF'
Balatro Native (BananaOS) — third-party notices

bin/love-banana is a custom minimal build of LÖVE 11.5 (zlib license; full
upstream third-party text in LOVE-license.txt) with LuaJIT 2.1 statically
linked (MIT license; full text in LUAJIT-COPYRIGHT.txt, which also carries
the bundled Lua 5.1/5.2 notice). It is not an official upstream LÖVE build.

Statically linked LÖVE components not listed in LOVE-license.txt:
  - PhysicsFS (zlib): Copyright (C) Ryan C. Gordon and contributors.
  - ddsparse (zlib): Copyright (c) 2013-2023 Sasha Szpakowski.
  - glslang (3-Clause BSD): Copyright (C) 2013-2016 LunarG, Inc. and
    2002-2005 3Dlabs Inc. Ltd.; bundled sources also carry Copyright (C)
    2017 ARM Limited., Copyright (C) 2015-2018 Google, Inc.,
    Copyright (c) 2013 The Khronos Group Inc., and Copyright (c) 2002-2010
    The ANGLE Project Authors. Redistribution in binary form must reproduce
    the above notices and the BSD conditions/disclaimer.
  - WAVE decoding: LÖVE 11.5's vendored Wuff reader (no license header in
    the tarball) is NOT included in this build. Our build replaces it with
    an original RIFF/WAVE decoder (BananaOS project, zlib-style terms,
    marked altered-source per LÖVE's license). See patches/love-wave/ in
    the source repository.
  - Performance cleanup techniques in compat/banana/perf_cleanup.lua are
    adapted from the PortMaster Balatro port (nkahoang, Guandor,
    juanvillacortac), PortMaster-New, MIT License (Copyright (c) 2021
    christianhaitian and PortMaster contributors).
The mpg123 and ENet entries in LOVE-license.txt are NOT enabled in this
build (no mpg123/ENet code is present).

Dynamically linked at runtime from BananaOS /usr/lib (not redistributed
here): SDL2 (zlib), OpenAL Soft (LGPLv2.1+; system copy, unmodified),
FreeType (FTL — this product uses FreeType; see the BananaOS system
license), libvorbis/libogg (3-Clause BSD), libtheora (3-Clause BSD),
zlib (zlib license).

compat/banana/*.lua, the launcher, and installer/ are original work for
this port. No Balatro (LocalThunk) code or assets are included anywhere
in this package; the game archive is built on-device from the player's
own purchased copy. Unofficial compatibility layer; not affiliated with
or endorsed by LocalThunk or Playstack.

images/balatrobanana-icon.png is original pixel art drawn for this port
(generated by tools/make-icon.py from simple geometric shapes); it depicts
no Balatro character, logo, or artwork.

Source provenance for bin/love-banana:
  - LÖVE 11.5 release tarball love-11.5-linux-src.tar.gz,
    sha256 066e0843f71aa9fd28b8eaf27d41abb74bfaef7556153ac2e3cf08eafc874c39
  - LuaJIT git revision b82d612fe6d4d9901e63cb9fb9d7ddd201b03180
  - SDL2 2.32.10, OpenAL Soft 1.24.3, FreeType 2.14.3, libogg 1.3.6,
    libvorbis 1.3.7, libtheora 1.2.0, zlib 1.3.2 (SHA-256-pinned in
    build-love-runtime.sh; BananaOS /usr/lib copies are used on device).
EOF

# app.json "root" names the package's one folder. Do NOT use "." here: Stores
# before the root-is-its-own-folder fix resolve an app.json root from the unpack
# folder, so "." loses bin/love-banana ("Package incomplete") on current
# firmware; the named folder installs on old and patched Stores alike.
cat > "$STAGE/app.json" <<EOF
{
  "id": "balatrobanana",
  "name": "Balatro Native",
  "root": "balatrobanana",
  "dest": "/storage/.config/rocknixds/balatrobanana",
  "check": "bin/love-banana",
  "version_file": "VERSION",
  "version_match": "([0-9][0-9.]*)",
  "executable": ["launch.sh", "bin/love-banana", "installer/balatro_setup.py"],
  "keep": ["balatro-banana.love", "game-source.sha256", "Balatro.exe"],
  "launch": "launch.sh",
  "media": {"image": "images/balatrobanana-icon.png"},
  "system": "balatrobanana",
  "folder": "/storage/.config/rocknixds/apps/balatrobanana",
  "entry": "Balatro.sh",
  "ports": false
}
EOF

cat > "$STAGE/README-FIRST-LAUNCH.txt" <<'EOF'
Balatro Native needs YOUR purchased copy of Balatro (Steam/itch/GOG).

Before first launch, copy Balatro.exe from your Balatro game folder into
this app folder (same folder as launch.sh), then launch Balatro Native
from the Apps shelf. On first launch the game archive is built on this
device from your files in a few seconds. Nothing is downloaded and your
saves are yours alone. To update Balatro, replace Balatro.exe and launch
again — it rebuilds automatically.

Unofficial compatibility layer. Requires a purchased copy of Balatro.
Not affiliated with or endorsed by LocalThunk or Playstack.
EOF

# Hard legal assertions: (1) no proprietary extensions anywhere;
# (2) payload is exactly the expected-file allowlist — catches unpacked
# game trees, icons, fonts, anything not put there by the cp steps above.
_bad="$(find "$STAGE" -type f | grep -iE '\.(love|exe|dll|jkr)$' || true)"
if [ -n "$_bad" ]; then
    echo "$_bad" >&2
    die "proprietary-looking file in Store stage; refusing to package"
fi
_stage_list="$(cd "$STAGE" && find . -type f | sed 's|^\./||' | grep -v '^compat/banana/' | sort)"
_expected="$(printf '%s\n' \
    LICENSES/LOVE-license.txt \
    LICENSES/LUAJIT-COPYRIGHT.txt \
    LICENSES/GLSLANG-LICENSE.txt \
    LICENSES/THIRD-PARTY-NOTICES.txt \
    README-FIRST-LAUNCH.txt \
    VERSION \
    alsoft.conf \
    app.json \
    bin/love-banana \
    images/balatrobanana-icon.png \
    installer/balatro_setup.py \
    launch.sh | sort)"
if [ "$_stage_list" != "$_expected" ]; then
    echo "stage contents do not match allowlist:" >&2
    echo "$_stage_list" >&2
    die "payload allowlist mismatch; refusing to package"
fi
echo "==> Payload allowlist verified (exact file set + compat/banana/*.lua)"

mkdir -p "$OUT_DIR"
tar -czf "$OUT_DIR/$ASSET" -C "$OUT_DIR" balatrobanana
( CDPATH= cd -- "$OUT_DIR" && sha256sum "$ASSET" > "$ASSET.sha256" )
echo "==> Store package: $OUT_DIR/$ASSET"
echo "==> $(du -h "$OUT_DIR/$ASSET" | cut -f1)  sha256: $(cut -d' ' -f1 "$OUT_DIR/$ASSET.sha256")"
echo "==> Stage tree (payload audit):"
find "$STAGE" -type f | sort | sed "s|$STAGE/|  |"
