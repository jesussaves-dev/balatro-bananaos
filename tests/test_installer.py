#!/usr/bin/env python3
"""Host tests for installer/balatro_setup.py with a synthetic Balatro.exe.

Fast (pure stdlib, no device, no network). Run: python3 tests/test_installer.py
"""
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SETUP = os.path.join(ROOT, "installer", "balatro_setup.py")
passed = failed = 0


def check(cond, label):
    global passed, failed
    if cond:
        passed += 1
        print("  [OK] %s" % label)
    else:
        failed += 1
        print("  [FAIL] %s" % label)


def make_app_dir(tmp):
    app = os.path.join(tmp, "app")
    os.makedirs(os.path.join(app, "compat", "banana"))
    for fn in os.listdir(os.path.join(ROOT, "compat", "banana")):
        shutil.copy(os.path.join(ROOT, "compat", "banana", fn),
                    os.path.join(app, "compat", "banana", fn))
    shutil.copy(SETUP, os.path.join(app, "installer.py"))
    return app


def fake_game_zip(path, prefix=b"", extra=None, skip=()):
    members = {
        "conf.lua": 'function love.conf(t)\n    t.window.title = "Balatro"\nend\n',
        "main.lua": "-- game main\nprint('hi')\n",
        "game.lua": "-- game\n",
        "globals.lua": "-- globals\n",
        "resources/textures/1x/centers.png": b"\x89PNG fake",
    }
    if extra:
        members.update(extra)
    for k in skip:
        members.pop(k, None)
    buf = os.path.join(os.path.dirname(path), "tmp.zip")
    with zipfile.ZipFile(buf, "w") as z:
        for name, data in members.items():
            z.writestr(name, data)
    with open(buf, "rb") as f:
        data = f.read()
    with open(path, "wb") as f:
        f.write(prefix + data)  # fused LOVE exe = PE prefix + zip
    os.remove(buf)


def run_setup(app, *args):
    return subprocess.run(
        [sys.executable, os.path.join(app, "installer.py"), "--app-dir", app, *args],
        capture_output=True, text=True)


def love_members(app):
    with zipfile.ZipFile(os.path.join(app, "balatro-banana.love")) as z:
        return {n: z.read(n).decode("utf-8", "replace") for n in z.namelist()}


def main():
    tmp = tempfile.mkdtemp(prefix="balatro-setup-test-")
    try:
        # 1. No source anywhere -> exit 2, nothing built.
        app = make_app_dir(os.path.join(tmp, "t1")); os.makedirs(os.path.dirname(app), exist_ok=True)
        r = run_setup(app)
        check(r.returncode == 2 and "no purchased Balatro files" in r.stderr
              and not os.path.exists(os.path.join(app, "balatro-banana.love")),
              "no source: exit 2, clear message, nothing built")

        # 2. Fused Balatro.exe (junk PE prefix + zip) -> built, hooks in, idempotent.
        app = make_app_dir(os.path.join(tmp, "t2"))
        fake_game_zip(os.path.join(app, "Balatro.exe"), prefix=b"MZ" + b"\x00" * 4096)
        r = run_setup(app)
        check(r.returncode == 0, "fused Balatro.exe builds (rc=%s %s)" % (r.returncode, r.stderr.strip()))
        if r.returncode == 0:
            m = love_members(app)
            check('require("banana.init").on_conf' in m["conf.lua"], "conf hook injected")
            check('require("banana.init").on_main()' in m["main.lua"], "main hook injected")
            check("banana/init.lua" in m and "banana/dual.lua" in m, "compat layer packed")
            check("resources/textures/1x/centers.png" in m, "game assets preserved")
            stamp_path = os.path.join(app, "game-source.sha256")
            with open(stamp_path) as f:
                stamp = f.readline().strip()
            want = hashlib.sha256(open(os.path.join(app, "Balatro.exe"), "rb").read()).hexdigest()
            check(stamp == want, "source stamp recorded")
            before = open(os.path.join(app, "balatro-banana.love"), "rb").read()
            r2 = run_setup(app)
            after = open(os.path.join(app, "balatro-banana.love"), "rb").read()
            check(r2.returncode == 0 and "up to date" in r2.stdout and before == after,
                  "second run: up to date, archive untouched")
            # Store keeps the game, stamp and generated archive across upgrades.
            dual = os.path.join(app, "compat", "banana", "dual.lua")
            for legacy in (True, False):
                if legacy:
                    with open(stamp_path, "w") as f:
                        f.write(want + "\n")
                marker = "-- updated layer %s\n" % legacy
                with open(dual, "w") as f:
                    f.write(marker)
                # Older than the stamp, but representable by ZIP (1980 onwards).
                os.utime(dual, (946684800, 946684800))
                update = run_setup(app)
                check(update.returncode == 0 and love_members(app)["banana/dual.lua"] == marker,
                      "Store update replaces embedded hooks (legacy stamp=%s)" % legacy)
            nested = os.path.join(app, "compat", "banana", "input")
            os.mkdir(nested)
            with open(os.path.join(nested, "mapping.lua"), "w") as f:
                f.write("return {}\n")
            check(run_setup(app).returncode == 0 and "banana/input/mapping.lua" in love_members(app),
                  "new nested compat files reach the generated archive")
            installer = os.path.join(app, "installer.py")
            with open(installer) as f:
                updated = f.read().replace("BananaOS native compatibility layer", "Updated Store hooks")
            with open(installer, "w") as f:
                f.write(updated)
            check(run_setup(app).returncode == 0 and "Updated Store hooks" in love_members(app)["main.lua"],
                  "installer-only update refreshes injected hooks")
            again = run_setup(app)
            check(again.returncode == 0 and "up to date" in again.stdout,
                  "post-update launch reuses the rebuilt archive")
            # Game update: replace exe -> --force rebuild picks new files up.
            fake_game_zip(os.path.join(app, "Balatro.exe"), prefix=b"MZ" + b"\x01" * 2048,
                          extra={"resources/sounds.wav": b"RIFFfake"})
            r3 = run_setup(app, "--force")
            check(r3.returncode == 0 and "resources/sounds.wav" in love_members(app),
                  "forced rebuild after game update")

        # 3. Hostile archives are rejected, never extracted.
        cases = [
            ("zip-slip", {"../evil.txt": "x"}, "unsafe path"),
            ("duplicate", None, "duplicate"),
            ("banana namespace", {"banana/evil.lua": "x"}, "reserved banana/"),
            ("backslash", {"..\\evil.txt": "x"}, "unsafe path"),
        ]
        for label, extra, needle in cases:
            app = make_app_dir(os.path.join(tmp, "t_" + label.replace(" ", "_")))
            exe = os.path.join(app, "Balatro.exe")
            if label == "duplicate":
                with zipfile.ZipFile(exe, "w") as z:
                    z.writestr("conf.lua", "function love.conf(t) end\n")
                    z.writestr("main.lua", "x"); z.writestr("game.lua", "x"); z.writestr("globals.lua", "x")
                    z.writestr("main.lua", "shadowed")
            else:
                fake_game_zip(exe, extra=extra)
            r = run_setup(app, "--force")
            check(r.returncode == 3 and needle in r.stderr
                  and not os.path.exists(os.path.join(app, "balatro-banana.love"))
                  and not os.path.exists(os.path.join(tmp, "evil.txt")),
                  "hostile archive rejected: %s" % label)

        # 4. Missing required game file -> exit 3.
        app = make_app_dir(os.path.join(tmp, "t_missing"))
        fake_game_zip(os.path.join(app, "Balatro.exe"), skip=("globals.lua",))
        r = run_setup(app, "--force")
        check(r.returncode == 3 and "globals.lua" in r.stderr, "missing required member rejected")

        # 5. Unpacked folder source.
        app = make_app_dir(os.path.join(tmp, "t_folder"))
        src = os.path.join(app, "balatro-source")
        os.makedirs(src)
        for name, data in (("conf.lua", "function love.conf(t) end\n"), ("main.lua", "x\n"),
                           ("game.lua", "x\n"), ("globals.lua", "x\n")):
            open(os.path.join(src, name), "w").write(data)
        r = run_setup(app)
        check(r.returncode == 0 and 'require("banana.init").on_main()' in love_members(app)["main.lua"],
              "unpacked folder source builds")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    print("\ninstaller tests: %d passed, %d failed" % (passed, failed))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
