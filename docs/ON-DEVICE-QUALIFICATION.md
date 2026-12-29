# Balatro Native — on-device qualification procedure

Status: **NOT YET QUALIFIED on hardware.** Host/synthetic-store verification
passed (Store install on pre- and post-fix Store implementations, suite green);
this procedure is the remaining physical test. Run it on each model
separately — do not transfer results between them.

Catalog pin under test: `balatro-banana-1.0.1-bananaos-aarch64.tar.gz`,
SHA-256 `48a53c274b26b2cba1967414543a08821d9464f7f2a72cf540c77d3aa688c608`,
2,301,512 bytes. Record for each run: board (RG DS / RG DS Plus), BananaOS
version (`/etc/banana/version`), Store catalog version, date, tester.

## A. Install (per model)

1. Update/refresh the Store catalog; confirm Balatro Native shows version
   1.0.1 available (not "SOON"/unavailable — the pin needs no GitHub API call).
2. Install from the Store. **Pass:** install completes (no
   `Package incomplete`, no `Wrong version inside`); tile `Balatro` appears
   on the Apps shelf. Record any STEP/FAIL lines verbatim.
3. Copy your own purchased `Balatro.exe` into the app folder
   (`/data/store/apps/balatrobanana/` in BananaOS terms; the folder the tile
   launches from). Do **not** put any other user's game files on the device.

## B. First launch and play (per model)

4. Launch Balatro from the shelf. **Pass:** first launch builds
   `balatro-banana.love` on-device within a few seconds (watch
   `/data/banana/logs/balatro-banana.log` if it stalls) and the game starts.
5. Dual-screen: full game on the top panel, hand/touch strip on the bottom
   panel. **Pass:** both panels lit and correctly oriented; bottom strip
   accepts touch input.
6. Controls: D-pad/buttons drive menus (confirm/cancel match on-screen
   prompts), sticks do not drift menus. **Pass:** a full blind run to at
   least Ante 2 with no stuck input; SELECT+MENU or the documented quit path
   exits cleanly back to the shelf.
7. Audio: speaker output present from first seconds (no silent session from
   the ALSA handoff). **Pass:** sound on a fresh launch after using another
   app with sound.
8. Suspend/resume: close the lid mid-game, reopen. **Pass:** game paused,
   resumes to the same hand/state; no crash, no lost save.
9. Persistence: quit and relaunch. **Pass:** profile/save from step 6 is
   intact (saves live outside the app folder and survive reinstall, below).

## C. Update/reinstall hygiene (per model, RG DS Plus suffices if time-boxed)

10. Replace `Balatro.exe` with a different purchased copy/version, relaunch.
    **Pass:** archive rebuilds automatically and the game starts.
11. Remove Balatro in the Store, then reinstall. **Pass:** tile and program
    gone after remove; your `Balatro.exe` and `balatro-banana.love` kept in
    the app folder after remove/reinstall; game launches after reinstall
    without re-copying the exe.

## D. Verdict

Hardware-qualified per model only when A+B pass on that model (C required
for at least one model). Record firmware version + catalog pin with the
verdict; a pass at one pin does not qualify later pins. Attach the
`balatro-banana.log` from any failure.
