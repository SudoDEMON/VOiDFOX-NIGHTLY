import fcntl
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
BUILD_SH = REPO / "build.sh"


def make_env(home: Path, **extra):
    env = os.environ.copy()
    env["HOME"] = str(home)
    env["XDG_CONFIG_HOME"] = str(home / ".config")
    env["XDG_DATA_HOME"] = str(home / ".local" / "share")
    env["PROFILE_DIR"] = str(home / ".config" / "mozilla" / "firefox" / "test.VOID")
    env["VOIDFOX_DIAG_DIR"] = str(home / "voidfox-diagnostics")
    env.pop("VOIDFOX_JOBS", None)
    env.pop("VOIDFOX_PGO_HEADLESS", None)
    env.pop("VOIDFOX_ALLOW_RUNNING", None)
    env.pop("ICON_SOURCE", None)
    env.update(extra)
    return env


def run_build(args, env=None, script=BUILD_SH):
    return subprocess.run(
        ["bash", str(script), *args],
        env=env,
        capture_output=True,
        text=True,
    )


def source_and_run(snippet: str, env=None):
    cmd = f'source "{BUILD_SH}"\n{snippet}'
    return subprocess.run(
        ["bash", "-euo", "pipefail", "-c", cmd],
        env=env,
        capture_output=True,
        text=True,
    )


class LinuxBuildScriptTests(unittest.TestCase):
    def test_unknown_and_extra_args_rejected_without_nuking(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            sentinel = home / "voidfox-build" / "sentinel"
            sentinel.parent.mkdir(parents=True)
            sentinel.write_text("keep")
            env = make_env(home)

            for bad_args in (["--doctr"], ["--bogus"], ["--doctor", "extra"], ["foo"]):
                with self.subTest(args=bad_args):
                    res = run_build(bad_args, env=env)
                    self.assertEqual(res.returncode, 2)
                    self.assertTrue(sentinel.exists())

    def test_validate_paths_rejects_unsafe_home_and_subpaths(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            for bad_home in ("", "/", "relative/home"):
                with self.subTest(home=bad_home):
                    env = make_env(home, HOME=bad_home)
                    res = source_and_run("validate_paths", env=env)
                    self.assertNotEqual(res.returncode, 0)

            for bad_target in (f"{home}/", f"{home}/foo/..", "/tmp/outside-home"):
                with self.subTest(target=bad_target):
                    env = make_env(home)
                    res = source_and_run(
                        f'BUILD_DIR="{bad_target}"; validate_paths',
                        env=env,
                    )
                    self.assertNotEqual(res.returncode, 0)

            for bad_jobs in ("0", "-4", "abc"):
                with self.subTest(jobs=bad_jobs):
                    env = make_env(home, VOIDFOX_JOBS=bad_jobs)
                    res = source_and_run("validate_paths", env=env)
                    self.assertNotEqual(res.returncode, 0)

    def test_dry_run_is_non_destructive_and_generates_release_mozconfig(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            sentinel = home / "voidfox-build" / "keep-me"
            sentinel.parent.mkdir(parents=True)
            sentinel.write_text("alive")

            link = home / "voidfox-build-link.sh"
            link.symlink_to(BUILD_SH)

            env = make_env(home, CDPATH=str(tmp))
            res = run_build(["--dry-run"], env=env, script=link)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertTrue(sentinel.exists())

            out = res.stdout
            self.assertIn("ac_add_options --enable-release", out)
            self.assertIn("ac_add_options --disable-debug-symbols", out)
            self.assertNotIn("MOZ_DEBUG_SYMBOLS=0", out)
            self.assertIn("ac_add_options --enable-lto=thin,cross", out)
            self.assertIn("ac_add_options MOZ_PGO=1", out)
            self.assertIn('ac_add_options RUSTFLAGS="-C target-cpu=znver5"', out)
            self.assertIn('ac_add_options RUSTDOC="$topsrcdir/../toolchains/rustc/bin/rustdoc"', out)
            self.assertIn('ac_add_options RUSTFMT="$topsrcdir/../toolchains/rustc/bin/rustfmt"', out)
            self.assertNotIn("MOZ_MAKE_FLAGS", out)

            env_jobs = make_env(home, VOIDFOX_JOBS="16")
            res_jobs = run_build(["--dry-run"], env=env_jobs)
            self.assertEqual(res_jobs.returncode, 0, res_jobs.stderr)
            self.assertIn('mk_add_options MOZ_MAKE_FLAGS="-j16"', res_jobs.stdout)

    def test_icon_validation_fails_fast(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            png = home / "bad.png"
            png.write_bytes(b"\x89PNG\r\n\x1a\n")

            for bad_icon in (str(home / "missing.svg"), str(png)):
                with self.subTest(icon=bad_icon):
                    env = make_env(home, ICON_SOURCE=bad_icon)
                    res = run_build(["--dry-run"], env=env)
                    self.assertNotEqual(res.returncode, 0)

    def test_banner_works_without_toilet(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            bin_dir = home / "bin"
            bin_dir.mkdir()
            for tool in ("bash", "readlink", "dirname", "pwd"):
                found = shutil.which(tool)
                if found:
                    (bin_dir / tool).symlink_to(found)
            env = make_env(home, PATH=str(bin_dir))
            res = source_and_run('banner "TEST BANNER"', env=env)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("==== TEST BANNER ====", res.stdout)

    def test_profile_lock_detection_fcntl_and_stale_symlink(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            env = make_env(home)
            profile = Path(env["PROFILE_DIR"])
            profile.mkdir(parents=True)

            # Stale symlink pointing at our non-Firefox Python PID must NOT false-positive.
            (profile / "lock").symlink_to(f"127.0.1.1:+{os.getpid()}")
            res_stale = source_and_run("profile_lock_pid", env=env)
            self.assertNotEqual(res_stale.returncode, 0)

            # Active fcntl lock on .parentlock MUST return exact holder PID.
            parentlock = profile / ".parentlock"
            parentlock.write_bytes(b"")
            locker = subprocess.Popen(
                [
                    sys.executable,
                    "-c",
                    (
                        "import fcntl, sys, time; "
                        f"fh = open({str(parentlock)!r}, 'r+b'); "
                        "fcntl.lockf(fh, fcntl.LOCK_EX | fcntl.LOCK_NB); "
                        "print('LOCKED', flush=True); "
                        "time.sleep(10)"
                    ),
                ],
                stdout=subprocess.PIPE,
                text=True,
            )
            try:
                self.assertEqual(locker.stdout.readline().strip(), "LOCKED")
                res_locked = source_and_run("profile_lock_pid", env=env)
                self.assertEqual(res_locked.returncode, 0, res_locked.stderr)
                self.assertEqual(res_locked.stdout.strip(), str(locker.pid))

                # reset-risky-prefs must refuse while profile is locked.
                (profile / "prefs.js").write_text(
                    'user_pref("layers.acceleration.force-enabled", true);\n'
                )
                res_reset = run_build(["--reset-risky-prefs"], env=env)
                self.assertNotEqual(res_reset.returncode, 0)
                self.assertIn(str(locker.pid), res_reset.stderr)
            finally:
                if locker.stdout:
                    locker.stdout.close()
                locker.terminate()
                locker.wait()

    def test_reset_risky_prefs_accuracy_permissions_and_noop(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            env = make_env(home)
            profile = Path(env["PROFILE_DIR"])
            profile.mkdir(parents=True)
            prefs = profile / "prefs.js"
            user_js = profile / "user.js"

            # 1) No active risky prefs (only false + comment) -> no backup, untouched file.
            clean_content = (
                '// user_pref("layers.acceleration.force-enabled", true);\n'
                'user_pref("layers.acceleration.force-enabled", false);\n'
                'user_pref("gfx.webrender.all", true);\n'
            )
            prefs.write_text(clean_content)
            os.chmod(prefs, 0o600)
            ino_before = prefs.stat().st_ino

            res_noop = run_build(["--reset-risky-prefs"], env=env)
            self.assertEqual(res_noop.returncode, 0, res_noop.stderr)
            self.assertIn("No risky prefs were present.", res_noop.stdout)
            self.assertEqual(prefs.stat().st_ino, ino_before)
            self.assertFalse(Path(env["VOIDFOX_DIAG_DIR"]).exists())

            # 2) Active risky prefs + user.js warning -> removes only active risky lines.
            dirty_content = (
                clean_content
                + 'user_pref("media.hardware-video-decoding.force-enabled", true);\n'
                + 'user_pref("media.hardware-video-encoding.force-enabled", true);\n'
            )
            prefs.write_text(dirty_content)
            os.chmod(prefs, 0o600)
            user_js.write_text(
                'user_pref("layers.acceleration.force-enabled", true);\n'
            )

            res_clean = run_build(["--reset-risky-prefs"], env=env)
            self.assertEqual(res_clean.returncode, 0, res_clean.stderr)
            self.assertIn("Removed 2 risky pref line(s)", res_clean.stdout)
            self.assertIn("user.js", res_clean.stdout)
            self.assertEqual(prefs.read_text(), clean_content)
            self.assertEqual(stat.S_IMODE(prefs.stat().st_mode), 0o600)

            # No leaked temp files in profile dir; backup exists with 0600 perms.
            self.assertEqual(list(profile.glob(".prefs.js.voidfox-tmp-*")), [])
            backups = list(Path(env["VOIDFOX_DIAG_DIR"]).glob("voidfox-prefs-*.js"))
            self.assertEqual(len(backups), 1)
            self.assertEqual(stat.S_IMODE(backups[0].stat().st_mode), 0o600)
            self.assertEqual(backups[0].read_text(), dirty_content)

    def test_doctor_restrictive_umask_and_full_install_check(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            env = make_env(home)
            profile = Path(env["PROFILE_DIR"])
            profile.mkdir(parents=True)
            (profile / "prefs.js").write_text(
                'user_pref("layers.acceleration.force-enabled", false);\n'
            )

            # Fake xdg-mime that always reports voidfox.desktop
            fake_bin = home / "fake-bin"
            fake_bin.mkdir()
            fake_xdg_mime = fake_bin / "xdg-mime"
            fake_xdg_mime.write_text("#!/usr/bin/env bash\necho voidfox.desktop\n")
            fake_xdg_mime.chmod(0o755)
            env["PATH"] = f"{fake_bin}:{env['PATH']}"

            # Legacy dist/bin binary with restrictive mode 0700 must still be found.
            legacy_bin = (
                home
                / "voidfox-build"
                / "firefox"
                / "obj-x86_64-pc-linux-gnu"
                / "dist"
                / "bin"
                / "firefox"
            )
            legacy_bin.parent.mkdir(parents=True)
            legacy_bin.write_text("#!/usr/bin/env bash\necho 'Mozilla Firefox 164.0a1'\n")
            legacy_bin.chmod(0o700)
            (legacy_bin.parent / "distribution").mkdir()
            (legacy_bin.parent / "distribution" / "policies.json").write_text("{}\n")

            # Wrappers, desktop entry, icon
            res_prep = source_and_run(
                'write_wrappers && write_desktop_entry "$XDG_DATA_HOME/applications/voidfox.desktop"',
                env=env,
            )
            self.assertEqual(res_prep.returncode, 0, res_prep.stderr)
            icon_dest = home / ".local/share/icons/hicolor/scalable/apps/voidfox.svg"
            icon_dest.parent.mkdir(parents=True)
            shutil.copyfile(REPO / "icon.svg", icon_dest)

            res_doc = run_build(["--doctor"], env=env)
            self.assertEqual(res_doc.returncode, 0, res_doc.stdout + res_doc.stderr)
            self.assertIn("Mozilla Firefox 164.0a1", res_doc.stdout)
            self.assertIn("Doctor passed.", res_doc.stdout)

    def test_policies_json_escapes_and_validates_scheme(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            env = make_env(home)
            out_file = home / "policies.json"
            weird_url = 'https://addons.mozilla.org/file/a"b\\c.xpi'

            res_ok = source_and_run(
                f'write_policies_json "{out_file}" {json.dumps(weird_url)}',
                env=env,
            )
            self.assertEqual(res_ok.returncode, 0, res_ok.stderr)
            parsed = json.loads(out_file.read_text())
            self.assertEqual(
                parsed["policies"]["Extensions"]["Install"], [weird_url]
            )

            res_bad = source_and_run(
                f'write_policies_json "{out_file}" "http://example.com/bad.xpi"',
                env=env,
            )
            self.assertNotEqual(res_bad.returncode, 0)

    def test_wrappers_handle_special_chars_and_profile_args(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            tricky_profile = home / "prof with $dollar `tick` }brace 'quote'"
            tricky_diag = home / "diag with space 'q'"
            env = make_env(
                home,
                PROFILE_DIR=str(tricky_profile),
                VOIDFOX_DIAG_DIR=str(tricky_diag),
            )
            res = source_and_run("write_wrappers", env=env)
            self.assertEqual(res.returncode, 0, res.stderr)

            wrap = home / "voidfox"
            app_bin = wrap / "app" / "firefox"
            app_bin.parent.mkdir(parents=True)
            app_bin.write_text(
                "#!/usr/bin/env bash\n"
                'printf "WAYLAND=%s REMOTING=%s ARGS=%s\\n" '
                '"${MOZ_ENABLE_WAYLAND:-}" "${MOZ_APP_REMOTINGNAME:-}" "$*"\n'
            )
            app_bin.chmod(0o755)

            for name in ("run.sh", "run-x11.sh", "run-safe-mode.sh", "run-gfx-log.sh"):
                chk = subprocess.run(["bash", "-n", str(wrap / name)], capture_output=True, text=True)
                self.assertEqual(chk.returncode, 0, chk.stderr)

            # Default invocation injects --profile without evaluating $dollar/`tick`
            r1 = subprocess.run([str(wrap / "run.sh")], capture_output=True, text=True)
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertIn(f"--profile {tricky_profile}", r1.stdout)
            self.assertIn("WAYLAND=1", r1.stdout)
            self.assertIn("REMOTING=voidfox", r1.stdout)

            # Explicit --version or -P suppresses default --profile injection
            r2 = subprocess.run([str(wrap / "run.sh"), "--version"], capture_output=True, text=True)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertNotIn("--profile", r2.stdout)
            self.assertIn("ARGS=--name voidfox --class voidfox --version", r2.stdout)

            r3 = subprocess.run([str(wrap / "run.sh"), "-P", "alt"], capture_output=True, text=True)
            self.assertEqual(r3.returncode, 0, r3.stderr)
            self.assertNotIn("--profile", r3.stdout)
            self.assertIn("ARGS=--name voidfox --class voidfox -P alt", r3.stdout)

            r_x11 = subprocess.run([str(wrap / "run-x11.sh")], capture_output=True, text=True)
            self.assertIn("WAYLAND=0", r_x11.stdout)

            r_safe = subprocess.run([str(wrap / "run-safe-mode.sh")], capture_output=True, text=True)
            self.assertIn("--safe-mode", r_safe.stdout)

    def test_desktop_entry_validates_and_drops_obsolete_mimes(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp) / "home with space"
            home.mkdir()
            env = make_env(home)
            desktop = home / ".local/share/applications/voidfox.desktop"

            res = source_and_run(f'write_desktop_entry "{desktop}"', env=env)
            self.assertEqual(res.returncode, 0, res.stderr)

            text = desktop.read_text()
            self.assertIn("%U", text)
            self.assertNotIn("x-scheme-handler/ftp", text)
            self.assertNotIn("x-scheme-handler/chrome", text)

            validator = shutil.which("desktop-file-validate")
            if validator:
                val = subprocess.run([validator, str(desktop)], capture_output=True, text=True)
                self.assertEqual(val.returncode, 0, val.stdout + val.stderr)

    def test_scrub_mimeapps_preserves_other_handlers_and_symlinks(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            env = make_env(home)

            real_file = home / "real-mimeapps.list"
            real_file.write_text(
                "[Default Applications]\n"
                "x-scheme-handler/http=userapp-Nightly-1111.desktop\n"
                "text/html=voidfox.desktop;userapp-Nightly-2222.desktop;chromium.desktop;\n"
                "application/pdf=okular.desktop;userapp-Nightly-3333.desktop;\n"
                "[Added Associations]\n"
                "text/plain=kate.desktop;\n"
            )
            os.chmod(real_file, 0o640)
            link_file = home / ".config/mimeapps.list"
            link_file.parent.mkdir(parents=True)
            link_file.symlink_to(real_file)

            res = source_and_run(
                f'scrub_mimeapps_file "{link_file}" userapp-Nightly-1111.desktop userapp-Nightly-2222.desktop',
                env=env,
            )
            self.assertEqual(res.returncode, 0, res.stderr)

            self.assertTrue(link_file.is_symlink())
            self.assertEqual(stat.S_IMODE(real_file.stat().st_mode), 0o640)
            self.assertEqual(
                real_file.read_text(),
                "[Default Applications]\n"
                "text/html=voidfox.desktop;chromium.desktop;\n"
                "application/pdf=okular.desktop;userapp-Nightly-3333.desktop;\n"
                "[Added Associations]\n"
                "text/plain=kate.desktop;\n",
            )

    def test_install_staged_app_atomic_swap(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            env = make_env(home)

            old_app = home / "voidfox" / "app"
            old_app.mkdir(parents=True)
            (old_app / "marker").write_text("old")

            # Invalid staged src must leave existing app untouched.
            bad_src = home / "bad-staged"
            bad_src.mkdir()
            res_bad = source_and_run(
                f'install_staged_app "{bad_src}" "https://addons.mozilla.org/a.xpi"',
                env=env,
            )
            self.assertNotEqual(res_bad.returncode, 0)
            self.assertEqual((old_app / "marker").read_text(), "old")

            # Valid staged src replaces app and installs policies.json.
            good_src = home / "good-staged"
            good_src.mkdir()
            (good_src / "firefox").write_text("#!/bin/sh\n")
            (good_src / "firefox").chmod(0o755)
            (good_src / "marker").write_text("new")

            res_ok = source_and_run(
                f'install_staged_app "{good_src}" "https://addons.mozilla.org/a.xpi"',
                env=env,
            )
            self.assertEqual(res_ok.returncode, 0, res_ok.stderr)
            self.assertEqual((old_app / "marker").read_text(), "new")
            self.assertTrue((old_app / "distribution" / "policies.json").is_file())
            self.assertFalse((home / "voidfox" / "app.old").exists())
            self.assertFalse((home / "voidfox" / "app.new").exists())

    def test_extract_top_objdir_handles_preamble(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            env = make_env(home)
            fake_src = home / "src"
            fake_src.mkdir()
            mach = fake_src / "mach"
            mach.write_text(
                "#!/usr/bin/env bash\n"
                'echo "NOTE: creating virtualenv..."\n'
                'echo \'{"topobjdir": "/tmp/fake-objdir"}\'\n'
            )
            mach.chmod(0o755)

            res = source_and_run(f'cd "{fake_src}" && extract_top_objdir', env=env)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(res.stdout.strip(), "/tmp/fake-objdir")

    def test_display_is_reachable_handles_stale_and_headless_override(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            env_stale = make_env(
                home,
                WAYLAND_DISPLAY="wayland-nonexistent",
                XDG_RUNTIME_DIR=str(home),
                DISPLAY=":999",
            )
            res_stale = source_and_run("display_is_reachable", env=env_stale)
            self.assertNotEqual(res_stale.returncode, 0)

            env_forced = make_env(
                home,
                DISPLAY="remote-host:0",
                VOIDFOX_PGO_HEADLESS="1",
            )
            res_forced = source_and_run("display_is_reachable", env=env_forced)
            self.assertNotEqual(res_forced.returncode, 0)

    def test_speedometer_skips_without_a_display(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            env = make_env(home, DISPLAY="", WAYLAND_DISPLAY="", TMPDIR=tmp)
            res = source_and_run("launch_speedometer", env=env)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("No graphical display. Skipping Speedometer 3.1.", res.stdout)
            self.assertEqual(list(home.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
