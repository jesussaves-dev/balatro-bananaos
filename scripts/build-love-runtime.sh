#!/bin/sh
# Reproducible cross-build of a minimal, native AArch64 LÖVE 11.5 + LuaJIT 2.1
# runtime linked directly against BananaOS 0.6.0.1 system libraries.
#
# Output: build/runtime/love-banana (single self-contained AArch64 ELF binary;
#         zero bundled .so overrides; uses BananaOS's patched SDL2, OpenAL,
#         Panfrost EGL/GLES2, FreeType, libvorbisfile, zlib, and glibc 2.41).
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
CACHE="$ROOT/.cache"
SYSROOT="$CACHE/sysroot"
TOOLCHAIN="$CACHE/toolchain"
SRC="$CACHE/src"
STAGE="$CACHE/stage-aarch64"
OUT="$ROOT/build/runtime"
BR_DL="${BANANA_BR_DL:-/home/tom/BananaLinux/.buildroot/dl}"
JOBS="$(nproc 2>/dev/null || echo 4)"

die() { echo "ERROR: $*" >&2; exit 1; }

# Pinned SHA-256 for every tarball whose contents reach the shipped binary.
# Verified against the BananaLinux buildroot download cache 2026-12-28.
verify_tarball() {
    _file="$1"; _want="$2"
    [ -f "$_file" ] || die "missing tarball: $_file"
    _got="$(sha256sum "$_file" | cut -d' ' -f1)"
    [ "$_got" = "$_want" ] || die "SHA256 mismatch for $_file (got $_got, want $_want)"
}
verify_tarball "$BR_DL/sdl2/SDL2-2.32.10.tar.gz"       5f5993c530f084535c65a6879e9b26ad441169b3e25d789d83287040a9ca5165
verify_tarball "$BR_DL/openal/openal-1.24.3.tar.gz"    7e1fecdeb45e7f78722b776c5cf30bd33934b961d7fd2a11e0494e064cc631ce
verify_tarball "$BR_DL/freetype/freetype-2.14.3.tar.xz" 36bc4f1cc413335368ee656c42afca65c5a3987e8768cc28cf11ba775e785a5f
verify_tarball "$BR_DL/libogg/libogg-1.3.6.tar.xz"     5c8253428e181840cd20d41f3ca16557a9cc04bad4a3d04cce84808677fa1061
verify_tarball "$BR_DL/libvorbis/libvorbis-1.3.7.tar.xz" b33cc4934322bcbf6efcbacf49e3ca01aadbea4114ec9589d1b1e9d20f72954b
verify_tarball "$BR_DL/libtheora/libtheora-1.2.0.tar.xz" ebdf77a8f5c0a8f7a9e42323844fa09502b34eb1d1fece7b5f54da41fe2122ec
verify_tarball "$BR_DL/libzlib/zlib-1.3.2.tar.xz"      d7a0654783a4da529d1bb793b7ad9c3318020af77667bcae35f95d0e42a792f3
echo "==> Tarball SHA-256 pins verified"

[ -d "$SYSROOT/usr/lib" ] || die "BananaOS sysroot missing at $SYSROOT"
[ -x "$TOOLCHAIN/bin/aarch64-linux-gcc" ] || die "Bootlin toolchain missing at $TOOLCHAIN"
[ -d "$SRC/LuaJIT" ] || die "LuaJIT source missing at $SRC/LuaJIT"
[ -d "$SRC/love-11.5" ] || die "LÖVE 11.5 source missing at $SRC/love-11.5"

export PATH="$TOOLCHAIN/bin:$PATH"
CROSS_PREFIX="aarch64-linux-"
CC="${CROSS_PREFIX}gcc"
CXX="${CROSS_PREFIX}g++"
AR="${CROSS_PREFIX}ar"
RANLIB="${CROSS_PREFIX}ranlib"
STRIP="${CROSS_PREFIX}strip"
READELF="${CROSS_PREFIX}readelf"

mkdir -p "$STAGE/include" "$STAGE/lib/pkgconfig" "$OUT"

echo "==> [1/4] Preparing BananaOS 0.6.0.1 matching headers & pkg-config"
HDR_TMP="$CACHE/hdr-extract"
rm -rf "$HDR_TMP"
mkdir -p "$HDR_TMP"

# SDL2 2.32.10 headers
if [ ! -f "$STAGE/include/SDL2/SDL.h" ]; then
    tar -xf --no-same-owner --no-same-permissions "$BR_DL/sdl2/SDL2-2.32.10.tar.gz" -C "$HDR_TMP"
    mkdir -p "$STAGE/include/SDL2"
    cp -a "$HDR_TMP"/SDL2-2.32.10/include/*.h "$STAGE/include/SDL2/"
    # Generate minimal SDL_config.h suitable for Linux AArch64 glibc
    cp "$HDR_TMP/SDL2-2.32.10/include/SDL_config_minimal.h" "$STAGE/include/SDL2/SDL_config.h"
    cat > "$STAGE/include/SDL2/SDL_config.h" <<'EOF'
#ifndef SDL_config_h_
#define SDL_config_h_
#include "SDL_platform.h"
#include <stdarg.h>
#include <stdint.h>
#include <stddef.h>
#define HAVE_STDARG_H 1
#define HAVE_STDDEF_H 1
#define HAVE_STDINT_H 1
#define HAVE_STDIO_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRING_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_MATH_H 1
#define HAVE_M_PI 1
#define HAVE_ALLOCA_H 1
#define HAVE_SYS_TYPES_H 1
#define HAVE_SIGNAL_H 1
#define HAVE_DLOPEN 1
#define SIZEOF_VOIDP 8
#define SDL_VIDEO_DRIVER_KMSDRM 1
#define SDL_VIDEO_DRIVER_DUMMY 1
#define SDL_VIDEO_DRIVER_OFFSCREEN 1
#define SDL_VIDEO_OPENGL_EGL 1
#define SDL_VIDEO_OPENGL_ES2 1
#define SDL_AUDIO_DRIVER_ALSA 1
#define SDL_AUDIO_DRIVER_DUMMY 1
#define SDL_JOYSTICK_LINUX 1
#define SDL_HAPTIC_LINUX 1
#define SDL_THREAD_PTHREAD 1
#define SDL_TIMER_UNIX 1
#define SDL_LOADSO_DLOPEN 1
#define SDL_FILESYSTEM_UNIX 1
#endif
EOF
fi

# OpenAL 1.24.3 headers
if [ ! -f "$STAGE/include/AL/al.h" ]; then
    mkdir -p "$HDR_TMP/openal" "$STAGE/include/AL"
    tar -xf --no-same-owner --no-same-permissions "$BR_DL/openal/openal-1.24.3.tar.gz" -C "$HDR_TMP/openal" --strip-components=1
    cp -a "$HDR_TMP"/openal/include/AL/*.h "$STAGE/include/AL/"
fi

# FreeType 2.14.3 headers
if [ ! -f "$STAGE/include/freetype2/ft2build.h" ]; then
    tar -xf --no-same-owner --no-same-permissions "$BR_DL/freetype/freetype-2.14.3.tar.xz" -C "$HDR_TMP"
    mkdir -p "$STAGE/include/freetype2"
    cp -a "$HDR_TMP"/freetype-2.14.3/include/* "$STAGE/include/freetype2/"
fi

# libogg 1.3.6 headers
if [ ! -f "$STAGE/include/ogg/ogg.h" ]; then
    tar -xf --no-same-owner --no-same-permissions "$BR_DL/libogg/libogg-1.3.6.tar.xz" -C "$HDR_TMP"
    mkdir -p "$STAGE/include/ogg"
    cp -a "$HDR_TMP"/libogg-1.3.6/include/ogg/*.h "$STAGE/include/ogg/"
    cat > "$STAGE/include/ogg/config_types.h" <<'EOF'
#ifndef __CONFIG_TYPES_H__
#define __CONFIG_TYPES_H__
#include <inttypes.h>
#include <stdint.h>
typedef int16_t ogg_int16_t;
typedef uint16_t ogg_uint16_t;
typedef int32_t ogg_int32_t;
typedef uint32_t ogg_uint32_t;
typedef int64_t ogg_int64_t;
typedef uint64_t ogg_uint64_t;
#endif
EOF
fi

# libvorbis 1.3.7 headers
if [ ! -f "$STAGE/include/vorbis/vorbisfile.h" ]; then
    tar -xf --no-same-owner --no-same-permissions "$BR_DL/libvorbis/libvorbis-1.3.7.tar.xz" -C "$HDR_TMP"
    mkdir -p "$STAGE/include/vorbis"
    cp -a "$HDR_TMP"/libvorbis-1.3.7/include/vorbis/*.h "$STAGE/include/vorbis/"
fi

# libtheora 1.2.0 headers
if [ ! -f "$STAGE/include/theora/theoradec.h" ]; then
    tar -xf --no-same-owner --no-same-permissions "$BR_DL/libtheora/libtheora-1.2.0.tar.xz" -C "$HDR_TMP"
    mkdir -p "$STAGE/include/theora"
    cp -a "$HDR_TMP"/libtheora-1.2.0/include/theora/*.h "$STAGE/include/theora/"
fi

# zlib 1.3.2 headers
if [ ! -f "$STAGE/include/zlib.h" ]; then
    tar -xf --no-same-owner --no-same-permissions "$BR_DL/libzlib/zlib-1.3.2.tar.xz" -C "$HDR_TMP"
    cp "$HDR_TMP"/zlib-1.3.2/zlib.h "$STAGE/include/"
    sed 's/#ifdef Z_PREFIX/#ifdef Z_PREFIX/' "$HDR_TMP"/zlib-1.3.2/zconf.h.in > "$STAGE/include/zconf.h"
fi

rm -rf "$HDR_TMP"

# Create exact pkg-config files pointing to STAGE headers and BananaOS SYSROOT libs
write_pc() {
    name="$1"; ver="$2"; cflags="$3"; libs="$4"
    cat > "$STAGE/lib/pkgconfig/${name}.pc" <<EOF
prefix=$STAGE
includedir=$STAGE/include
libdir=$SYSROOT/usr/lib

Name: $name
Description: BananaOS 0.6.0.1 $name
Version: $ver
Cflags: $cflags
Libs: -L$SYSROOT/usr/lib $libs
EOF
}

write_pc sdl2        2.32.10 "-I$STAGE/include/SDL2 -D_REENTRANT" "-lSDL2"
write_pc openal      1.24.3  "-I$STAGE/include -I$STAGE/include/AL" "-lopenal"
write_pc freetype2   2.14.3  "-I$STAGE/include/freetype2" "-lfreetype"
write_pc ogg         1.3.6   "-I$STAGE/include" "-logg"
write_pc vorbis      1.3.7   "-I$STAGE/include" "-lvorbis -logg"
write_pc vorbisfile  1.3.7   "-I$STAGE/include" "-lvorbisfile -lvorbis -logg"
write_pc theoradec   1.2.0   "-I$STAGE/include" "-ltheoradec -logg"
write_pc zlib        1.3.2   "-I$STAGE/include" "-lz"
write_pc libmodplug  0.0.0   "" ""

echo "==> [2/4] Cross-compiling LuaJIT 2.1 (AArch64 Cortex-A55, static)"
LJ_BUILD="$CACHE/build-luajit"
rm -rf "$LJ_BUILD"
cp -a "$SRC/LuaJIT" "$LJ_BUILD"
make -C "$LJ_BUILD/src" -j"$JOBS" \
    HOST_CC="gcc" \
    CROSS="$CROSS_PREFIX" \
    TARGET_CFLAGS="-mcpu=cortex-a55 -O2 -fPIC" \
    BUILDMODE=static \
    libluajit.a
mkdir -p "$STAGE/include/luajit-2.1" "$STAGE/lib"
cp "$LJ_BUILD/src/libluajit.a" "$STAGE/lib/libluajit-5.1.a"
cp "$LJ_BUILD/src/lua.h" "$LJ_BUILD/src/lualib.h" "$LJ_BUILD/src/lauxlib.h" \
   "$LJ_BUILD/src/luaconf.h" "$LJ_BUILD/src/luajit.h" "$LJ_BUILD/src/lua.hpp" \
   "$STAGE/include/luajit-2.1/"
cat > "$STAGE/lib/pkgconfig/luajit.pc" <<EOF
prefix=$STAGE
includedir=$STAGE/include/luajit-2.1
libdir=$STAGE/lib

Name: LuaJIT
Description: LuaJIT 2.1 static for BananaOS AArch64
Version: 2.1.0
Cflags: -I$STAGE/include/luajit-2.1
Libs: $STAGE/lib/libluajit-5.1.a -lm -ldl
EOF

echo "==> [3/4] Cross-compiling LÖVE 11.5 (AArch64 Cortex-A55, static liblove + LuaJIT)"

# Replace LÖVE's vendored Wuff WAVE reader (no license text in the tarball)
# with our own RIFF decoder (patches/love-wave/, zlib-style header), and
# drop libraries/Wuff from the build. Idempotent: the Makefile.am patch is
# applied only while the Wuff block is still present.
WAVE_DIR="$SRC/love-11.5/src/modules/sound/lullaby"
cp "$ROOT/patches/love-wave/WaveDecoder.h" "$ROOT/patches/love-wave/WaveDecoder.cpp" "$WAVE_DIR/"
if grep -q "liblove_library_Wuff" "$SRC/love-11.5/src/Makefile.am"; then
    # Fail BEFORE mutating the tree if regeneration is impossible.
    command -v autoreconf >/dev/null 2>&1 || die "autoreconf required to regenerate LÖVE build files after Wuff removal"
    (cd "$SRC/love-11.5" && patch -p1 < "$ROOT/patches/love-wave/no-wuff.patch")
    echo "    Wuff removed from Makefile.am; WaveDecoder replaced"
fi
# Regenerate whenever Makefile.am is newer than the generated Makefile.in
# (covers a previous run that patched but died before autoreconf).
if [ "$SRC/love-11.5/src/Makefile.am" -nt "$SRC/love-11.5/src/Makefile.in" ]; then
    command -v autoreconf >/dev/null 2>&1 || die "autoreconf required: Makefile.am newer than Makefile.in"
    (cd "$SRC/love-11.5" && autoreconf -fi > /dev/null)
    echo "    autoreconf regenerated configure/Makefile.in"
fi

LOVE_BUILD="$CACHE/build-love"
rm -rf "$LOVE_BUILD"
mkdir -p "$LOVE_BUILD"

export PKG_CONFIG_LIBDIR="$STAGE/lib/pkgconfig"
export PKG_CONFIG_PATH="$STAGE/lib/pkgconfig"
export PKG_CONFIG_SYSROOT_DIR=""

(
    cd "$LOVE_BUILD"
    "$SRC/love-11.5/configure" \
        --host=aarch64-buildroot-linux-gnu \
        --prefix=/usr \
        --with-lua=luajit \
        --disable-sdltest \
        --enable-static \
        --disable-shared \
        --disable-rpath \
        --disable-module-physics \
        --disable-mpg123 \
        --disable-library-enet \
        CC="$CC" CXX="$CXX" AR="$AR" RANLIB="$RANLIB" \
        CPPFLAGS="-DLOVE_NO_MODPLUG -I$STAGE/include -I$STAGE/include/SDL2 -I$STAGE/include/luajit-2.1" \
        CFLAGS="-mcpu=cortex-a55 -O2" \
        CXXFLAGS="-mcpu=cortex-a55 -O2" \
        LDFLAGS="-L$STAGE/lib -L$SYSROOT/usr/lib -Wl,-rpath-link,$SYSROOT/usr/lib:$SYSROOT/lib -Wl,--as-needed -Wl,--allow-multiple-definition" \
        libmodplug_CFLAGS=" " libmodplug_LIBS=" " \
        lua_CFLAGS="-I$STAGE/include/luajit-2.1" \
        lua_LIBS="$STAGE/lib/libluajit-5.1.a -ldl -lm"
    make -j"$JOBS"
)

cp "$LOVE_BUILD/src/love" "$OUT/love-banana"
"$STRIP" --strip-unneeded "$OUT/love-banana"

echo "==> [4/4] Verifying ELF ABI & BananaOS 0.6.0.1 shared-library compatibility"
file "$OUT/love-banana"
ls -lh "$OUT/love-banana"
NEEDED="$("$READELF" -d "$OUT/love-banana" | awk '/\(NEEDED\)/ {gsub(/\[|\]/,"",$5); print $5}')"
echo "NEEDED shared libraries:"
MISSING=0
for lib in $NEEDED; do
    if [ -e "$SYSROOT/usr/lib/$lib" ] || [ -e "$SYSROOT/lib/$lib" ]; then
        echo "  [OK] $lib"
    else
        echo "  [MISSING] $lib" >&2
        MISSING=1
    fi
done
[ "$MISSING" -eq 0 ] || die "Binary depends on libraries missing from BananaOS 0.6.0.1!"
echo "==> Build succeeded: $OUT/love-banana"
