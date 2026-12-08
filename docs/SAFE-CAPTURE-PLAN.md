# Safe Handheld Backup & Freeze-Capture Plan (RG DS Plus / BananaOS)

> **GATE:** Do **NOT** execute any Balatro binary or diagnostic script on the RG DS Plus until all three prerequisites below are completed and explicitly authorized by the device owner.

## Prerequisite 1: Off-Device Backup & Unmounted exFAT Check

The previous forced power-off left the kernel warning:
`exFAT-fs (mmcblk1p4): Volume was not properly unmounted. Some data may be corrupt. Please run fsck.`

1. Power off the RG DS Plus cleanly (`poweroff` via SSH or menu shutdown) and remove the microSD card.
2. On a Linux/macOS/Windows host computer (with partition 4 **unmounted**):
   - Back up `/data/saves/`, `/data/roms/ports/balatro/saves/`, `/data/banana/`, and `/data/balatro-diagnostics/` to host storage.
   - Run a read-only check first:
     ```sh
     sudo fsck.exfat -n /dev/sdX4
     ```
   - If errors are reported (and only after backup is verified), repair while unmounted:
     ```sh
     sudo fsck.exfat -p /dev/sdX4
     ```
   - Safely eject and reinsert the card into the RG DS Plus.

## Prerequisite 2: Off-Device Live Diagnostics (Zero exFAT Write Dependency)

Because a hard freeze prevents local log flushing to exFAT, all diagnostic telemetry must leave the handheld **in real time** over Wi-Fi:

1. **Host UDP Telemetry Collector** (run on host before launching on handheld):
   ```sh
   python3 tools/live-diag-host.py --port 55110 --out out/handheld-session.jsonl --stall-sec 3.0
   ```
2. **Host Kernel Log Capture (Optional Netconsole or Live SSH `dmesg -w`)**:
   - Stream kernel logs to host memory/disk via `ssh root@<device> 'dmesg -w'` redirected to a host file (`out/handheld-dmesg.log`), so any kernel warning (`panfrost_mmu_map`, `scheduling while atomic`, `BUG`, `hung_task`) is captured off-device before a freeze.
3. **Post-Reboot Ramoops / Pstore Check**:
   - The RG DS Plus kernel reserves `896 KiB` at `ramoops@110000`. After any unexpected reboot or freeze, immediately check `/sys/fs/pstore/` for preserved kernel panic/oops logs.
4. **Read-Only `/data` Isolation for Diagnostic Runs**:
   - Mount `/data` read-only in a private mount namespace (`unshare -m`) during diagnostic soak tests, with `HOME`, `XDG_*`, and logs placed in `tmpfs` (`/tmp/balatro-diag.*`) rather than exFAT.

## Prerequisite 3: Staged Hardware Validation Matrix (After Owner Approval)

Execute stages strictly in order; stop and inspect evidence if any stage fails:

| Stage | Config | Goal & Pass Criteria |
|---|---|---|
| **S0: Runtime Smoke** | `love-banana --version`, `ldd` check | Verify ELF loads cleanly against BananaOS 0.6.0.1 `/usr/lib` with zero missing symbols and zero `LD_LIBRARY_PATH` overrides. |
| **S1: Rumble-Off Display & Audio** | `BANANA_RUMBLE=off`, `BANANA_DIAG=1`, `BANANA_DIAG_MODE=soak`, `BANANA_DIAG_QUIT_AFTER=120`, `BANANA_DIAG_HOST=<host>:55110` | Verify: (a) no `ERROR: Could not restore CRTC`, (b) no `[ALSOFT] (EE) Wait timeout`, (c) plays multiple blinds/shops past first Flush hand without freeze, (d) `MemAvailable` remains stable (> 350 MB) and `Shmem` plateaus. |
| **S2: Extended Soak (10–15 min)** | Same as S1, `BANANA_DIAG_QUIT_AFTER=600`, manual + bot play | Verify no gradual Panfrost GEM/Shmem leak, clean exit back to `banana-ui`, clean lid suspend/resume. |
| **S3: Rumble Isolation (ONLY after BananaOS kernel fix)** | `BANANA_RUMBLE=safe` (150 ms coalescing) on a kernel that fixes `rocknix-singleadc-joypad.c:989` (`mutex_lock` in atomic `rumble_play_effect`) | Verify rumble starts/stops cleanly with zero kernel warnings (`scheduling while atomic`) and zero stuck motor on exit. Do **NOT** run S3 on unpatched `rocknix-singleadc-joypad.c`. |
| **S4: Dual-Screen Prototype (Phase 2)** | `BANANA_DISPLAY_MODE=dual` (`SDL_BANANA_PANELS=stack`) | Only after S1 & S2 pass on hardware. |
