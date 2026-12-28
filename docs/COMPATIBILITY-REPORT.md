# Balatro — Native BananaOS Port Compatibility & Freeze Investigation Report

**Target:** Anbernic RG DS Plus (Rockchip RK3568/RK3566, 1 GB RAM, no swap/zram, dual `1024x768` DSI panels, Mesa Panfrost 25.0.7, BananaOS 0.6.0.1 / Linux 7.2.7, Bootlin glibc 2.41)  
**Workspace:** `/home/tom/balatro-bananaos` (separate from `/home/tom/BananaLinux` and `/home/tom/balatro-port`)  
**Hardware Execution Status:** **STAGE S0, S1a, S1b, AND S2 QUALIFIED ON RG DS PLUS** (authorized by owner with `BANANA_RUMBLE=off`, zero kernel/firmware changes, zero mounted-fs repair).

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
- **Status:** **Verified kernel driver bug in source; strongly corroborated by Stage S1b & S2 hardware runs (`BANANA_RUMBLE=off` completed 16 hands / 180 s with zero freezes and zero vibration), though a direct A/B re-trigger on unpatched kernel was intentionally NOT performed to avoid another hard freeze.**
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

### 3.1 Real RG DS Plus Hardware Qualification Results (`BananaOS 0.6.0.1-exp-pr429-18768e24-20261207`, Linux `7.2.7-banana`)

| Stage | Config | Result | Verified Hardware Metrics |
|---|---|---|---|
| **S0: Runtime & ABI** | Deployed `/data/store/apps/balatro-banana/` + `/data/roms/ports/Balatro-Native.sh` | **PASS** | `love-banana --version` -> `LOVE 11.5 (Mysterious Mysteries)`. `ldd` resolved all 12 dependencies directly to `/usr/lib64/` & `/lib64/` (zero `LD_LIBRARY_PATH` overrides). |
| **S1a: Offscreen Panfrost + ALSA** | `SDL_VIDEODRIVER=offscreen`, `BANANA_RUMBLE=off`, live UDP + `dmesg -w` | **DIAGNOSTIC FINDING (OOM at 4 s)** | Uncapped offscreen rendering ran at **272–333 FPS** (no vblank), growing Panfrost `Shmem` by ~70 MiB/s (`101 -> 379 MiB` in 4 s) until OOM-kill (`rc=137`). Explains earlier offscreen memory-exhaustion runs. Zero `CRTC` or `[ALSOFT]` errors; live UDP & `dmesg` capture worked. |
| **S1b: 90 s Real Display (KMSDRM)** | Launched via `banana-ui` -> `run-port`, `BANANA_RUMBLE=off`, seeded `BANANA1` soak, live UDP + `dmesg -w` | **PASS** | **96 s wall / 90.04 s gameplay**, exit status `0`, **21 actions / 8 hands / 0 errors / 0 freezes**. `MemAvailable` flat at **427–432 MiB**, `Shmem` flat at **86–87 MiB**, `VmRSS` 284–290 MiB, `tex` flat at **32.8 MiB**, 25–28 FPS. Zero `CRTC` errors, zero `[ALSOFT]` timeouts, zero Panfrost warnings. `banana-ui` restored both panels in `71 ms` (`0 retries`). |
| **S2: 180 s Extended Real Display** | Same as S1b with `CRT=0, bloom=0` defaults, `BANANA_RUMBLE=off`, live UDP + `dmesg -w` | **PASS** | **183 s wall / 180.06 s gameplay**, exit status `0`, **41 actions / 16 hands / 0 errors / 0 freezes / 0 stall alerts**. Peak RSS dropped **34 MiB** (`308 -> 274 MiB`), `MemAvailable` flat at **446–456 MiB**, `Shmem` flat at **87 MiB**, `tex` flat at **32.8 MiB**, steady **28–29 FPS**. Post-exit `MemAvailable` returned to **774 MiB** (`Shmem` 12.1 MiB, 100% reclaimed). Zero `CRTC` errors, zero `[ALSOFT]` timeouts, zero Panfrost/kernel errors. `banana-ui` restored in `72 ms` (`0 retries`). |

### What Remains Unverified on Hardware
- Extended manual human play (30+ minutes across late-ante jokers/boss blinds) with physical gamepad inputs (`retrogame_joypad`), verifying `F_SWAP_AB_BUTTONS` preference and absence of floating right-stick interference.
- Headphone jack (`rk817_hp`) and Bluetooth (`bluealsa`) audio handoff during active gameplay.
- Lid suspend/resume (`bananad` `SW_LID`) mid-run and resume stability.
- Stage S3 (`BANANA_RUMBLE=safe`) — intentionally deferred until BananaOS fixes `mutex_lock` in `rocknix-singleadc-joypad.c:989`.
- Stage S4 (Phase 2 dual-screen `SDL_BANANA_PANELS=stack` + Goodix bottom touchscreen).

---

## 4. Phase 2 Dual-Screen & Touchscreen Readiness

`compat/banana/display.lua` and `launcher/balatro-banana.sh` already abstract single (`1024x768`, `SDL_VIDEODRIVER=kmsdrm`) vs dual (`1024x1536`, `SDL_VIDEODRIVER=offscreen`, `SDL_BANANA_PANELS=stack` zero-copy GBM) layouts and Goodix touch coordinate mapping (`display.map_touch(x, y)`). Dual-screen UI splitting (top: playfield/jokers/blinds; bottom: hand/deck/run info + touch) is intentionally deferred until Stage S1 & S2 confirm single-screen stability on hardware.

## 8. Post-S2 Manual Hardware Testing: Audio, D-Pad & Nintendo Layout Fixes

Manual playtesting of `Balatro-Native` on the RG DS Plus identified three usability defects. Each was traced to its verified root cause, fixed in the native port, and verified via automated tests + on-device probes.

### 8.1 No Audible Sound or Music
- **Verified Root Cause:**
  - `banana-ui`'s `Sound::release(true)` (`ui/src/sound.cpp:131`) waits at most **500 ms** (`100 × 5 ms`) for its audio thread to close ALSA before launching a port.
  - On the RG DS Plus, after menu click/launch sounds play (`ready` + `insert` + 150 ms tail), `snd_pcm_close()` on the `aw88166` speaker amplifiers takes **~600 ms** (`ui/src/sound.h:5-6`).
  - `banana-ui.log` on manual launch confirmed the timeout (`game start: the menu let go in 570 ms (the sound device 507 ms)`), and `balatro-banana.log` recorded `Could not open device.` (`alcOpenDevice(NULL)` -> ALSA `EBUSY`), causing LÖVE 11.5 to silently fall back to `NullAudio` for the entire session.
  - Mixer (`amixer` AW88166 attenuation `0` = 100% volume), `/etc/asound.conf` (`banana_eq` -> `hw:1` @ 48 kHz S16_LE), and `settings.jkr` (`volume=50, music_volume=100, game_sounds_volume=100`) were all healthy.
- **Fix:**
  - Added `wait_audio_free()` in `launcher/balatro-banana.sh` before `exec "$LOVE_BIN"`: polls `/proc/[0-9]*/fd/*` for any `/dev/snd/pcm*` handle (up to 2.5 s at 50 ms intervals; 0 ms overhead when already free).
  - Replaced deprecated `hrtf = false` with `stereo-encoding = basic` in `runtime/alsoft.conf` (eliminating OpenAL Soft 1.24.3 deprecation warning).
  - Added `audio_sources` (`love.audio.getActiveSourceCount()`) to `compat/banana/diag.lua` live telemetry.
- **Verified Evidence:**
  - On-device `wait_audio_free` race test detected a held `/dev/snd/pcm*` FD and waited 450 ms until release.
  - On-device 30 s and 12 s real-display KMSDRM runs logged **zero** `Could not open device.` or `[ALSOFT]` warnings, and live UDP telemetry confirmed `audio_sources: 7–11` active sources during gameplay.
  - **Pending manual confirmation:** Audible speaker output when launched manually from `banana-ui` immediately after menu click sounds.

### 8.2 Non-Functional D-Pad
- **Verified Root Cause:**
  - `rk3568-anbernic-rg-ds-plus.dts` (`sw1..sw4`) and the on-device SDL2 2.32.10 probe (`retrogame_joypad`: `axes=4, buttons=17, hats=0`) proved the D-pad is wired as **4 buttons** (`BTN_DPAD_UP/DOWN/LEFT/RIGHT` -> `b13/b14/b15/b16`), not a hat (`h0.*`).
  - `launcher/balatro-banana.sh` had exported `SDL_GAMECONTROLLERCONFIG` with `dpup:h0.1,dpdown:h0.4,dpleft:h0.8,dpright:h0.2`, overriding SDL2's built-in mapping and breaking all D-pad navigation.
- **Fix:**
  - Updated `SDL_GAMECONTROLLERCONFIG` in `launcher/balatro-banana.sh` to `dpup:b13,dpdown:b14,dpleft:b15,dpright:b16` while continuing to omit `rightx`/`righty`/`rightstick` on 1-stick `rgds-plus` (and preserving them on 2-stick `rgds`).
- **Verified Evidence:**
  - On-device SDL2 probe with `launch.sh`'s exact `SDL_GAMECONTROLLERCONFIG` confirmed `dpup -> button 14`, `dpdown -> button 15`, `dpleft -> button 16`, `dpright -> button 17`, `leftx -> axis 1`, `lefty -> axis 2`, and `rightx/righty/rightstick -> nil`.
  - **Pending manual confirmation:** Physical D-pad + left stick independent navigation in Balatro menus and gameplay.

### 8.3 Xbox Layout & Button Prompts Instead of Nintendo ABXY
- **Verified Root Cause:**
  - **Both visual and input mapping:**
    1. Balatro's `Controller:get_console_from_gamepad()` (`engine/controller.lua:116`) only matches Nintendo patterns (`Wii`, `SNES`, `Switch`, `Joy-Con`) and defaulted `"retrogame_joypad"` to `'Xbox'` (row `y=0` of `gamepad_ui.png`).
    2. `rk3568-anbernic-rg-ds-plus.dts` wires `BTN_SOUTH` (`b0`) = physical **B** (bottom), `BTN_EAST` (`b1`) = physical **A** (right), `BTN_NORTH` (`b2`) = physical **X** (top), `BTN_WEST` (`b3`) = physical **Y** (left).
    3. `globals.lua:501` constructs `G.button_mapping` at file load time *before* `love.load()`, so setting `G.F_SWAP_AB_BUTTONS` later without also updating `G.button_mapping` left physical button actions out of sync with button pips.
- **Fix:**
  - Set true SDL2 positional face button mapping in `launcher/balatro-banana.sh`: `a:b0,b:b1,x:b3,y:b2` (South=B, East=A, West=Y, North=X).
  - Updated `compat/banana/input.lua` & `init.lua` to default `rgds-plus` / `rgds` to `console_glyphs="Nintendo"`, `swap_ab=true`, `swap_xy=false`, register `"retrogame_joypad"` in `G.ARGS.gamepad_patterns.Nintendo`, hook `Controller.get_console_from_gamepad` before `Game:start_up()`, and explicitly update `G.button_mapping` in lockstep with `G.F_SWAP_AB_PIPS`:
    - Physical **A** (East, `b1`) -> Confirm (`a`) -> Nintendo **`A`** glyph (row 2, col 1)
    - Physical **B** (South, `b0`) -> Cancel (`b`) -> Nintendo **`B`** glyph (row 2, col 0)
    - Physical **Y** (West, `b3`) -> Play Hand (`x`) -> Nintendo **`Y`** glyph (row 2, col 2)
    - Physical **X** (North, `b2`) -> Discard (`y`) -> Nintendo **`X`** glyph (row 2, col 3)
- **Verified Evidence:**
  - Verified exact glyphs in `resources/textures/2x/gamepad_ui.png` row 2 (`B`, `A`, `Y`, `X`).
  - 56/56 unit tests passed on host LuaJIT and ARM64 QEMU, including `G.button_mapping` lockstep and `GAMEPAD_CONSOLE == "Nintendo"` checks.
  - **Pending manual confirmation:** On-screen Nintendo prompts and matching physical A/B/X/Y behavior during human play on the RG DS Plus.

---

## 9. Phase 2 — Native Dual-Screen & Touchscreen Integration (`feat/dual-screen`)

Developed on a separate branch (`feat/dual-screen`) preserving the stable single-screen implementation on `main` (`afedf07`) and retaining `BANANA_DISPLAY_MODE=single` as an instant runtime fallback.

### 9.1 Dual-Screen Architecture (`compat/banana/dual.lua` + `launcher/balatro-banana.sh`)
- **Display & Scanout:** Uses BananaOS's native zero-copy EGL-on-GBM stacked dual-panel surface (`SDL_VIDEODRIVER=offscreen`, `SDL_BANANA_PANELS=stack`, `SDL_BANANA_TOP=DSI-2`, `1024x1536` total). Confirmed via `SDL_BANANA_TRACE=1`: `[bananapanels] EGL on GBM: 0 (ok)`, `gbm surface 1024x1536`, zero-copy CRTC page-flips on both `DSI-2` (top) and `DSI-1` (bottom).
- **Backlight Restoration Without Firmware Changes:** `/usr/libexec/banana/run-port` invokes `one_panel_dark top` before starting ports. When `BANANA_DISPLAY_MODE=dual`, `launcher/balatro-banana.sh` reads and clears `/run/banana/panel-off` and writes `0` to `<backlight>/bl_power`, re-enabling the bottom panel cleanly without modifying rootfs or firmware.
- **Unified Coordinate-Space Layout (`1024x1536` -> `22 x 33.0` tiles at `46.55 px/tile`):**
  - Overrides `main.lua:325`'s portrait clamp (`if w/h < 1 then h = w/1 end`) and lifts `Controller:get_cursor_collision()`'s Y-bounds cull from `11.5` to `33.0` tiles so all native animations, card physics, particles, D-pad focus, and touchscreen hit-testing work seamlessly across the physical hinge (`y = 16.5` tiles / `768 px`).
  - **Top Screen (`y = 0..768 px`, tiles `0.0..16.5`) — Inventory & Scoring:**
    - `G.HUD` + `G.HUD_blind` (Blind requirement, Round Score, Chips × Mult scoring animations, Hands, Discards, Money `$`, Ante, Round, Run Info, Options) centered in the top-left column (`G.ROOM_ATTACH`).
    - `G.jokers` across the top row (`y=0.55`, centred between the HUD column and the right edge), drawn at `1.45x` so Joker art reads at handheld distance; `G.consumeables` (`1.2x`) and `G.deck` along the top screen's bottom-right corner; the discard pile is offscreen (vanilla never shows it during play).
    - `G.play` (`y=6.3`) centred below Jokers and beside Chips × Mult so played hands fly up across the hinge for scoring.
    - `G.HUD_tags` on top-screen bottom-right; card descriptions (`h_popup`) open below Jokers and above consumables and hand cards, offset by the card's drawn scale, so no popup crosses the hinge.
    - Main Menu: `G.SPLASH_LOGO` + `G.title_top` centered on the top screen.
  - **Bottom Touchscreen (`y = 768..1536 px`, tiles `16.5..33.0`) — Gameplay & Touch Controls:**
    - **Top-Card Strip:** a bar just below the hinge drawn as a vanilla UIBox (rounded panels, Balatro's fonts and colours, `b_jokers` / `b_stat_consumables` labels with counts) giving touch selection of every top-screen Joker and consumable, then contextual `<` / `>` reorder, `USE` (checked with `can_use_consumeable()`), `SELL $X`, deselect, and `RUN INFO` / `OPTIONS`. It is rebuilt only when its contents change.
    - **Enlarged Playing Hand (`G.hand`):** `19.6` tiles wide across the bottom screen with cards drawn at `1.5x` (`BANANA_HAND_SCALE`, vanilla `0.95x`), returning to `0.95x` when played to `G.play`, `1.19x` in hand-fanning packs (Arcana/Spectral/Celestial).
    - **Booster Packs:** pack cards are built at `1.6x` vanilla size (`G.CARD_W`/`G.CARD_H` scaled only while the pack UI is created) on the bottom screen.
    - **Action & State Interfaces:** `G.buttons` (Play Hand / Sort / Discard), `G.shop`, `G.blind_select`, `G.round_eval`, `G.booster_pack` (with fanned hand above it), `G.MAIN_MENU_UI`, `G.PROFILE_BUTTON`, and all `G.OVERLAY_MENU` modals (Options, Run Info, Collection, Deck View, New Run, Game Over) are anchored to `G.BANANA_BOTTOM_ATTACH` on the bottom touchscreen.
  - **Touchscreen Input Bridge:** Supports both SDL2 synthesized mouse-from-touch (`love.mousepressed` with `touch=true`) and raw `love.touch.getTouches()` fallback in case `SDL_VIDEODRIVER=offscreen` delivers `SDL_FINGER*` without mouse synthesis, using BananaOS's `BP_MapTouch` bottom-panel mapping (`y ∈ [768, 1536]`).

### 9.2 Static Top-Screen & GPU Rendering Investigation (Verified Hardware A/B Benchmark)
- **Investigation Findings:** On the top screen, `G.SPLASH_BACK` (swirling vortex), `G.jokers` (sinusoidal float/tilt), `G.HUD_blind` (animated boss chip), and `hand_text_area` (flame shader) animate continuously; freezing the top screen into a static FBO would halt those animations. Profiling Panfrost fill-rate at `1024x1536` (`1.57M px`) showed the dominant bottleneck is **full-screen fragment shaders**: (1) `G.SPLASH_BACK` swirling vortex, and (2) Balatro's unconditional `G.SHADERS['CRT']` post-process blit even when `CRT == 0` and `bloom <= 1`.
- **Implemented Zero-Allocation Optimizations:**
  1. `BANANA_HALF_RES_BG=1` (default): Renders the low-frequency `G.SPLASH_BACK` swirl to a reusable `512x768` canvas upscaled with bilinear filtering (`4×` fewer background fragment invocations; 1:1 native sharpness preserved on all cards, text, and UI).
  2. `BANANA_BYPASS_CRT=1` (default): Zero-allocation `love.graphics.setShader` guard skips `G.SHADERS['CRT']` during the final `G.CANVAS` blit whenever `CRT == 0` and `bloom <= 1`.

### 9.3 Verified Hardware & Automated Test Results (Phase 2)

| Stage / Test | Configuration | Result | Verified Metrics |
|---|---|---|---|
| **Automated Suite (5 stages + dual soak)** | `sh -n`, LuaJIT host + ARM64 QEMU (`love-banana`), packager, desktop single & dual (`1024x1536`) soak | **PASS** | **92/92 unit tests** (host + ARM64 QEMU), 0 proprietary files in Git, desktop dual soak exit `0` (`2` hands, `0` errors). |
| **D2: 25 s Dual Unoptimized (RG DS Plus)** | `1024x1536`, `half_res_bg=0`, `bypass_crt=0`, `BANANA_RUMBLE=off` | **PASS** | Mean **14.9 FPS** (13–15), `MemAvailable` 387–411 MiB, `Shmem` 115–130 MiB, `tex` **51.8 MiB**, `audio_sources` 6–10. |
| **D1: 25 s Dual Optimized (RG DS Plus)** | `1024x1536`, `half_res_bg=1`, `bypass_crt=1`, `BANANA_RUMBLE=off` | **PASS** | Mean **44.5 FPS** (36–50 — **3.0× speedup**), `MemAvailable` 406–423 MiB, `Shmem` 116–123 MiB, `tex` **43.3 MiB** (`-8.5 MiB`), `audio_sources` 6–11. |
| **D3: 120 s Extended Dual Soak (RG DS Plus)** | `1024x1536`, optimized, `BANANA_RUMBLE=off`, seeded `BANANA1` | **PASS** | **124 s wall / 120.01 s gameplay**, exit `0`, **29 actions / 11 hands / 3 runs / 0 errors / 0 freezes**. Mean **44.4 FPS** (median 45.0), `MemAvailable` flat **396–414 MiB**, `Shmem` **116–123 MiB**, `VmRSS` **276–283 MiB**, `tex` flat **43.3 MiB**, `audio_sources` 5–12. Zero CRTC/Panfrost/OOM errors; `banana-ui` restored in **53 ms (0 retries)**. |
| **D4: 15 s Single-Screen Fallback (RG DS Plus)** | `BANANA_DISPLAY_MODE=single`, `1024x768`, `kmsdrm` | **PASS** | Exit `0`, 5 actions / 1 hand / 0 errors, mean **27.2 FPS**, `MemAvailable` 411–428 MiB, `audio_sources` 6–11, `banana-ui` restored in **53 ms**. |
| **V1: Visual tour, layout redesign (RG DS Plus)** | `tools/visual-tour.sh`-equivalent run on the device, dual, seeded `BANANA1` | **PASS** | 20/20 states captured (`out/visual/device/`), exit `0`, 0 errors: menu, blind select, hand, scoring, round eval, shop, Arcana/Buffoon/Standard packs, selected Joker/consumable, options, run info, deck view, game over. |
| **V2: Interleaved A/B soak, layout redesign (RG DS Plus)** | 4 × 120 s, baseline `dff8f3e` and new build alternated (base, new, base, new), same save dir, seed and device state | **PASS (−1.2 FPS)** | Baseline **42.4 / 42.7** mean (median 43–44); new **41.4 / 41.3** mean (median 42), min 32–33 for both. The gap is in `SELECTING_HAND` (43.3 → 41.4), where the larger hand and Joker cards add fill; shop and round eval equal. 0 errors, clean quits. The same-day baseline is below D3's 44.4, so device state accounts for part of the distance to 44. |
| **Unit tests (host)** | `luajit tests/test_compat.lua` | **PASS** | **115/115**, including the new layout, popup clamps, strip, pack scaling and `ROOM.T.h` lifts. |

### 9.4 Remaining Limitations & Pending Manual Hardware Confirmation
- **Pending manual human confirmation on RG DS Plus:**
  1. Physical Goodix GT911 touchscreen responsiveness, tap accuracy, and drag-to-reorder ergonomics on the enlarged bottom-screen hand.
  2. Contextual top-card bar usability (`J1..Jn`, `C1..Cn`, `<`, `>`, `USE`, `SELL`, `RUN INFO`, `OPTIONS`) and consumable card targeting in live gameplay.
  3. Visual alignment and readability across all states (Main Menu, Blind Select, Playing Hand, Scoring across the hinge, Round Eval, Shop, Booster Packs, Options/Run Info overlays).
  4. Physical speaker audio + D-pad/analog + Nintendo ABXY prompts in dual-screen mode.
- **Known Limitations:**
  - `BANANA_RUMBLE` remains `off` pending the upstream/BananaOS kernel fix for `rocknix-singleadc-joypad.c:989`.
  - Original 2-stick RG DS (which has two touchscreens) is not hardware-tested here; `dual.lua` targets the single-touchscreen RG DS Plus bottom panel (`BP_MapTouch`).
  - In the Standard pack the hand is not shown (vanilla behaviour).
  - About 1.2 FPS below the baseline in hand selection (V2); not removed without giving up the larger cards.

### 9.5 Layout Redesign & Final Polish: Screenshots
`tools/visual-tour.sh <out> [dual|single]` drives a seeded run through 25 states (`BANANA_TOUR`, `compat/banana/tour.lua`, inert otherwise) and writes one PNG per state.
- Initial layout redesign (`28c97c6`): before (`dff8f3e`) in `out/visual/before/`, after in `out/visual/after/`, RG DS Plus in `out/visual/device/`.
- Final UI & usability polish (desktop verified; hardware confirmation pending):
  - Before (`28c97c6` + menu/overlay tour states): `out/visual/polish-before/` (25 shots).
  - After (iteration 1 -> iteration 2 final): `out/visual/polish-after-it1/` -> `out/visual/polish-after-final/` (25 shots, exit 0, 0 errors).
  - Single-screen fallback after polish: `out/visual/polish-single-after/` (25 shots, exit 0, 0 errors — vanilla single-screen layout preserved).
  - Completed fixes in the polish pass:
    - Redesigned `create_UIBox_main_menu_buttons` as a balanced 2-row handheld bottom-screen menu (`PLAY` / `COLLECTION`, `OPTIONS` / `QUIT` / Language) with a centered, scaled `Profile` pill (`1.35x`).
    - Scaled bottom-screen overlays (`Profile Select`, `Settings`, `Collection`, `Collection` card grids, `New Run / Deck Select`, `Options`, `Run Info` + tabs, `Game Over`) while preserving full-width `Deck View` and backdrop dim layers.
    - Removed `UIBox_dyn_container`'s 30-tile vertical tail in dual mode so `Shop`, `Blind Select`, `Round Eval`, and all 5 Booster Pack banners end cleanly with rounded borders and zero lower-screen overflow.
    - Scaled `Shop` (`1.24x`) and `Blind Select` (`1.24x`, uniform card height) to fill the bottom touchscreen, nudged shop price tags clear of enlarged booster packs, and centered non-hand booster packs vertically.
    - Hid the overlapping side `use_button` on top-screen Jokers/Consumables (operated via the bottom touch strip) and offset `USE`/`SELECT` below enlarged booster pack cards.
    - Hooked `Card:collides_with_point` with a zero-allocation scratch rect so enlarged cards and Jokers (`VT.scale > 1.01`) match their visible drawn bounds for touch and cursor hit-testing.

## 10. Free Store Distribution: On-Device Build, Hardening & Licensing Gates (2026-12-28)

### 10.1 Distribution design (no proprietary payload)
The Store package (`scripts/build-store-package.sh`, asset `balatro-banana-<VERSION>-bananaos-aarch64.tar.gz`) ships **only** free components: `bin/love-banana`, `compat/banana/*.lua`, `installer/balatro_setup.py`, `launch.sh`, `alsoft.conf`, `LICENSES/`, `app.json`, `VERSION`. Zero Balatro code/assets. The builder fails closed on (a) any `.love/.exe/.dll/.jkr` file and (b) any deviation from the exact expected-file allowlist. `app.json` `keep` preserves the on-device-built `balatro-banana.love`, its stamp, and the player's `Balatro.exe` across Store updates. The local sideload bundle from `scripts/package-balatro.sh` DOES contain the game and is marked `DO-NOT-UPLOAD-PROPRIETARY.txt` — never upload it.

On first launch (and whenever the source changes) the launcher runs `installer/balatro_setup.py`, which builds `balatro-banana.love` on-device from the player's own purchased files (`Balatro.exe` fused zip, `.love`, or unpacked folder; search incl. app dir, `/data/balatro/`, PortMaster paths, `BANANA_BALATRO_EXE`). Runs are serialized with `flock`, temp files are per-PID, writes are atomic (`os.replace`), and failures exit loudly (2 no-source / 3 invalid / 4 I/O) — the launcher never silently runs a stale archive without an `ERROR` log line. Source-change detection: mtime fast path, then SHA-256 stamp (`game-source.sha256`).

### 10.2 Security hardening applied this pass
- Zip handling (installer + host packager, same contract): preflight rejection of absolute/drive/backslash/`..`/`.` paths, duplicates, non-regular entries (symlink/hardlink/device unix modes), and the reserved `banana/` namespace; 4096-entry / 512 MiB caps enforced in preflight AND during streamed extraction. Folder sources: caps enforced, symlinks refused. Symlinked files refused at pack time.
- Launcher: `/tmp/balatro-diag.env` is parsed with a strict allowlist (regular file, not symlink, owned by caller; fixed key set; values exclude `/ $ \` ; | &` and whitespace) — never sourced. Exec-path overrides (`LOVE_BIN`, game archive, `ALSOFT_CFG`) are honoured only under the app dir. `LD_PRELOAD`/`LD_AUDIT` unset. Panel-off writes restricted to `/sys/class/backlight/*` without `..`. Save/log dir overrides refuse `..`; save-dir creation failure is fatal.
- Runtime build: SHA-256 pins for all seven tarballs from the BananaLinux buildroot cache (verified 2026-12-28), fail-closed before extraction; tarballs extracted with `--no-same-owner --no-same-permissions`. (LuaJIT/LÖVE source trees in `.cache/src` are not yet hash-pinned — record git revs in provenance before release.)
- `.gitignore`: case variants and loose unpacked game trees at repo root are ignored; the suite's git guard asserts zero proprietary files are visible to Git.

### 10.3 RG DS (non-Plus) & control fixes
- Board-based panel defaults (RG DS 640×480, Plus 1024×768) in launcher and `init.lua`.
- Touch strip has a 34px physical floor (`geom.strip_h_tiles`): at RG DS ~29px/tile the strip is ~1.17 tiles instead of ~21px. RG DS top touchscreen taps are swallowed+counted (its GT911 is inverted in DTS; top cards are operated from the bottom strip by design) instead of actuating hidden controls.
- Quit chord (SELECT+START) now requires a 0.8s continuous hold, fires once per hold, re-arms on release, and clears on focus loss. Previously it quit instantly on press.
- Raw touch polling follows the primary finger by ID with handover on lift (no spurious re-press).

### 10.4 Verification (this pass, host evidence only)
- `python3 tests/test_installer.py`: **15/15** (synthetic fused exe, idempotence, `--force` rebuild, zip-slip/duplicate/`banana/`-namespace/backslash rejection, missing-member, folder source).
- `luajit tests/test_compat.lua`: **143/143** (incl. quit-chord hold semantics, RG DS-size strip height, Plus-size strip unchanged).
- `./tests/run-all-tests.sh`: **PASS** — shell syntax, installer tests, real packager run against the Steam exe, ARM64 QEMU compat, desktop soak (exit 0, 0 errors).
- `./scripts/build-store-package.sh 1.0.0`: payload allowlist verified; tarball + `.sha256` written; stage audited (no `.love/.exe/.dll/.jkr`).
- Dual visual tour (`out/visual/resume-check/`, 25 shots, exit 0): strip sits clear of the hand; menu/profile layout intact.
- Hardware (RG DS Plus, 2026-12-28, Store-layout deploy to `/data/store/apps/balatrobanana`): **verified**. On-device first-launch build from the player's `Balatro.exe` produced `balatro-banana.love` (59,357,895 B) + `game-source.sha256` in seconds; relaunches report `up to date`. banana-ui menu launch (DRM handoff) reached menu + run with both panels lit and speaker audio; owner manual play (~8 min): touch, stick, D-pad, controls all reported good; visuals good beyond the intro/loading artwork being centred on the stacked surface (straddles the hinge — cosmetic). Instrumented 120 s dual soak (seed `BANANA1`, `BANANA_RUMBLE=off`): 11 hands / 29 bot actions / **0 errors**, clean auto-quit, FPS steady 42–44 (brief 34 dips at blind-select), RSS 277–282 MB flat, textures 37–43 MB, MemAvailable ~325–339 MB flat (`out/hardware-20261228-diag.jsonl`). Bug found & fixed: `/run/banana/panel-off` is two-line (backlight path + connector, `one-panel` `follow` format); the launcher now reads line 1 only to re-enable the bottom backlight (previously the whole-file read silently failed). Follow-up RC fixes: splash Joker lifted to top-panel centre and boot loading bar shifted off the hinge (desktop-tour verified, `out/visual/rc-check/00-splash.png`; on-device owner-confirmed after archive rebuild — compat Lua is baked into the `.love` at build time, so loose-file updates require deleting the built archive+stamp to take effect). Independent review caught two regressions in the first cut (loading fill bar width `progress*300` missed; all 200 vortex cards flattened) — both fixed and re-verified (147/147 compat, full suite PASS, tour exit 0). The ~34 FPS blind-select dips were investigated — they correlate with boss-blind texture load + fan-in animation, are transient (~3 s), and show no leak (RSS +5 MB/120 s); existing RAM measures (1x atlases, mipmap-off, half-res bg, transition GC) were confirmed active on device, so no risky perf changes were made. Lid suspend/resume: owner-confirmed clean close/open mid-run. Headphones: jack detection verified (`Headphones Jack on`); bananad rewrites `asound.conf` default to `hw:0` (rk817) and the game relaunched with audio on headphones — pass (note: a partially-seated 3.5mm plug reads as no insertion). Bluetooth audio: not yet tested (no BT audio device paired during the session). Still pending: BT audio, 30 min human play, RG DS (non-Plus) hardware.

### 10.5 Licensing — publish blockers (do NOT publish until cleared)
Reviewed 2026-12-28 (independent security/licensing review). The ship-as-designed package is legally sound (no Balatro bytes redistributed; build is local from the player's files), but publication is blocked on:
1. **Publisher permission**: written confirmation from Playstack/LocalThunk was never obtained. **2026-12-28 maintainer decision:** the BananaOS maintainer reports LocalThunk is fine with ports provided no game code/files are distributed, and accepted release on that basis (public repo `jesussaves-dev/balatro-bananaos` v1.0.0 + Store entry prepared). This mirrors the PortMaster precedent (§10.7: wrapper-only, public since 2024, no takedown; the Oct 2025 DMCA targeted distribution of the game itself). Recorded as maintainer-reported tolerance, **not** verified written permission. Hard rules remain: zero proprietary Balatro bytes in any artifact (build fails closed), unofficial/not-affiliated disclaimer in listing and README, original icon only.
2. **Wuff license**: ✅ RESOLVED — eliminated. LÖVE 11.5's vendored `libraries/Wuff` (a WAVE reader) carried no license header anywhere in the tarball. Our runtime build now replaces `WaveDecoder` with an original self-contained RIFF/WAVE decoder (`patches/love-wave/`, zlib-style terms with altered-source marking) and drops Wuff from the build (Makefile.am patch + autoreconf in `scripts/build-love-runtime.sh`). Verified: ARM64 QEMU decode checks for 16-bit/8-bit/float32 WAV in `tests/run-all-tests.sh`; `strings` shows no `wuff_` symbols in the rebuilt `love-banana`. Balatro itself ships only `.ogg` audio, so gameplay impact is nil.
3. **Provenance**: ✅ done for the RC build — `THIRD-PARTY-NOTICES.txt` records the LÖVE 11.5 tarball SHA-256 (`066e0843…c874c39`), LuaJIT git rev (`b82d612f…`), and pinned system-lib versions; the full glslang 3-Clause BSD text ships as `LICENSES/GLSLANG-LICENSE.txt` (canonical text with all recorded holders; the vendored tree carries no LICENSE file of its own).
Shipped notices now include LÖVE's full `license.txt`, LuaJIT's `COPYRIGHT` verbatim (incl. bundled Lua notice), PhysicsFS/ddsparse zlib attributions, glslang holder list, and dynamic-link notes (SDL2/OpenAL Soft/FreeType FTL/vorbis/theora/zlib from BananaOS `/usr/lib`, not redistributed; mpg123/ENet noted as not enabled).

### 10.6 Store catalog entry (draft)
See `docs/store-catalog-entry.json` — draft for the BananaOS `store/catalog.json` (separate repo; maintainer-owned, not committed from here). Package root `.`, dest `/storage/.config/rocknixds/balatrobanana` (BananaOS maps to `/data/store/apps/balatrobanana`), check `bin/love-banana`, `version_file: VERSION`, keep-list for on-device-built files.

### 10.7 PortMaster Balatro comparison (investigated 2026-12-28)

Source: `PortsMaster/PortMaster-New` `ports/balatro` (porters nkahoang, Guandor, juanvillacortac; repo MIT). Findings:

- **Distribution model — identical to ours.** Wrapper only; player copies `Balatro.exe` (Windows) or `Balatro.love` (macOS) into the port folder; first launch builds a patched copy (`Balatro_pm`) locally via their `tools/patchscript`; the game is never distributed. No Store-payload difference to adopt.
- **Conversion process.** Their patchscript injects Lua patches (`small_screen`, `perf`, `cpu_opt`, `particle_cleanup`, `text_cleanup`, `controls`, `rumble`, `achievements`, `loc_fix`, `options`) into the extracted game and rebuilds a `.love`. Ours injects `compat/banana/*` the same way (validated streamed zip handling is stricter on our side: entry caps, namespace/reserved-path rejection; theirs uses `7za`).
- **Dependencies.** Runtime is PortMaster's stock `love_11.5` runtime (same upstream LÖVE, Wuff included, no per-port license resolution — their `licenses/` dir contains only the Nunito font OFL). Ours cross-builds LÖVE with pinned+hashed deps and now removes Wuff (§10.5 item 2) — strictly cleaner.
- **Permission — none found.** Searched the PortMaster repo (README, `port.json`, issues) and the public web: **no statement of written Playstack/LocalThunk permission exists**. The port has been public since Apr 2024 without a takedown we could find, while Playstack *did* DMCA a different project in Oct 2025 (`internalregister/PSPalatro`, GitHub DMCA repo 2025-10-02) — critically, that one **distributed the game itself** ("allows users to play Balatro on an unauthorized device… distribution of the game without permission"), which is exactly what wrapper-only ports do not do. Conclusion: PortMaster operates on tacit tolerance of the wrapper model, not documented permission. Our §10.5 blocker therefore stands for *publication*, but the practical risk picture is clarified: wrapper-only + user-owned file + no game bytes shipped is the tolerated pattern (public precedent since 2024, same model); distributing game files or reimplementation is what gets enforced. We do not claim permission we do not have.
- **Optimizations evaluated:**
  - *Adopted* (`compat/banana/perf_cleanup.lua`, MIT-attributed adaptation): spent/orphan particle-emitter reap + `REMOVED` list compaction every 2s; Blind defeat/set_blind particle teardown; drop unused `children.shadow` Moveable per card; `floating_sprite` leak fix in `set_sprites`; deck/discard `align_cards` cache when settled. Plus periodic 60s full GC in `memory.lua`. Unit-tested (157/157).
  - *Not adopted:* idle `Card:update` skip for settled pile cards (dual strip reads card state per-frame — risk/marginal gain); DynaText glyph reuse (targets their Nunito/TTF path; our heap is flat ~10 MB with the pixel font); FPS-cap settings UI (vsync already caps; battery feature, not a fix); Perf-On graphics cuts (we already ship 1x atlases, mipmap-off, half-res background, CRT/bloom defaults tuned); rumble (hard kernel bug on RG DS — `BANANA_RUMBLE=off` stays), achievements menu and button-mapping wizard (no current need; our mapping is board-parameterized).
- **Audio lifecycle bug (system root cause, not our port):** after headphone disconnect, speaker audio died system-wide. Root cause is the aw88166 driver wedging on stream stop (`pa stop check fail:0x0310` in dmesg; `/dev/snd/pcmC1D0p` returns EBUSY with no process holding it). Recovery used: I2C driver unbind/bind of `aw88166` (2-0034/2-0035), then volume via BananaOS's own `/usr/libexec/banana/volume set`. Note the aw88166 PCM controls are **attenuation** (0 = loudest, 1023 = mute) — an early misdiagnosis briefly mis-set them; do not raw-write these controls, always go through the `volume` helper. Recommend upstream kernel/driver fix for the wedged-stop state. Our launcher intentionally does not touch mixer state.
