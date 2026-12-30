# Balatro — Native BananaOS Port (RG DS / RG DS Plus)

An independent, native Balatro port for BananaOS (Anbernic RG DS Plus / RG DS, Rockchip RK3566/RK3568, Mesa Panfrost, DRM/KMS) built from the user's locally purchased Steam copy of Balatro.

- **Zero PortMaster dependency** (no `PortMaster` scripts, no `libs.aarch64` overrides).
- **Minimal native AArch64 LÖVE 11.5 + LuaJIT 2.1 runtime** (`love-banana`, 4.3 MB single binary) cross-compiled with BananaOS 0.6.0.1's exact Bootlin glibc 2.41 toolchain and linked directly against BananaOS `/usr/lib` (`libSDL2-2.0.so.0` with BananaOS dual-panel/KMSDRM patches, `libopenal.so.1`, `libfreetype.so.6`, `libvorbisfile.so.3`, `libtheoradec.so.2`, `libogg.so.0`, `libz.so.1`).
- **Safe vibration handling** (`BANANA_RUMBLE=off` by default on BananaOS to avoid the `rocknix-singleadc-joypad.c:989` atomic-context `mutex_lock` bug; opt-in `safe` coalescing mode for fixed kernels).
- **1 GB RAM / no-swap optimizations** (forces 1x textures *before* `Game:start_up()`, disables unnecessary 1x mipmaps, disables HTTP/crash threads, tunes LuaJIT GC).
- **Tuned 48 kHz OpenAL Soft audio** (`runtime/alsoft.conf`) matching BananaOS `bananad`.
- **Board-aware input** (strips floating right-stick axes on 1-stick RG DS Plus while preserving both sticks on 2-stick RG DS).
- **Live off-device UDP diagnostics** (`compat/banana/diag.lua` + `tools/live-diag-host.py`).
- **Architected for Phase 2 dual-screen + bottom touchscreen** (`SDL_BANANA_PANELS=stack` zero-copy GBM).
- **Proprietary game files stay strictly local and out of Git.**

## Install & Play (BananaOS Store)

1. Install **Balatro Native** (`balatrobanana`) from the BananaOS Store. The package contains **no game files** — it's the port runtime + installer only.
2. Copy **your own** `Balatro.exe` (Steam/Windows) or `Balatro.love` (macOS) into the app folder:
   - via the banana share: `balatrobanana/` next to your other ports, or
   - on-device path: `/data/store/apps/balatrobanana/`
3. Launch it from the menu. First launch builds the game on-device from your copy (takes seconds) and shows a splash screen; later launches start instantly. If you replace `Balatro.exe`, the build refreshes automatically.
4. Play: full game on the top panel, your hand in the touch strip on the bottom panel (RG DS Plus: bottom touchscreen; RG DS: bottom touchscreen too, top taps are swallowed by design). Hold **Select + Start** for 0.8 s to quit to the menu.
5. Audio: speakers/headphones both work. If you plug/unplug headphones mid-game, quit to the menu and relaunch — a running game keeps the audio device it opened at launch.

Saves live under `/data/saves/balatro-banana`, separate from the Store app. The first launch after an installer or compatibility update rebuilds the cached game from your purchased files. Keep those files in place; you don't need to wipe the port.

If controls don't respond, leave the game open and run `ssh root@HANDHELD 'python3 -uB -' < tools/gamepad-diagnose.py` from this checkout, replacing `HANDHELD` with the device address. Tap each D-pad direction when prompted. Send the output and say whether the selection moved. The script reads device and game information without grabbing the controller or opening saves.

## Quick Start (Host Build & Test)

```sh
# 1. Cross-compile native AArch64 LÖVE 11.5 + LuaJIT 2.1 runtime
./scripts/build-love-runtime.sh

# 2. Package your locally purchased Steam Balatro.exe (gitignored output)
./scripts/package-balatro.sh /home/tom/.local/share/Steam/steamapps/common/Balatro/Balatro.exe

# 3. Run all automated tests (POSIX shell, LuaJIT unit, ARM64 QEMU, desktop soak + live UDP)
./tests/run-all-tests.sh
```

## Hardware Deployment Gate

> **DO NOT deploy or execute on the RG DS Plus** until you have backed up and checked the exFAT `/data` partition while unmounted and reviewed [docs/SAFE-CAPTURE-PLAN.md](docs/SAFE-CAPTURE-PLAN.md) and [docs/COMPATIBILITY-REPORT.md](docs/COMPATIBILITY-REPORT.md).

Once authorized, deploy `build/install-bundle/app/` to `/data/store/apps/balatro-banana/` and `build/install-bundle/ports/Balatro-Native.sh` to `/data/roms/ports/Balatro-Native.sh` (completely separate from PortMaster's `Balatro.sh` and saves).
