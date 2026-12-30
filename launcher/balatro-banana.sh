#!/bin/sh
# Native BananaOS launcher for Balatro (RG DS / RG DS Plus)
# Strict POSIX /bin/sh (BusyBox ash compatible, zero bashisms, zero PortMaster).
#
# Uses BananaOS's native /usr/lib libraries directly (patched SDL2 2.32.10,
# OpenAL 1.24.3, Mesa Panfrost 25.0.7 EGL/GLES2, ALSA 1.2.15.3, glibc 2.41).
set -u

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
APP_DIR="${BANANA_BALATRO_DIR:-$SCRIPT_DIR}"
LOVE_BIN="${BANANA_LOVE_BIN:-$APP_DIR/bin/love-banana}"
GAME_ARCHIVE="${BANANA_BALATRO_ARCHIVE:-$APP_DIR/balatro-banana.love}"
ALSOFT_CFG="${BANANA_ALSOFT_CONF:-$APP_DIR/alsoft.conf}"
SAVE_ROOT="${BANANA_BALATRO_SAVE_DIR:-/data/saves/balatro-banana}"
LOG_DIR="${BANANA_BALATRO_LOG_DIR:-/data/banana/logs}"

# Detect board model without assuming RG DS == RG DS Plus
detect_board() {
    if [ -n "${BANANA_BOARD:-}" ]; then
        printf '%s\n' "$BANANA_BOARD"
        return
    fi
    if [ -r /proc/device-tree/model ]; then
        model="$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || true)"
        case "$model" in
            *"RG DS Plus"*|*"rg-ds-plus"*|*"rgds-plus"*)
                printf 'rgds-plus\n'
                return
                ;;
            *"RG DS"*|*"rg-ds"*|*"rgds"*)
                printf 'rgds\n'
                return
                ;;
        esac
    fi
    printf 'rgds-plus\n'
}

BOARD="$(detect_board)"
export BANANA_BOARD="$BOARD"

# Panel geometry by board (DTS-verified): RG DS Plus 1024x768, original RG DS 640x480.
# dual.lua derives tile geometry from the actual window size; these defaults feed
# display.lua when the launcher is bypassed (e.g. direct love-banana runs).
if [ -z "${BANANA_PANEL_W:-}" ]; then
    if [ "$BOARD" = "rgds" ]; then BANANA_PANEL_W=640; else BANANA_PANEL_W=1024; fi
    export BANANA_PANEL_W
fi
if [ -z "${BANANA_PANEL_H:-}" ]; then
    if [ "$BOARD" = "rgds" ]; then BANANA_PANEL_H=480; else BANANA_PANEL_H=768; fi
    export BANANA_PANEL_H
fi

# Optional ephemeral diagnostic overrides (tmpfs only; never persisted on exFAT).
# NEVER sourced: /tmp is world-writable, so executing it would let any local
# process hijack the exec below. Parse an allowlist of plain KEY=value lines
# from a regular, non-symlink file owned by this uid; reject shell metachars.
if [ -f /tmp/balatro-diag.env ] && [ ! -L /tmp/balatro-diag.env ] && [ -O /tmp/balatro-diag.env ]; then
    while IFS= read -r _line || [ -n "$_line" ]; do
        case "$_line" in
            ''|'#'*) continue ;;
        esac
        _key="${_line%%=*}"
        _val="${_line#*=}"
        case "$_val" in *[!A-Za-z0-9_.:=-]*|*'$'*|*'`'*|*';'*|*'|'*|*'&'*|*' '*|*'/'*) continue ;; esac
        case "$_key" in
            BANANA_RUMBLE|BANANA_DISPLAY_MODE|BANANA_DIAG|BANANA_DIAG_MODE|BANANA_DIAG_HOST|BANANA_DIAG_QUIT_AFTER|BANANA_HALF_RES_BG|BANANA_BYPASS_CRT|BANANA_FORCE_1X|BANANA_DISABLE_MIPMAPS_1X|BANANA_VSYNC|BANANA_HAND_SCALE|BANANA_TOUR)
                eval "$_key=\$_val"
                ;;
        esac
    done < /tmp/balatro-diag.env
    unset _line _key _val
fi

# Exec paths: honour overrides only inside the app dir (host tests point them
# at build/ under the repo; a Store device must never run a binary from /tmp).
LOVE_BIN="${BANANA_LOVE_BIN:-$APP_DIR/bin/love-banana}"
case "$LOVE_BIN" in "$APP_DIR"/*) ;; *) LOVE_BIN="$APP_DIR/bin/love-banana" ;; esac
GAME_ARCHIVE="${BANANA_BALATRO_ARCHIVE:-$APP_DIR/balatro-banana.love}"
case "$GAME_ARCHIVE" in "$APP_DIR"/*) ;; *) GAME_ARCHIVE="$APP_DIR/balatro-banana.love" ;; esac
ALSOFT_CFG="${BANANA_ALSOFT_CONF:-$APP_DIR/alsoft.conf}"
case "$ALSOFT_CFG" in "$APP_DIR"/*) ;; *) ALSOFT_CFG="$APP_DIR/alsoft.conf" ;; esac

# Verify required local artifacts exist
if [ ! -x "$LOVE_BIN" ]; then
    echo "ERROR: Native LÖVE runtime not executable: $LOVE_BIN" >&2
    exit 1
fi
# NOTE: a missing $GAME_ARCHIVE is not fatal here: the Store build generates it
# on-device from the player's own Balatro.exe (see ensure_game_archive below).
if [ ! -f "$GAME_ARCHIVE" ] && [ ! -x "$APP_DIR/installer/balatro_setup.py" ] && [ ! -f "$APP_DIR/installer/balatro_setup.py" ]; then
    echo "ERROR: Packaged Balatro archive missing: $GAME_ARCHIVE" >&2
    echo "Run scripts/package-balatro.sh with your purchased Steam Balatro.exe." >&2
    exit 1
fi

# Isolated save & XDG paths (never modifies PortMaster saves or /data/home/.local/share/love)
# Refuse ".." in save/log overrides so HOME can never be redirected at a foreign tree.
case "$SAVE_ROOT$LOG_DIR" in
    *'..'*)
        echo "ERROR: BANANA_BALATRO_SAVE_DIR/LOG_DIR must not contain .." >&2
        exit 1
        ;;
esac
if ! mkdir -p "$SAVE_ROOT/data" "$SAVE_ROOT/config" 2>/dev/null; then
    echo "ERROR: cannot create save dir: $SAVE_ROOT" >&2
    exit 1
fi
mkdir -p "$LOG_DIR" 2>/dev/null || LOG_DIR="$SAVE_ROOT"
export HOME="$SAVE_ROOT"
export XDG_DATA_HOME="$SAVE_ROOT/data"
export XDG_CONFIG_HOME="$SAVE_ROOT/config"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run}"

# Do NOT override LD_LIBRARY_PATH — use BananaOS native patched SDL2 / OpenAL / Panfrost
unset LD_LIBRARY_PATH LD_PRELOAD LD_AUDIT

# Graphics: Mesa Panfrost OpenGL ES 2/3 over BananaOS native KMSDRM
export LOVE_GRAPHICS_USE_OPENGLES=1
export SDL_KMSDRM_FIRST="${BANANA_TOP:-DSI-2}"
export SDL_KMSDRM_REQUIRE_DRM_MASTER=0

DISPLAY_MODE="${BANANA_DISPLAY_MODE:-dual}"
export BANANA_DISPLAY_MODE="$DISPLAY_MODE"
if [ "$DISPLAY_MODE" = "dual" ]; then
    # Phase 2 dual-screen mode via BananaOS zero-copy GBM stacked surface (1024x1536)
    export SDL_VIDEODRIVER="offscreen"
    # BananaOS 0.8.1 gives stacked windows mouse but not keyboard focus.
    # Without this hint SDL drops joystick presses before LÖVE sees them.
    export SDL_JOYSTICK_ALLOW_BACKGROUND_EVENTS=1
    export SDL_BANANA_PANELS="stack"
    export SDL_BANANA_TOP="${BANANA_TOP:-DSI-2}"
    # run-port calls one_panel_dark top before launching ports; re-enable bottom backlight
    # cleanly for dual-screen mode without modifying system firmware/rootfs scripts.
    if [ -r /run/banana/panel-off ]; then
        # one-panel writes TWO lines (backlight path, then DRM connector for
        # bananad's follow); the re-enable must use line 1 only.
        _bl_path="$(head -n 1 /run/banana/panel-off 2>/dev/null || true)"
        rm -f /run/banana/panel-off
        # Only ever touch a real backlight path (never a caller-chosen directory).
        case "$_bl_path" in
            /sys/class/backlight/*)
                case "$_bl_path" in
                    *'..'*|*'/') ;;
                    *) [ -w "$_bl_path/bl_power" ] && echo 0 > "$_bl_path/bl_power" 2>/dev/null || true ;;
                esac
                ;;
        esac
    fi
else
    # Single-screen fallback (1024x768 top panel, bottom panel stays dark)
    export SDL_VIDEODRIVER="${SDL_VIDEODRIVER:-kmsdrm}"
    unset SDL_BANANA_PANELS
fi

# Audio: pinned 48 kHz ALSA buffer config via OpenAL Soft
if [ -f "$ALSOFT_CFG" ]; then
    export ALSOFT_CONF="$ALSOFT_CFG"
fi

# Controller: board-aware SDL_GAMECONTROLLERCONFIG for retrogame_joypad
# Verified from rk3568-anbernic-rg-ds-plus.dts + SDL2 2.32.10 evdev probe:
#   - D-pad is 4 buttons (dpup:b13, dpdown:b14, dpleft:b15, dpright:b16), NOT a hat.
#   - True SDL2 positional face buttons: a(South/B)=b0, b(East/A)=b1, x(West/Y)=b3, y(North/X)=b2.
#     compat/banana/input.lua pairs this with Nintendo glyphs + A/B confirm/cancel swap so every
#     on-screen prompt (A/B/X/Y) matches the physical button label on the handheld.
#   - RG DS Plus has ONE physical stick (omit rightx/righty/rightstick to avoid floating ADC noise).
#   - Original RG DS has TWO physical sticks (keep rightx/righty/rightstick).
if [ -z "${SDL_GAMECONTROLLERCONFIG:-}" ]; then
    if [ "$BOARD" = "rgds" ]; then
        export SDL_GAMECONTROLLERCONFIG="190000004b4800000111000000010000,retrogame_joypad,a:b0,b:b1,x:b3,y:b2,back:b8,start:b9,guide:b10,leftshoulder:b4,rightshoulder:b5,lefttrigger:b6,righttrigger:b7,leftstick:b11,rightstick:b12,dpup:b13,dpdown:b14,dpleft:b15,dpright:b16,leftx:a0,lefty:a1,rightx:a2,righty:a3,platform:Linux,"
    else
        export SDL_GAMECONTROLLERCONFIG="190000004b4800000111000000010000,retrogame_joypad,a:b0,b:b1,x:b3,y:b2,back:b8,start:b9,guide:b10,leftshoulder:b4,rightshoulder:b5,lefttrigger:b6,righttrigger:b7,leftstick:b11,dpup:b13,dpdown:b14,dpleft:b15,dpright:b16,leftx:a0,lefty:a1,platform:Linux,"
    fi
fi

# Safe compatibility defaults (rumble OFF by default until kernel joypad driver fix)
export BANANA_RUMBLE="${BANANA_RUMBLE:-off}"
export BANANA_FORCE_1X="${BANANA_FORCE_1X:-1}"
export BANANA_DISABLE_MIPMAPS_1X="${BANANA_DISABLE_MIPMAPS_1X:-1}"
export BANANA_VSYNC="${BANANA_VSYNC:-1}"

# Disable core dumps to protect exFAT storage
ulimit -c 0 2>/dev/null || true

LOG_FILE="$LOG_DIR/balatro-banana.log"

# Wait for ALSA playback device to be released by banana-ui before starting LÖVE.
# On RG DS Plus, aw88166 snd_pcm_close() takes ~600 ms while banana-ui's Sound::release()
# times out at 500 ms. If love-banana calls alcOpenDevice() while /dev/snd/pcm* is still
# held open, OpenAL Soft fails with EBUSY ("Could not open device.") and LÖVE falls back
# to silent NullAudio for the entire session.
wait_audio_free() {
    _waited=0
    while [ "$_waited" -lt 2500 ]; do
        _busy=0
        for _fd in /proc/[0-9]*/fd/*; do
            [ -L "$_fd" ] || continue
            case "$(readlink "$_fd" 2>/dev/null || true)" in
                /dev/snd/pcm*)
                    _busy=1
                    break
                    ;;
            esac
        done
        [ "$_busy" -eq 0 ] && break
        sleep 0.05 2>/dev/null || usleep 50000 2>/dev/null || sleep 1
        _waited=$((_waited + 50))
    done
    if [ "$_waited" -gt 0 ]; then
        sleep 0.05 2>/dev/null || usleep 50000 2>/dev/null || true
        printf 'balatro-banana: waited %d ms for ALSA playback device release\n' "$_waited" >> "$LOG_FILE"
    fi
}
wait_audio_free

# First launch (Store install): build balatro-banana.love on-device from the
# player's own purchased Balatro.exe. Ships with zero proprietary files.
ensure_game_archive() {
    _setup="$APP_DIR/installer/balatro_setup.py"
    [ -f "$_setup" ] || return 0
    # Reuse the archive only while both the player's source and our hooks match.
    python3 "$_setup" --app-dir "$APP_DIR" >> "$LOG_FILE" 2>&1
    _rc=$?
    if [ "$_rc" -ne 0 ]; then
        echo "ERROR: balatro-setup failed (rc=$_rc); see above. If balatro-banana.love exists it may be stale." >> "$LOG_FILE"
        if [ ! -f "$GAME_ARCHIVE" ]; then
            return 1
        fi
        echo "WARNING: continuing with existing balatro-banana.love despite setup failure" >> "$LOG_FILE"
    fi
    return 0
}
if ! ensure_game_archive; then
    echo "ERROR: game archive could not be built. Copy Balatro.exe from your purchased Steam Balatro folder into $APP_DIR (or set BANANA_BALATRO_EXE), then launch again. See $LOG_FILE" >&2
    exit 1
fi
if [ ! -f "$GAME_ARCHIVE" ]; then
    echo "ERROR: balatro-banana.love not found and could not be built. Copy Balatro.exe from your purchased Steam Balatro folder into $APP_DIR (or set BANANA_BALATRO_EXE), then launch again. See $LOG_FILE" >&2
    echo "ERROR: balatro-banana.love missing; see installer output above" >> "$LOG_FILE"
    exit 1
fi

exec "$LOVE_BIN" "$GAME_ARCHIVE" >> "$LOG_FILE" 2>&1
