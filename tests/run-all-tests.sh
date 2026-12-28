#!/bin/sh
# Master automated test suite for Balatro Native BananaOS Port:
#   1. Shell syntax check (POSIX /bin/sh) on all scripts
#   2. Host LuaJIT unit & regression tests (compat/banana/*)
#   3. Reproducible local packaging from Steam Balatro.exe + git cleanliness check
#   4. ARM64 QEMU emulation tests (love-banana against BananaOS 0.6.0.1 sysroot!)
#   5. Desktop software-rendered LÖVE 11.5 full Balatro soak + live UDP telemetry test
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
SYSROOT="$ROOT/.cache/sysroot"
LOVE_ARM="$ROOT/build/runtime/love-banana"
LOVE_HOST="${BANANA_HOST_LOVE:-/home/tom/balatro-port/squashfs-root/AppRun}"
OUT="$ROOT/out/test-runs"
mkdir -p "$OUT"

echo "============================================================"
echo " [1/5] POSIX shell syntax validation"
echo "============================================================"
for shf in \
    "$ROOT/scripts/build-love-runtime.sh" \
    "$ROOT/scripts/build-store-package.sh" \
    "$ROOT/scripts/package-balatro.sh" \
    "$ROOT/launcher/balatro-banana.sh" \
    "$ROOT/tests/run-all-tests.sh" \
    "$ROOT/tools/visual-tour.sh"
do
    sh -n "$shf"
    echo "  [OK] sh -n $(basename "$shf")"
done

echo "============================================================"
echo " [2/5] Host LuaJIT unit & regression tests"
echo "============================================================"
(cd "$ROOT" && luajit tests/test_compat.lua)

echo "============================================================"
echo " [2b/5] On-device installer tests (synthetic Balatro.exe)"
echo "============================================================"
python3 "$ROOT/tests/test_installer.py"

echo "============================================================"
echo " [3/5] Reproducible packager & Git proprietary-file guard"
echo "============================================================"
"$ROOT/scripts/package-balatro.sh"
# Ensure NO proprietary or build files are untracked/staged in Git
UNSAFE="$(git -C "$ROOT" status --porcelain | grep -iE '\.(exe|love|jkr)$|Balatro\.exe' || true)"
if [ -n "$UNSAFE" ]; then
    echo "ERROR: Proprietary file visible to Git: $UNSAFE" >&2
    exit 1
fi
echo "  [OK] Git workspace contains zero proprietary files"

echo "============================================================"
echo " [4/5] ARM64 QEMU emulation tests (BananaOS 0.6.0.1 sysroot)"
echo "============================================================"
if [ -x "$LOVE_ARM" ] && [ -d "$SYSROOT/usr/lib" ] && command -v qemu-aarch64 >/dev/null 2>&1; then
    VER="$(qemu-aarch64 -L "$SYSROOT" "$LOVE_ARM" --version)"
    echo "  [OK] qemu-aarch64 love-banana --version -> $VER"

    # Run a headless ARM64 LÖVE app that executes tests/test_compat.lua inside love-banana!
    QEMU_APP="$OUT/qemu-compat-app"
    rm -rf "$QEMU_APP"
    mkdir -p "$QEMU_APP/banana"
    cp -a "$ROOT/compat/banana/"*.lua "$QEMU_APP/banana/"
    cp "$ROOT/tests/test_compat.lua" "$QEMU_APP/test_compat.lua"
    cat > "$QEMU_APP/conf.lua" <<'EOF'
function love.conf(t)
    t.modules.window = false
    t.modules.graphics = false
    t.modules.audio = false
    -- sound module stays on: WAV decoder checks use love.sound.newDecoder
    t.modules.joystick = false
    t.modules.physics = false
    t.modules.video = false
end
EOF
    # WAV fixtures for the Wuff-free WaveDecoder (patches/love-wave/):
    # 16-bit stereo, 8-bit mono, IEEE float32 mono; 0.5s each.
    python3 - "$QEMU_APP" <<'PYEOF'
import struct, sys, wave
d = sys.argv[1]
w = wave.open(d + "/tone16.wav", "wb")
w.setnchannels(2); w.setsampwidth(2); w.setframerate(44100)
w.writeframes(b"".join(struct.pack("<hh", 1000, -1000) for _ in range(22050)))
w.close()
w = wave.open(d + "/tone8.wav", "wb")
w.setnchannels(1); w.setsampwidth(1); w.setframerate(22050)
w.writeframes(bytes([128]) * 11025)
w.close()
data = b"".join(struct.pack("<f", 0.25) for _ in range(22050))
riff = (b"RIFF" + struct.pack("<I", 36 + len(data)) + b"WAVE"
        + b"fmt " + struct.pack("<IHHIIHH", 16, 3, 1, 44100, 44100 * 4, 4, 32)
        + b"data" + struct.pack("<I", len(data)) + data)
open(d + "/tonef32.wav", "wb").write(riff)
# WAVE_FORMAT_EXTENSIBLE PCM16 mono (SubFormat GUID at fmt offset 24)
pcm = b"".join(struct.pack("<h", 1000) for _ in range(22050))
guid = struct.pack("<IHH", 1, 0, 0x10) + bytes([0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71])
fmt = struct.pack("<HHIIHHHHI", 0xFFFE, 1, 44100, 44100 * 2, 2, 16, 22, 16, 4) + guid
riff = (b"RIFF" + struct.pack("<I", 4 + (8 + len(fmt)) + (8 + len(pcm))) + b"WAVE"
        + b"fmt " + struct.pack("<I", len(fmt)) + fmt
        + b"data" + struct.pack("<I", len(pcm)) + pcm)
open(d + "/toneext.wav", "wb").write(riff)
print("WAV fixtures written")
PYEOF
    cat > "$QEMU_APP/main.lua" <<'EOF'
function love.load()
    print("ARM64 LÖVE=" .. table.concat({love.getVersion()}, ".") .. " JIT=" .. tostring(jit and jit.arch or "none"))
    package.path = love.filesystem.getSource() .. "/?.lua;" .. package.path
    dofile(love.filesystem.getSource() .. "/test_compat.lua")
    -- Also verify luasocket UDP is built into love-banana
    local socket = require("socket")
    assert(socket and socket.udp, "luasocket udp missing")
    print("ARM64 luasocket UDP OK")
    -- Wuff-free WAVE decoder: format/duration/decode checks
    local function check(name, ch, depth, dur)
        local fd = assert(love.filesystem.newFileData(name), name)
        local dec = assert(love.sound.newDecoder(fd, 4096), name)
        assert(dec:getChannelCount() == ch, name .. " channels")
        assert(dec:getBitDepth() == depth, name .. " bitdepth")
        assert(math.abs(dec:getDuration() - dur) < 0.02, name .. " duration=" .. dec:getDuration())
        assert(dec:decode() ~= nil, name .. " decode")
        dec:seek(0)
        assert(dec:decode() ~= nil, name .. " seek+decode")
        print("WAV OK " .. name)
    end
    check("tone16.wav", 2, 16, 0.5)
    check("tone8.wav", 1, 8, 0.5)
    check("tonef32.wav", 1, 16, 0.5)
    check("toneext.wav", 1, 16, 0.5)
    -- minimum viable bufferSize (one stereo frame) must still make progress;
    -- sub-frame sizes are rejected by LÖVE's SoundData wrapper itself
    local tiny = assert(love.sound.newDecoder(love.filesystem.newFileData("tone16.wav"), 4))
    local chunks = 0
    while tiny:decode() ~= nil do chunks = chunks + 1; assert(chunks < 100000) end
    assert(chunks > 1000, "tiny-buffer decode made progress: " .. chunks)
    print("WAV OK tiny-buffer chunks=" .. chunks)
    love.event.quit(0)
end
EOF
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy \
        qemu-aarch64 -L "$SYSROOT" "$LOVE_ARM" "$QEMU_APP"
    echo "  [OK] ARM64 QEMU compat + LuaJIT + luasocket test passed"
else
    echo "  [SKIP] love-banana or qemu-aarch64 not available"
fi

echo "============================================================"
echo " [5/5] Desktop software-rendered Balatro soak + live UDP diag"
echo "============================================================"
if [ -x "$LOVE_HOST" ] && [ -f "$ROOT/build/balatro-banana.love" ]; then
    UDP_PORT=55119
    DIAG_JSONL="$OUT/desktop-live-diag.jsonl"
    DIAG_LOG="$OUT/desktop-diag.log"
    DIAG_CSV="$OUT/desktop-diag.csv"
    rm -f "$DIAG_JSONL" "$DIAG_LOG" "$DIAG_CSV"

    # Start host UDP collector in background
    python3 "$ROOT/tools/live-diag-host.py" \
        --bind 127.0.0.1 --port "$UDP_PORT" \
        --out "$DIAG_JSONL" --duration 35 > "$OUT/host-collector.log" 2>&1 &
    COLLECTOR_PID=$!
    sleep 0.5

    # Run Balatro in isolated temp HOME with software OpenGL + dummy audio + soak bot
    DESK_HOME="$(mktemp -d "$OUT/desk-home.XXXXXXXX")"
    set +e
    HOME="$DESK_HOME" \
    XDG_DATA_HOME="$DESK_HOME/data" \
    XDG_CONFIG_HOME="$DESK_HOME/config" \
    LIBGL_ALWAYS_SOFTWARE=1 \
    SDL_AUDIODRIVER=dummy \
    SDL_VIDEODRIVER="${SDL_VIDEODRIVER:-offscreen}" \
    BANANA_BOARD=rgds-plus \
    BANANA_RUMBLE=off \
    BANANA_FORCE_1X=1 \
    BANANA_DISABLE_MIPMAPS_1X=1 \
    BANANA_DIAG=1 \
    BANANA_DIAG_MODE=soak \
    BANANA_DIAG_SEED=BANANA1 \
    BANANA_DIAG_QUIT_AFTER=20 \
    BANANA_DIAG_INTERVAL=1 \
    BANANA_DIAG_HOST="127.0.0.1:$UDP_PORT" \
    BANANA_DIAG_LOG="$DIAG_LOG" \
    BANANA_DIAG_CSV="$DIAG_CSV" \
        timeout 45 "$LOVE_HOST" "$ROOT/build/balatro-banana.love" > "$OUT/desktop-runtime.log" 2>&1
    GAME_RC=$?
    set -e

    kill "$COLLECTOR_PID" 2>/dev/null || true
    wait "$COLLECTOR_PID" 2>/dev/null || true
    rm -rf "$DESK_HOME"

    echo "  Desktop Balatro soak exit code: $GAME_RC"
    [ "$GAME_RC" -eq 0 ] || { tail -n 30 "$OUT/desktop-runtime.log" >&2; exit 1; }
    [ -s "$DIAG_CSV" ] || { echo "ERROR: desktop diag CSV empty" >&2; exit 1; }
    [ -s "$DIAG_JSONL" ] || { echo "ERROR: live UDP telemetry JSONL empty" >&2; exit 1; }

    echo "  --- Desktop diag.log ---"
    cat "$DIAG_LOG"
    echo "  --- Desktop diag.csv (tail) ---"
    tail -n 5 "$DIAG_CSV"
    echo "  --- Host UDP packets received: $(wc -l < "$DIAG_JSONL") ---"
else
    echo "  [SKIP] Host LÖVE 11.5 runtime not found at $LOVE_HOST"
fi

echo "============================================================"
echo " ALL AUTOMATED TESTS PASSED"
echo "============================================================"
