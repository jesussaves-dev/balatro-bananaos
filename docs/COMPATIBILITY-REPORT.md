# Balatro — Native BananaOS Port Compatibility & Freeze Investigation Report

**Target:** Anbernic RG DS Plus (Rockchip RK3568/RK3566, 1 GB RAM, no swap/zram, dual `1024x768` DSI panels, Mesa Panfrost 25.0.7, BananaOS 0.6.0.1 / Linux 7.2.7, Bootlin glibc 2.41)  
**Workspace:** `/home/tom/balatro-bananaos` (separate from `/home/tom/BananaLinux` and `/home/tom/balatro-port`)  
**Hardware Execution Status:** **NOT RUN ON HANDHELD** (gated on exFAT backup/check and explicit owner authorization per [SAFE-CAPTURE-PLAN.md](SAFE-CAPTURE-PLAN.md)). No hardware stability is claimed until authorized on-device validation is completed.

---

## 1. Evidence-Labeled Root-Cause Analysis of the Previous Hard Freeze

### 1.1 Leading Causal Hypothesis: Atomic-Context `mutex_lock` Deadlock in `rocknix-singleadc-joypad.c`
- **Verified (BananaOS kernel source):**
  - `/home/tom/BananaLinux/buildroot/board/rgds/kernel/rocknix-singleadc-joypad.c:1134` registers `rumble_play_effect()` via `input_ff_create_memless()`.
  - Linux's `drivers/input/ff-memless.c` invokes `play_effect()` under `spin_lock_irqsave(&dev->event_lock)` (IRQ-disabled atomic context) and from `ml_effect_timer` (softirq context).
  - `rocknix-singleadc-joypad.c:989` calls `mutex_lock(&joypad->lock)` inside `rumble_play_effect()`. The same mutex is held by `pwm_vibrator_play_work()` (`line 296`) across `pwm_apply_might_sleep()` (`line 277`), which enables the PWM vibration motor.
- **Verified (Balatro source, read-only inspection of `Balatro.exe`):**
  - `functions/common_events.lua:1153` calls `G.CONTROLLER.GAMEPAD.object:setVibration(...)` **every frame (60 Hz)** whenever `G.F_RUMBLE` is non-nil (the PortMaster rumble patch enabled `G.F_RUMBLE`, whereas stock Balatro defaults `self.F_RUMBLE = nil` in `globals.lua:25`).
- **Verified (Freeze evidence in `/home/tom/balatro-port/handheld-evidence.UHgtUYZx/freeze/`):**
  - `diag.log` stopped at `t=5.01s` (`state=HAND_PLAYED`, immediately after playing a 5-card Flush at 4x speed, when Balatro's scoring vibration spikes).
  - `memory.log` continued sampling on another CPU until `sample=29` (~15 s) with `MemAvailable = 399,952 KiB` (~391 MiB free) and flat `VmRSS = 297,644 KiB` — proving the freeze was **not** an OOM event.
  - The user observed a frozen handheld with **continuous vibration**, matching `pwm_vibrator_start()` enabling PWM right before a softirq/spinlock-vs-mutex deadlock on `joypad->lock` / `dev->event_lock`.
- **Status:** **Verified kernel driver bug in source; leading mechanistic hypothesis for the freeze.** Not yet proven on hardware as the sole cause until Stage S1 (`BANANA_RUMBLE=off`) is validated on the handheld.
- **Mitigation in this port (without modifying BananaOS firmware):** `compat/banana/rumble.lua` defaults to `BANANA_RUMBLE=off` (keeping `G.F_RUMBLE = nil` and suppressing all `setVibration()` calls). An opt-in `safe` mode (150 ms coalescing, quantization, guaranteed stop-on-exit) is implemented for future kernels once `rocknix-singleadc-joypad.c` replaces `mutex_lock` in `rumble_play_effect` with a non-sleeping lock/atomic update.

### 1.2 Secondary Verified Defects in the Previous PortMaster Runtime Stack
1. **Shadowing BananaOS's patched `libSDL2-2.0.so.0` (`ERROR: Could not restore CRTC`):**
   - **Verified (BananaOS source & rootfs):** BananaOS 0.6.0.1 ships `libSDL2-2.0.so.0.3200.10` with `0001-banana-panels.patch` (`SDL_KMSDRM_FIRST`, udev-less `/dev/input/event*` scanning, dual-panel support) and `0002-banana-zero-copy-panels.patch`. PortMaster's `LD_LIBRARY_PATH="$RUNTIME/libs.aarch64"` shadowed it with an unpatched SDL2, producing repeated `ERROR: Could not restore CRTC` in `freeze/runtime.log`.
   - **Fix in this port:** Cross-compiled `love-banana` directly against BananaOS 0.6.0.1's Bootlin glibc 2.41 toolchain and `/usr/lib` SONAMEs with **zero `LD_LIBRARY_PATH` overrides**.
2. **OpenAL Soft ALSA Buffer Underruns (`[ALSOFT] (EE) Wait timeout... buffer size too low?`):**
   - **Verified (BananaOS source & freeze log):** `bananad.c:1175-1244` pins `/run/banana/asound.conf` to `S16_LE`, stereo, `48000` Hz (`aw88166` + `banana_eq`, `rk817_hp`, `bluealsa`). `freeze/runtime.log` logged repeated OpenAL wait timeouts.
   - **Fix in this port:** `runtime/alsoft.conf` pins `drivers = alsa`, `frequency = 48000`, `periods = 4`, `period_size = 1024`, `allow-resampler = false`.
3. **Startup 2x Texture Allocation Spike on 1 GB No-Swap RAM:**
   - **Verified (Balatro source & offscreen `kernel-after-memory.txt`):** `game.lua:1009-1112` loads 2x atlases with mipmaps during `Game:start_up()`. Earlier offscreen runs triggered `panfrost_gem_shrinker_scan` and `panfrost_mmu_map` `-ENOMEM` warnings.
   - **Fix in this port:** `compat/banana/memory.lua` forces `texture_scaling = 1` *before* `Game:start_up()` (overriding saved `settings.jkr` 2x values), strips mipmaps on nearest-filtered 1x atlases, disables `F_HTTP_SCORES`/`F_CRASH_REPORTS`, and tunes LuaJIT incremental GC.
4. **RG DS Plus Single-Stick Hardware Difference:**
   - **Verified (BananaOS docs):** Original RG DS has 2 physical sticks; RG DS Plus has **1 physical stick** (`ABS_RX`/`ABS_RY` are unpopulated floating ADC channels).
   - **Fix in this port:** Board-aware `SDL_GAMECONTROLLERCONFIG` in `launcher/balatro-banana.sh` and axis filtering in `compat/banana/input.lua` strip right-stick axes on `rgds-plus` while preserving them on `rgds`.

---

## 2. Architecture & Deliverables Built

| Component | Path | Notes |
|---|---|---|
| Reproducible AArch64 LÖVE 11.5 + LuaJIT 2.1 builder | `scripts/build-love-runtime.sh` | Produces `build/runtime/love-banana` (4.3 MiB single ELF, Cortex-A55 `-O2`, Bootlin glibc 2.41). Zero bundled `.so` overrides; all 12 `NEEDED` libs verified present in BananaOS 0.6.0.1 `/usr/lib`. |
| Independent compatibility layer | `compat/banana/{init,rumble,memory,display,input,diag}.lua` | Zero PortMaster code. Injected via 1-line hooks in `conf.lua` and `main.lua` at local package time. |
| Native POSIX launcher | `launcher/balatro-banana.sh` | BusyBox `/bin/sh`, `LOVE_GRAPHICS_USE_OPENGLES=1`, `SDL_KMSDRM_FIRST=DSI-2`, `ALSOFT_CONF`, isolated `/data/saves/balatro-banana/`, board-aware controller config, Phase 2 `BANANA_DISPLAY_MODE=dual` hook. |
| Tuned OpenAL Soft config | `runtime/alsoft.conf` | 48 kHz ALSA, 4 x 1024 frames, no resampler. |
| Reproducible packager | `scripts/package-balatro.sh` | Verifies Steam `Balatro.exe`, builds gitignored `build/balatro-banana.love` + `build/install-bundle/`. |
| Host live UDP collector | `tools/live-diag-host.py` | Off-device JSONL telemetry receiver with stall detection. |
| Safe capture & backup plan | `docs/SAFE-CAPTURE-PLAN.md` | Unmounted `fsck.exfat`, backup, live UDP/dmesg/pstore, staged S0–S4 test matrix. |
| Automated test suite | `tests/test_compat.lua`, `tests/run-all-tests.sh` | POSIX `sh -n`, host LuaJIT unit tests, packager/Git guard, ARM64 QEMU emulation, desktop software-GL Balatro soak + live UDP round-trip. |

---

## 3. Automated Verification Results (Verified on Host & ARM64 Emulation)

| Test Suite | Status | Verified Metrics |
|---|---|---|
| POSIX shell syntax (`sh -n`) | **PASS** | 4/4 shell scripts clean |
| Host LuaJIT unit & regression (`tests/test_compat.lua`) | **PASS** | 39/39 assertions passed (rumble off/safe coalescing, pre-startup 1x override, single/dual layout + touch mapping, RG DS vs RG DS Plus stick handling, JSON encoding) |
| Reproducible packaging & Git guard | **PASS** | 304 verified entries packaged into `build/balatro-banana.love` (54 MiB); 0 proprietary files visible to Git |
| ARM64 QEMU emulation (`qemu-aarch64 -L .cache/sysroot build/runtime/love-banana`) | **PASS** | `LOVE 11.5 (Mysterious Mysteries)`, `JIT=arm64`, 39/39 compat tests passed, `luasocket` UDP verified against BananaOS 0.6.0.1 `/usr/lib` |
| Desktop software-GL Balatro soak + live UDP telemetry | **PASS** | Exit code `0`, 20 s seeded run (`BANANA1`), played 2 full hands (`actions=7, hands=2, errors=0`), texture memory flat at **33,603 KiB (32.8 MiB)** vs 45.75 MiB previously (-28%), **33 live UDP packets** received by `tools/live-diag-host.py` |

### What Remains Unverified (Requires Authorized Hardware Testing)
- Real Panfrost Mali-G52 GLES2 shader compilation and frame pacing on RG DS Plus (`1024x768` KMSDRM).
- Real `aw88166` / `rk817_hp` / `bluealsa` ALSA audio stability with `runtime/alsoft.conf`.
- Confirmation that `BANANA_RUMBLE=off` + native `love-banana` eliminates the hard freeze across multi-blind / 10+ minute handheld play.
- Lid suspend/resume behavior (`bananad`) and clean return to `banana-ui`.

---

## 4. Phase 2 Dual-Screen & Touchscreen Readiness

`compat/banana/display.lua` and `launcher/balatro-banana.sh` already abstract single (`1024x768`, `SDL_VIDEODRIVER=kmsdrm`) vs dual (`1024x1536`, `SDL_VIDEODRIVER=offscreen`, `SDL_BANANA_PANELS=stack` zero-copy GBM) layouts and Goodix touch coordinate mapping (`display.map_touch(x, y)`). Dual-screen UI splitting (top: playfield/jokers/blinds; bottom: hand/deck/run info + touch) is intentionally deferred until Stage S1 & S2 confirm single-screen stability on hardware.
