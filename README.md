# VoidFOX

Custom Firefox build from source — "VOiDFOX" (Void Nightly Edition).

This repo holds the build recipes used to produce personalized Firefox nightly builds:

- [build.sh](build.sh) for the original Linux/KDE/Wayland host
- [build-windows.ps1](build-windows.ps1) for a separate Windows build/install path
- [build-macos.sh](build-macos.sh) for native Apple Silicon macOS builds

## Linux Build Script

The heart of the project is [build.sh](build.sh) — an opinionated, self-contained bash script that:

- Validates paths, required tools, and icon before doing any destructive work
- Nukes `~/voidfox-build` for a clean source/build slate while keeping the previous installed app under `~/voidfox/app` intact until the new build succeeds
- Clones `https://github.com/mozilla-firefox/firefox` (`main`) and runs `./mach --no-interactive bootstrap --application-choice=browser --no-system-changes --no-agentic-tools`
- Downloads Firefox CI's revision-selected Rust toolchain (`linux64-rust`) into `~/voidfox-build/toolchains`
- Writes a release-tuned `mozconfig` (`--enable-release`, znver5 / 9950X3D specific, cross-language ThinLTO `--enable-lto=thin,cross`, full 3-stage `MOZ_PGO=1`, explicit GTK X11+Wayland backends, stripped, `--disable-debug-symbols`, no debug/tests/crashreporter/updater)
- Builds with `./mach build` and packages with `./mach package` (applying PGO's `jarlog/en-US.log` into `omni.ja`)
- Installs the packaged app atomically into `~/voidfox/app`, applies the `"icy-void-oled"` extension policy (`policies.json`), and installs the custom SVG icon
- Creates `~/voidfox/run.sh` (Wayland default + `MOZ_APP_REMOTINGNAME` for KDE window grouping) plus X11/safe-mode/graphics-log diagnostic wrappers
- Installs `voidfox.desktop` and the user hicolor theme icon, refreshes KDE, icon and desktop caches, and sets the default browser handlers via XDG
- Opens Speedometer 3.1 after a successful build and install when a graphical display is available. It launches the packaged browser in a detached session with a temporary profile, excludes add-ons from that profile, and removes the profile when the benchmark window closes.

After a successful run you launch via the app menu ("VOiDFOX") or `~/voidfox/run.sh`.
Run `./build.sh --install-desktop` to refresh the launchers, desktop entry, icon and caches for an existing installation.

## Windows Build Script

[build-windows.ps1](build-windows.ps1) is the Windows-specific counterpart. It intentionally does not modify `build.sh` and does not try to copy Linux-only KDE/XDG/Wayland behavior onto Windows.

It currently:

- Runs a non-destructive doctor check for MozillaBuild, Visual Studio C++ tools, Python, Git, Curl, disk space, and the repo icon
- Uses Windows-specific directories: `%USERPROFILE%\voidfox-build-windows` and `%USERPROFILE%\voidfox-windows`
- Bootstraps/syncs Firefox source from Mozilla main
- Writes a conservative Windows `mozconfig`
- Runs `mach clobber` and `mach build`
- Creates `run.cmd`, `run.ps1`, `run-safe-mode.cmd`, and `run-gfx-log.cmd`
- Creates a desktop shortcut named `VOiDFOX Windows.lnk`

It does not currently set VOiDFOX as the Windows default browser. Windows default-browser registration is registry/AppUserModelID territory and should be handled separately after the build is proven stable.

## macOS Build Recipe

`build-macos.sh` runs the Python orchestration in `scripts/build_macos.py`.
It builds Firefox main natively for Apple Silicon, packages a standalone
`~/Applications/VOiDFOX.app`, applies the repository icon and theme-install policy,
and ad-hoc signs the installed bundle. Default build settings use four compiler
jobs and normal optimization. `--pgo` opts into PGO and ThinLTO; it costs more
memory, storage, and build time. Compiler CPU settings use Mozilla's native ARM64
configuration, without Zen 5 flags.

### Prerequisites and external storage

Follow [Mozilla's macOS prerequisites](https://firefox-source-docs.mozilla.org/setup/macos_build.html):
full Xcode with its license accepted and first-run setup complete, Homebrew,
and a compatible Python. The recipe selects Python 3.13, then 3.14, 3.12, 3.11,
or 3.10. `VOIDFOX_PYTHON=/absolute/path/to/python3.13` overrides selection without
changing the system Python. When `DEVELOPER_DIR` is unset and Xcode is installed
at `/Applications/Xcode.app`, the launcher selects it for this process without
changing the system-wide `xcode-select` setting. Mozilla bootstrap supplies the
build toolchain; unrelated agentic coding tools are excluded.

The default build root is `/Volumes/INTEL-2TB/voidfox-macos`. Source, objects,
Mozilla toolchains, Cargo cache, and Rustup state go beneath it. The volume must
already be mounted; the recipe refuses to create a replacement directory on the
internal drive. Use a native macOS filesystem such as APFS. Physical build paths
must contain no whitespace, including after resolving symlinks. Renaming a volume
can change paths used by other applications; this recipe never renames or formats
volumes. Keep 80 GiB free as a conservative recipe margin, especially with PGO.
Xcode, Homebrew, and some system caches still use the system disk.

```bash
./build-macos.sh --doctor
./build-macos.sh --dry-run
./build-macos.sh --bootstrap-only
./build-macos.sh
open ~/Applications/VOiDFOX.app
```

For another mounted drive, pass `--build-root /Volumes/MySSD/voidfox-macos` or
set `VOIDFOX_BUILD_ROOT`. `--jobs 4` controls parallelism. Doctor and dry-run
perform no downloads or filesystem writes. Bootstrap-only installs Mozilla build
dependencies, downloads source, generates branding and mozconfig, then stops.
A normal run performs all those steps plus compilation, packaging, and installation.

### Profiles, updates, and recovery

The bundle ID is `net.syntos.voidfox`. A small managed `browser/moz.configure`
patch sets `MOZ_APP_PROFILE=VOiDFOX`; the profile registry lives beneath
`~/Library/Application Support/VOiDFOX`. This also avoids macOS 27 restrictions
on custom builds accessing the official Firefox data directory. The patch is
removed before source updates only when it exactly matches the recipe's expected
change. Other source edits stop the run for manual reconciliation. Custom branding
is generated under `browser/branding/voidfox`; do not put hand edits there.

Repeat the build command to update. Source updates use fast-forward merges and
retain compiled objects. The recipe never resets or clobbers the source tree.
Automatic browser updates are disabled; this is a manually maintained build.
Close VOiDFOX before replacing an installed version. A previous installation with
the expected bundle ID is retained beside the new app with a timestamped name;
unrelated apps are not replaced. Packaging and signature checks must succeed
before replacing the installed app. The packaged DMG remains on the build drive;
the installed app receives the theme policy and local signature after extraction.

Local ad-hoc signing is for use on this Mac. It does not supply notarization or
restricted entitlements such as macOS passkey support. See
[Mozilla's signing guide](https://firefox-source-docs.mozilla.org/contributing/signing/signing_macos_build.html).
The theme policy installs the addon; select it in Add-ons if it is not active.

### Validation

```bash
bash -n build-macos.sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests -v
./build-macos.sh --dry-run
./build-macos.sh --doctor
```

The safety tests use temporary fixtures and do not compile Firefox. On 2026-11-03,
the full Firefox 161.0a1 build was validated on an Apple M4 with macOS 27.2 and
Xcode 27.2: packaging, ad-hoc signing, ARM64 verification, graphical launch,
HTTPS browsing, and a headless JavaScript/DOM/CSS/Canvas rendering check passed.
The headless run emitted sandbox-extension and shutdown diagnostics while still
rendering correctly and exiting successfully; this is not comprehensive browser
compatibility testing.

The DMG mounts at the location chosen by macOS; custom mount points on external
volumes can be denied. Signing explicitly selects the Nightly channel because
Mozilla cannot infer it from the custom VOiDFOX bundle ID.

## Prerequisites

### Linux

- `toilet` (optional — used for the fancy phase banners; falls back to plain headers if absent)
- Standard host deps (script checks for: `curl`, `python3` >= 3.10, `git`, `make`, `jq`, `xdg-mime`, `xdg-settings`; Clang and `ld.lld` are bootstrapped into `~/.mozbuild/clang`)
- For the Linux build, `mach artifact toolchain` downloads the Rust toolchain (`rustc`, `cargo`, `rustdoc`, `rustfmt`) selected by the Firefox checkout into `~/voidfox-build/toolchains`. This keeps Rust's LLVM version matched with Clang for cross-language ThinLTO (`--enable-lto=thin,cross`).
- Plenty of RAM, disk space, and time (full optimized PGO+ThinLTO build from source)

### Windows

- Windows 10 or later
- MozillaBuild installed at `C:\mozilla-build`
- Visual Studio Build Tools with C++ desktop build components
- Real python.org Python on `PATH` (not the Microsoft Store app execution alias)
- Git and Curl on `PATH`
- Plenty of RAM, disk space, and time; keep at least 80GB free for this workflow

Start with:

```powershell
cd $env:USERPROFILE\Documents\Projects\VOiDFOX-NIGHTLY-WINDOWS
.\build-windows.ps1 -Doctor
.\build-windows.ps1 -Help
```

## Usage

Linux:

```bash
cd ~/Projects/VoidFOX
./build.sh --doctor
./build.sh --dry-run
./build.sh --help
./build.sh --reset-risky-prefs
./build.sh
```

Windows:

```powershell
cd $env:USERPROFILE\Documents\Projects\VOiDFOX-NIGHTLY-WINDOWS
.\build-windows.ps1 -Doctor
.\build-windows.ps1 -BootstrapOnly
.\build-windows.ps1
```

The Linux script is deliberately loud and theatrical. Both scripts refuse unsafe path operations before deleting build/install directories.

**Warning**: `build.sh` does `rm -rf` of `~/voidfox-build` every time, while keeping `~/voidfox/app` intact until the new build and package succeed. It also modifies your user XDG defaults and mime handlers. `build-windows.ps1` removes only the Windows-specific build/install dirs under `%USERPROFILE%` unless `-NoClobber` is used.

`./build.sh --doctor` and `./build.sh --dry-run` are non-destructive. Use them first when diagnosing the current local build/profile or verifying paths and generated `mozconfig`.

`.\build-windows.ps1 -Doctor` is non-destructive. Use it first before installing prerequisites or starting a multi-hour Windows build.

## Runtime Diagnostics

For stale rendered surfaces on NVIDIA/KDE Wayland, start with profile/runtime tests before changing compiler flags or doing another full build. Close all VOiDFOX windows before these tests so Firefox does not remote the request into the already-running instance.

```bash
cd ~/Projects/VoidFOX
./build.sh --doctor
./build.sh --reset-risky-prefs
~/voidfox/run-safe-mode.sh
~/voidfox/run-x11.sh
~/voidfox/run-gfx-log.sh
```

`--reset-risky-prefs` backs up `prefs.js` into `~/voidfox-diagnostics/` and removes only the risky graphics/video force-enable lines listed below. It refuses to run while VOiDFOX is open.

`run-safe-mode.sh` starts Firefox safe mode with the normal VOiDFOX profile. If the issue disappears there, suspect profile prefs, extensions, theme, or forced graphics settings.

`run-x11.sh` starts the same build/profile with `MOZ_ENABLE_WAYLAND=0`. If the issue disappears there but not in safe mode, suspect the NVIDIA/KDE Wayland path.

`run-gfx-log.sh` writes graphics-related logs to `~/voidfox-diagnostics/voidfox-gfx.log` by default. Override with `VOIDFOX_DIAG_DIR=...` or `MOZ_LOG_FILE=...` if needed.

The profile should not force graphics/video acceleration prefs unless there is a specific reason. In particular, reset these before treating the build as broken:

```text
layers.acceleration.force-enabled
media.hardware-video-decoding.force-enabled
media.hardware-video-encoding.force-enabled
media.navigator.mediadatadecoder_vp8_hardware_enabled
```

## Configuration Notes (Hard-coded in script)

### Linux

- `APP_NAME=VOiDFOX`, desktop id `voidfox`
- Profile: `~/.config/mozilla/firefox/drjzrsph.VOID` (can override with `PROFILE_DIR=... ./build.sh`)
- Icon source: `icon.svg` (shipped in this repo, next to build.sh; override with `ICON_SOURCE=...`)
- Installed icon name: `voidfox`
- Build dir (nuked on every build): `~/voidfox-build`
- Wrapper/install dir: `~/voidfox` (packaged Firefox app installed atomically into `~/voidfox/app`)
- Runtime diagnostics/log scratch dir: `~/voidfox-diagnostics` (can override with `VOIDFOX_DIAG_DIR=...`)
- Optional overrides: `VOIDFOX_JOBS=...` (default lets `mach` choose RAM-aware parallelism), `VOIDFOX_PGO_HEADLESS=1`, `VOIDFOX_ALLOW_RUNNING=1`
- CPU/build opts: `--enable-release`, `znver5` (Zen 5 / 9950X3D), `-O3 -march=znver5 -mtune=znver5 -fno-semantic-interposition`, `RUSTFLAGS="-C target-cpu=znver5"`, `--enable-lto=thin,cross`, `MOZ_PGO=1`, `--disable-debug-symbols`, `--enable-strip`
- Many Firefox features intentionally disabled for a lean build

### Windows

- App shortcut: `VOiDFOX Windows.lnk`
- Profile: `%APPDATA%\Mozilla\Firefox\Profiles\VOID-WINDOWS` (can override with `VOIDFOX_PROFILE_DIR=...`)
- Build dir: `%USERPROFILE%\voidfox-build-windows`
- Wrapper/install dir: `%USERPROFILE%\voidfox-windows`
- Runtime diagnostics/log scratch dir: `%USERPROFILE%\Documents\Projects\AI-TEMP`
- Windows mozconfig keeps optimization conservative and uses `RUSTFLAGS=-C target-cpu=native`
- Linux-only `znver5`, GTK, Wayland, XDG, and KDE integration stay in `build.sh`

## Icon & Assets

The project's SVG icon is now included in the repo as `icon.svg` (imported from the original location). The build script defaults to using the local copy (via `$SCRIPT_DIR/icon.svg`).

If you want to use a different icon, place it as `icon.svg` or override `ICON_SOURCE` when running `./build.sh`. Update this README if the asset location or handling changes.

## History

This started life as a single personal script `~/voidfoxbuild`. It was moved into `~/Projects/VoidFOX/`, renamed internally to `build.sh` for clarity, the project icon was imported, and turned into a git repo (with the standard memory protocol scaffolding) so the recipe itself can be versioned, diffed, and maintained properly.

The GitHub remote (origin) is https://github.com/SudoDEMON/VOiDFOX-NIGHTLY (SSH: git@github.com:SudoDEMON/VOiDFOX-NIGHTLY.git). The current local tree (clean bootstrap with proper layout, icon.svg, docs, and renamed script) is the canonical version. User pushed the clean history 2026-06-03 (`git push -u origin main --force-with-lease`); it is now live as the published canonical state (early 2026-03 single-file "voidfoxbuild" commit superseded).

## Future Work

- Add a Windows dry-run mode after the first successful Windows bootstrap/build cycle
- Decide whether Windows default-browser registration is worth implementing, and if so handle it as an explicit separate command
- Add more upfront soft checks (e.g., disk space)
- Write build provenance info (recipe git hash, date, key flags) into the wrapper dir after each successful run
- Improve profile ergonomics (better docs + perhaps a helper to discover the on-disk dir name)
- Extract reusable parts / make more portable where sensible (without breaking the "single ./build.sh" contract)
- Possibly publish the mozconfig / policy bits separately
- Keep it in sync with upstream Firefox changes that affect custom builds (`mach bootstrap`, `mach environment` format, etc.)

Run `./build.sh` at your own risk / for your own hardware.

## Local CI migration

The `.forgejo/workflows/` checks run on the isolated Linux worker with one job
at a time. GitHub workflows stay available until the matching Forgejo checks
pass; GitHub remains the issue, pull-request and release archive. Build jobs
do not receive production deployment credentials.
