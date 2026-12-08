# Validated Transferable Lessons (Peelosophy-Ready Format)

> Note: No active `peelosophy` CLI or lesson-ingest daemon is configured in this
> environment; no Peelosophy configuration or databases were modified. The
> validated, evidence-backed lessons below are formatted for direct Peelosophy
> ingestion.

## Lesson 1 — Never call `mutex_lock()` inside Linux `input_ff_create_memless` callbacks

- **Domain:** Linux kernel input / force-feedback (`ff-memless`) drivers on embedded handhelds
- **Evidence:** `/home/tom/BananaLinux/buildroot/board/rgds/kernel/rocknix-singleadc-joypad.c:982-1006, 1134, 292-309`
- **Verified Fact:** `input_ff_create_memless()` invokes `play_effect()` (`rumble_play_effect`) under `spin_lock_irqsave(&dev->event_lock)` and from `ml_effect_timer` (softirq context). `rocknix-singleadc-joypad.c:989` acquires `mutex_lock(&joypad->lock)` inside `rumble_play_effect()`, contending with `pwm_vibrator_play_work()` which holds the same mutex across `pwm_apply_might_sleep()`.
- **Transferable Rule:** Force-feedback `play_effect()` callbacks MUST be strictly non-sleeping (use `spin_lock_irqsave` or `atomic_t`/`WRITE_ONCE` + `schedule_work()`, never `mutex_lock`). In userspace ports targeting unpatched kernels, disable kernel `EV_FF` rumble by default and never call `setVibration()` at 60 Hz per-frame.

## Lesson 2 — Do not shadow distro-patched `libSDL2` or `libopenal` with generic PortMaster `LD_LIBRARY_PATH` bundles

- **Domain:** Native Linux handheld porting (BananaOS / KMSDRM / Panfrost)
- **Evidence:** BananaOS 0.6.0.1 rootfs `/usr/lib/libSDL2-2.0.so.0.3200.10` (`buildroot/patches/sdl2/0001-banana-panels.patch`, `0002-banana-zero-copy-panels.patch`), `/usr/lib/libopenal.so.1.24.3`, and freeze `runtime.log` (`ERROR: Could not restore CRTC`, `[ALSOFT] (EE) Wait timeout`).
- **Verified Fact:** BananaOS ships patched SDL2 2.32.10 (with `SDL_KMSDRM_FIRST`, udev-less `/dev/input/event*` scanning, and zero-copy GBM dual-panel support) and OpenAL 1.24.3. Overriding them with PortMaster's unpatched `libs.aarch64` via `LD_LIBRARY_PATH` breaks CRTC ownership and discards dual-screen support.
- **Transferable Rule:** Cross-compile runtime binaries against the target OS's exact toolchain (Bootlin glibc 2.41) and sysroot SONAMEs, statically linking only missing runtime libs (e.g., `liblove`, `libluajit`) so zero `LD_LIBRARY_PATH` overrides are needed.

## Lesson 3 — Pin OpenAL Soft period/buffer sizing to the hardware ALSA clock rate

- **Domain:** Embedded Linux ALSA + OpenAL Soft audio stability
- **Evidence:** BananaOS `bananad.c:1175-1244` pins `/run/banana/asound.conf` to `S16_LE`, 2 ch, `48000` Hz (`aw88166` + `banana_eq` / `rk817_hp` / `bluealsa`). Freeze `runtime.log` recorded `[ALSOFT] (EE) Wait timeout... buffer size too low?`.
- **Transferable Rule:** Provide an explicit `ALSOFT_CONF` pinning `drivers = alsa`, `frequency = 48000`, `periods = 4`, `period_size = 1024`, and `allow-resampler = false` to eliminate resampler overhead and period underruns.

## Lesson 4 — Force 1x texture scaling BEFORE startup atlas allocation on 1 GB no-swap devices

- **Domain:** LÖVE / Balatro memory management on 1 GB unified-memory (Panfrost) devices
- **Evidence:** Balatro `game.lua:1009-1112` loads all atlases during `Game:start_up()` using `G.SETTINGS.GRAPHICS.texture_scaling` with `mipmaps = true`. Switching to 1x *after* `start_up()` still incurs the ~150+ MB 2x startup allocation spike.
- **Transferable Rule:** Hook `Game:set_globals`, `Game:load_settings`, and `Game:start_up` *before* first texture upload to force `texture_scaling = 1` and strip unnecessary mipmaps on nearest-filtered 1x atlases.

## Lesson 5 — Stream freeze diagnostics off-device over UDP rather than relying on exFAT writeback

- **Domain:** Embedded handheld crash/freeze forensics
- **Evidence:** During the RG DS Plus freeze, local exFAT logs lost the post-freeze kernel snapshot and left the exFAT volume dirty (`Volume was not properly unmounted`).
- **Transferable Rule:** Mount `/data` read-only during diagnostic soak runs, stream compact heartbeats off-device via UDP (`luasocket`) to a host collector/watchdog, and inspect `/sys/fs/pstore/` (`ramoops`) after any hard reset.

## Lesson 6 — Guard against parent UI ALSA close races when launching OpenAL/ALSA ports

- **Domain:** Embedded Linux ALSA exclusive-device handoff (BananaOS `banana-ui` -> LÖVE / OpenAL Soft)
- **Evidence:** `ui/src/sound.cpp:131` (`Sound::release` 500 ms wait timeout), `ui/src/sound.h:5-6` (`aw88166` `snd_pcm_close` takes ~600 ms), `banana-ui.log` (`the sound device 507 ms`), and `balatro-banana.log` (`Could not open device.`).
- **Verified Fact:** Absence of ALSA/OpenAL errors in idle SSH tests does not prove audio works on interactive launch: when `banana-ui` plays menu click/launch sounds immediately before spawning a port, `aw88166` can still hold `/dev/snd/pcm*` open past `Sound::release()`'s 500 ms timeout, causing `alcOpenDevice()` -> `EBUSY` and silent fallback to LÖVE's `NullAudio`.
- **Transferable Rule:** Before `exec`ing any ALSA/OpenAL game on hardware with slow amplifier teardown, poll `/proc/[0-9]*/fd/*` for open `/dev/snd/pcm*` handles with a bounded wait (0 ms overhead when already free), and log active audio source counts in live diagnostics.

## Lesson 7 — Verify evdev D-pad encoding (buttons vs hat) and face-button keycodes directly on hardware

- **Domain:** Linux evdev + SDL2 `SDL_GAMECONTROLLERCONFIG` on embedded handhelds
- **Evidence:** `rk3568-anbernic-rg-ds-plus.dts` (`BTN_DPAD_*` -> `b13..b16`, `BTN_SOUTH/EAST/NORTH/WEST` -> `b0..b3`), `/proc/bus/input/devices` (`ABS=1b`, `hats=0`), and on-device SDL2 probe.
- **Verified Fact:** Exporting an `SDL_GAMECONTROLLERCONFIG` with `dpup:h0.1` overrides SDL2's built-in mapping and breaks D-pad input on devices whose kernel driver reports `BTN_DPAD_*` buttons instead of `ABS_HAT0*`.
- **Transferable Rule:** Always inspect `/proc/bus/input/devices`, the board DTS, and SDL2's actual `getGamepadMapping()` on target hardware before writing a custom `SDL_GAMECONTROLLERCONFIG`.

## Lesson 8 — Keep gamepad glyph row, `F_SWAP_*_PIPS`, and `G.button_mapping` in strict lockstep

- **Domain:** Balatro / LÖVE controller prompt & input localization for Nintendo-layout handhelds
- **Evidence:** `resources/textures/2x/gamepad_ui.png` row 2 (`col 0=B, 1=A, 2=Y, 3=X`), `engine/controller.lua:96-132`, `globals.lua:501-506`, and `functions/UI_definitions.lua:6126-6156`.
- **Verified Fact:** Balatro constructs `G.button_mapping` at `globals.lua` load time (before `love.load()`), and matches only specific Nintendo controller name regexes (defaulting `"retrogame_joypad"` to `'Xbox'`).
- **Transferable Rule:** Inspect the actual glyph atlas pixels, pair true SDL2 positional mapping (`a`=South, `b`=East, `x`=West, `y`=North) with both `Controller.get_console_from_gamepad` hooking and explicit `G.button_mapping` updates so every on-screen button prompt always matches the physical button label.

## Lesson 9 — Restore bottom-panel backlight when launching dual-screen ports via `run-port`

- **Domain:** BananaOS Ports shelf (`run-port` + `one-panel` backlight management)
- **Evidence:** `/usr/libexec/banana/run-port:64-65` calls `one_panel_dark top`, writing `4` to the bottom panel's `bl_power` and recording the backlight sysfs path in `/run/banana/panel-off`.
- **Verified Fact:** A dual-screen port launched from the Ports shelf will render to both CRTCs (`SDL_BANANA_PANELS=stack`), but the bottom panel stays dark unless the launcher restores the backlight.
- **Transferable Rule:** In dual-screen port launchers, check `/run/banana/panel-off`, remove it, and write `0` to `<bl_path>/bl_power` before `exec`ing the runtime; leave it untouched in single-screen mode to preserve battery savings.

## Lesson 10 — Profile full-screen fragment shaders first on dual-panel Mali-G52 (Panfrost)

- **Domain:** Dual-screen `1024x1536` OpenGL ES 2/3 performance on RK3566 / Mali-G52
- **Evidence:** RG DS Plus hardware A/B benchmark (`1024x1536`): disabling redundant CRT post-process when `CRT == 0` and rendering the swirling background shader to a reusable `512x768` canvas increased steady gameplay FPS from **14.9 FPS -> 44.5 FPS (3.0× speedup)** and reduced texture/canvas memory by **8.5 MiB** (`51.8 -> 43.3 MiB`) without freezing animations or softening UI/text.
- **Transferable Rule:** Before attempting complex static-UI FBO caching that risks breaking idle animations, eliminate unconditional full-screen post-process passes and downsample low-frequency background shaders to half resolution while keeping foreground UI/text at 1:1 native resolution.

## Lesson 11 — Use a unified coordinate space + bottom contextual bar for single-touch dual-screen handhelds

- **Domain:** Dual-screen UX architecture for asymmetric hardware (RG DS Plus: non-touch top + capacitive touch bottom)
- **Evidence:** Balatro's `G.ROOM` tile space extended to `1024x1536` (`22 x 33` tiles) with `G.BANANA_BOTTOM_ATTACH`, lifted `Controller:get_cursor_collision` bounds, popup hinge clamping, and a zero-allocation bottom-edge contextual strip for top-screen Jokers/Consumables.
- **Transferable Rule:** Keeping both displays in one unified engine coordinate space preserves native cross-hinge animations, physics, and controller focus for free; pair it with a compact touch strip on the bottom panel so touch-only players can still select, reorder, use, and sell top-screen inventory items without a top touchscreen.
