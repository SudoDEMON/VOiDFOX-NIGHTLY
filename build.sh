#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# VOiDFOX build script
# Firefox from source, custom launcher, KDE/XDG defaults fixed
# ============================================================

# Resolve directory of this script (following symlinks and ignoring CDPATH
# so relative assets like icon.svg work from any cwd or symlink).
SCRIPT_PATH="$(readlink -f -- "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(CDPATH="" cd -P -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"

APP_NAME="VOiDFOX"
DESKTOP_ID="voidfox"
FIREFOX_GIT_URL="https://github.com/mozilla-firefox/firefox"

# Icon lives in the repo (self-contained). Can be overridden:
#   ICON_SOURCE=... ./build.sh
ICON_SOURCE="${ICON_SOURCE:-${SCRIPT_DIR}/icon.svg}"
ICON_NAME="voidfox"

XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-${HOME:-}/.config}"
XDG_DATA_HOME="${XDG_DATA_HOME:-${HOME:-}/.local/share}"

# Profile directory on disk (the 8-char prefix + .VOID is what Firefox chose).
# Override at runtime if needed:
#   PROFILE_DIR=... ./build.sh
PROFILE_DIR="${PROFILE_DIR:-$XDG_CONFIG_HOME/mozilla/firefox/drjzrsph.VOID}"

ROOT="${HOME:-}"
BUILD_DIR="$ROOT/voidfox-build"
WRAP_DIR="$ROOT/voidfox"
APP_DIR="$WRAP_DIR/app"
VOIDFOX_DIAG_DIR="${VOIDFOX_DIAG_DIR:-${HOME:-}/voidfox-diagnostics}"
VOIDFOX_JOBS="${VOIDFOX_JOBS:-}"
VOIDFOX_PGO_HEADLESS="${VOIDFOX_PGO_HEADLESS:-0}"
VOIDFOX_ALLOW_RUNNING="${VOIDFOX_ALLOW_RUNNING:-0}"

# Only nuke the source/build tree so an existing installed VOiDFOX under
# $WRAP_DIR/$APP_DIR stays usable during the build and survives build failures.
NUKE_TARGETS=(
  "$BUILD_DIR"
)

REQUIRED_COMMANDS=(
  curl
  python3
  git
  make
  jq
  xdg-mime
  xdg-settings
)

RISKY_GRAPHICS_PREFS=(
  "layers.acceleration.force-enabled"
  "media.hardware-video-decoding.force-enabled"
  "media.hardware-video-encoding.force-enabled"
  "media.navigator.mediadatadecoder_vp8_hardware_enabled"
)

WATCH_GRAPHICS_PREFS=(
  "${RISKY_GRAPHICS_PREFS[@]}"
  "gfx.webrender.all"
  "widget.dmabuf.force-enabled"
)

banner() {
  local text="$1"
  if command -v toilet >/dev/null 2>&1; then
    toilet -f wideterm -F border -F metal "$text"
  else
    printf '\n==== %s ====\n' "$text"
  fi
}

shell_single_quote() {
  local s="$1"
  printf "'%s'" "${s//\'/\'\\\'\'}"
}

desktop_exec_quote() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//\`/\\\`}"
  s="${s//\$/\\\$}"
  s="${s//%/%%}"
  printf '"%s"' "$s"
}

usage() {
  cat << EOF
Usage:
  ./build.sh                 Build, package, and install VOiDFOX. This removes:
                               ${BUILD_DIR}
                             while keeping ${APP_DIR} intact until the new build succeeds.
  ./build.sh --dry-run       Validate paths/tools/icon and print the generated mozconfig
                             without deleting, downloading, or compiling anything.
  ./build.sh --install-desktop
                             Refresh launchers, the desktop entry and icon for the packaged app.
  ./build.sh --doctor        Run non-destructive checks for the current build/install/profile.
  ./build.sh --reset-risky-prefs
                             Back up prefs.js and remove known risky graphics/video
                             force-enable prefs. Refuses to run while VOiDFOX is open.
  ./build.sh --help          Show this help.

Aliases without leading dashes are also accepted: dry-run, doctor, reset-risky-prefs.

Useful runtime tests after a build:
  ${WRAP_DIR}/run.sh
  MOZ_ENABLE_WAYLAND=0 ${WRAP_DIR}/run.sh
  ${WRAP_DIR}/run-x11.sh
  ${WRAP_DIR}/run-safe-mode.sh
  ${WRAP_DIR}/run-gfx-log.sh
  VOIDFOX_LOG_GFX=1 ${WRAP_DIR}/run.sh

Environment overrides:
  PROFILE_DIR=...            Firefox profile to launch.
  ICON_SOURCE=...            SVG icon to install.
  VOIDFOX_DIAG_DIR=...       Log/scratch directory for runtime diagnostics.
  VOIDFOX_JOBS=...           Explicit make -j count (default: mach RAM-aware auto).
  VOIDFOX_PGO_HEADLESS=1     Force headless PGO training even inside a desktop session.
  VOIDFOX_ALLOW_RUNNING=1    Allow nuking ${BUILD_DIR} even if a legacy running instance
                             is executing directly from ${BUILD_DIR}.
EOF
}

validate_safe_subpath() {
  local label="$1"
  local path="$2"
  local home_real=""
  local path_real=""

  if [[ -z "$path" || "$path" == "/" ]]; then
    echo "ERROR: ${label} looks unsafe: ${path}" >&2
    return 1
  fi

  if [[ "/$path/" == *"/../"* ]]; then
    echo "ERROR: ${label} must not contain '..': ${path}" >&2
    return 1
  fi

  home_real="$(realpath -m -- "$HOME")"
  path_real="$(realpath -m -- "$path")"

  if [[ -z "$home_real" || "$home_real" == "/" ]]; then
    echo "ERROR: HOME resolves unsafely: ${home_real}" >&2
    return 1
  fi

  if [[ "$path_real" == "$home_real" || "$path_real" != "${home_real}/"* ]]; then
    echo "ERROR: ${label} must resolve strictly inside HOME (${home_real}): ${path_real}" >&2
    return 1
  fi
}

validate_paths() {
  if [[ -z "${HOME:-}" || "$HOME" == "/" || "$HOME" != /* ]]; then
    echo "ERROR: HOME must be a non-root absolute path: '${HOME:-}'" >&2
    return 1
  fi

  if [[ "$ROOT" != "$HOME" ]]; then
    echo "ERROR: ROOT must equal HOME" >&2
    return 1
  fi

  validate_safe_subpath "BUILD_DIR" "$BUILD_DIR"
  validate_safe_subpath "WRAP_DIR" "$WRAP_DIR"
  validate_safe_subpath "APP_DIR" "$APP_DIR"

  if [[ -n "$VOIDFOX_JOBS" && ! "$VOIDFOX_JOBS" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: VOIDFOX_JOBS must be a positive integer: ${VOIDFOX_JOBS}" >&2
    return 1
  fi
}

validate_icon_source() {
  if [[ ! -f "$ICON_SOURCE" || ! -r "$ICON_SOURCE" ]]; then
    echo "ERROR: Icon not found or unreadable: $ICON_SOURCE" >&2
    return 1
  fi

  case "$ICON_SOURCE" in
    *.svg|*.SVG)
      ;;
    *)
      echo "ERROR: ICON_SOURCE must be an .svg file (installed into hicolor/scalable/apps): $ICON_SOURCE" >&2
      return 1
      ;;
  esac

  python3 - "$ICON_SOURCE" << 'PY'
import sys
from xml.etree import ElementTree

try:
    if ElementTree.parse(sys.argv[1]).getroot().tag != "{http://www.w3.org/2000/svg}svg":
        raise ValueError("expected an SVG root element")
except (OSError, ElementTree.ParseError, ValueError) as error:
    sys.exit(f"ERROR: Invalid SVG {sys.argv[1]}: {error}")
PY
}

check_python_version() {
  python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)' 2>/dev/null
}

check_required_tools() {
  local missing=0
  local cmd=""

  for cmd in "${REQUIRED_COMMANDS[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo "ERROR: Missing required command: $cmd" >&2
      missing=$((missing + 1))
    fi
  done

  if command -v python3 >/dev/null 2>&1 && ! check_python_version; then
    echo "ERROR: python3 >= 3.10 is required by Firefox mach/bootstrap (found: $(python3 --version 2>&1))" >&2
    missing=$((missing + 1))
  fi

  if ! command -v toilet >/dev/null 2>&1; then
    echo "INFO: Optional command 'toilet' not found; using plain phase banners."
  fi

  (( missing == 0 ))
}

pid_looks_like_firefox() {
  local pid="$1"
  local comm=""
  local cmdline=""

  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1

  if [[ -r "/proc/${pid}/comm" ]]; then
    comm="$(tr -d '\0\n' < "/proc/${pid}/comm" 2>/dev/null || true)"
    case "$comm" in
      *firefox*|*voidfox*|GeckoMain|MainThread)
        return 0
        ;;
    esac
  fi

  if [[ -r "/proc/${pid}/cmdline" ]]; then
    cmdline="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)"
    case "$cmdline" in
      *firefox*|*voidfox*|*VOiDFOX*)
        return 0
        ;;
    esac
    return 1
  fi

  # If /proc is unreadable, fall back to kill -0 success.
  return 0
}

parentlock_pid() {
  local lock_file="${PROFILE_DIR}/.parentlock"
  [[ -f "$lock_file" ]] || return 1
  command -v python3 >/dev/null 2>&1 || return 1

  python3 - "$lock_file" << 'PY' 2>/dev/null || return 1
import fcntl
import os
import struct
import sys

path = sys.argv[1]
try:
    with open(path, "rb") as fh:
        buf = struct.pack("hhqqi4x", fcntl.F_RDLCK, os.SEEK_SET, 0, 0, 0)
        res = fcntl.fcntl(fh.fileno(), fcntl.F_GETLK, buf)
        l_type, _, _, _, l_pid = struct.unpack("hhqqi4x", res)
        if l_type != fcntl.F_UNLCK and l_pid > 0:
            print(l_pid)
            raise SystemExit(0)
except OSError:
    pass
raise SystemExit(1)
PY
}

profile_lock_pid() {
  local pid=""
  local lock_target=""

  pid="$(parentlock_pid || true)"
  if [[ "$pid" =~ ^[0-9]+$ ]]; then
    echo "$pid"
    return 0
  fi

  [[ -L "${PROFILE_DIR}/lock" ]] || return 1
  lock_target="$(readlink "${PROFILE_DIR}/lock" || true)"
  pid="${lock_target##*+}"

  pid_looks_like_firefox "$pid" || return 1
  echo "$pid"
}

check_running_instance_before_nuke() {
  local lock_pid=""
  local exe_path=""
  local build_real=""
  local run_script="${WRAP_DIR}/run.sh"

  lock_pid="$(profile_lock_pid || true)"
  [[ -n "$lock_pid" ]] || return 0

  build_real="$(realpath -m -- "$BUILD_DIR")"
  exe_path="$(readlink -f -- "/proc/${lock_pid}/exe" 2>/dev/null || true)"

  if [[ -n "$exe_path" && "$exe_path" == "${build_real}/"* ]]; then
    if [[ "$VOIDFOX_ALLOW_RUNNING" == "1" ]]; then
      echo "WARN: VOiDFOX (PID ${lock_pid}) is running from ${BUILD_DIR}; continuing because VOIDFOX_ALLOW_RUNNING=1."
      return 0
    fi
    echo "ERROR: VOiDFOX (PID ${lock_pid}) is currently executing from ${BUILD_DIR}." >&2
    echo "Close VOiDFOX before rebuilding (or set VOIDFOX_ALLOW_RUNNING=1)." >&2
    echo "After this build installs into ${APP_DIR}, future builds will not disturb a running session." >&2
    return 1
  fi

  if [[ -z "$exe_path" && -f "$run_script" ]] && grep -Fq "$BUILD_DIR" "$run_script"; then
    if [[ "$VOIDFOX_ALLOW_RUNNING" != "1" ]]; then
      echo "ERROR: VOiDFOX (PID ${lock_pid}) is running and ${run_script} references ${BUILD_DIR}." >&2
      echo "Close VOiDFOX before rebuilding (or set VOIDFOX_ALLOW_RUNNING=1)." >&2
      return 1
    fi
  fi

  echo "NOTE: VOiDFOX (PID ${lock_pid}) is running outside ${BUILD_DIR}; your live session stays intact until install."
}

inspect_profile_prefs() {
  local prefs_file="$1"
  shift
  local watch_csv="$1"
  local risky_csv="$2"

  python3 - "$prefs_file" "$watch_csv" "$risky_csv" << 'PY'
import re
import sys

path = sys.argv[1]
watch = set(filter(None, sys.argv[2].split(",")))
risky = set(filter(None, sys.argv[3].split(",")))
pattern = re.compile(r'^\s*user_pref\(\s*"([^"]+)"\s*,\s*(.*?)\s*\)\s*;\s*(?://.*)?$')

risky_active = 0
with open(path, "r", encoding="utf-8", errors="replace") as fh:
    for line in fh:
        m = pattern.match(line)
        if not m:
            continue
        pref, val = m.group(1), m.group(2).strip()
        if pref in watch:
            is_risky = pref in risky and val.lower() != "false"
            tag = "RISKY" if is_risky else "WATCH"
            if is_risky:
                risky_active += 1
            print(f"{tag}\t{line.rstrip()}")
print(f"SUMMARY\t{risky_active}")
PY
}

find_installed_firefox() {
  if [[ -x "${APP_DIR}/firefox" ]]; then
    echo "${APP_DIR}/firefox"
    return 0
  fi

  find "$BUILD_DIR/firefox" -maxdepth 4 -type f -path '*/dist/bin/firefox' -executable -print -quit 2>/dev/null || true
}

run_doctor() {
  local issues=0
  local gfx_warnings=0
  local prefs_file="${PROFILE_DIR}/prefs.js"
  local user_js="${PROFILE_DIR}/user.js"
  local installed_firefox=""
  local desktop_file="${XDG_DATA_HOME}/applications/${DESKTOP_ID}.desktop"
  local installed_icon="${XDG_DATA_HOME}/icons/hicolor/scalable/apps/${ICON_NAME}.svg"
  local policies_file=""
  local watch_csv=""
  local risky_csv=""
  local cmd=""
  local wrapper=""
  local expected_desktop="${DESKTOP_ID}.desktop"

  watch_csv="$(IFS=,; echo "${WATCH_GRAPHICS_PREFS[*]}")"
  risky_csv="$(IFS=,; echo "${RISKY_GRAPHICS_PREFS[*]}")"

  echo "VOiDFOX doctor"
  echo "Repo: ${SCRIPT_DIR}"
  echo "Build dir: ${BUILD_DIR}"
  echo "Wrapper dir: ${WRAP_DIR}"
  echo "App dir: ${APP_DIR}"
  echo "Profile: ${PROFILE_DIR}"
  echo

  if ! validate_paths; then
    issues=$((issues + 1))
  fi

  for cmd in "${REQUIRED_COMMANDS[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo "WARN: Missing build/runtime command: $cmd"
      issues=$((issues + 1))
    fi
  done

  if command -v python3 >/dev/null 2>&1 && ! check_python_version; then
    echo "WARN: python3 >= 3.10 required (found: $(python3 --version 2>&1))"
    issues=$((issues + 1))
  fi

  if ! command -v toilet >/dev/null 2>&1; then
    echo "INFO: Optional command 'toilet' not installed (plain text banners will be used)."
  fi

  if ! validate_icon_source 2>/dev/null; then
    echo "WARN: Icon source missing or invalid SVG: $ICON_SOURCE"
    issues=$((issues + 1))
  fi

  echo "Diagnostics dir: ${VOIDFOX_DIAG_DIR} (created on demand)"
  echo

  if [[ ! -d "$PROFILE_DIR" ]]; then
    echo "WARN: Profile not found: $PROFILE_DIR"
    issues=$((issues + 1))
  else
    if [[ -f "$prefs_file" ]]; then
      echo "Profile graphics prefs (prefs.js):"
      local tag=""
      local content=""
      while IFS=$'\t' read -r tag content; do
        case "$tag" in
          RISKY|WATCH)
            echo "  [${tag}] ${content}"
            ;;
          SUMMARY)
            if (( content > 0 )); then
              issues=$((issues + content))
              gfx_warnings=$((gfx_warnings + content))
            fi
            ;;
        esac
      done < <(inspect_profile_prefs "$prefs_file" "$watch_csv" "$risky_csv")
    else
      echo "WARN: prefs.js not found in profile: $prefs_file"
      issues=$((issues + 1))
    fi

    if [[ -f "$user_js" ]]; then
      local user_risky=0
      local user_lines=""
      while IFS=$'\t' read -r tag content; do
        case "$tag" in
          RISKY|WATCH)
            user_lines+=$'\n'"  [${tag}] ${content}"
            ;;
          SUMMARY)
            user_risky="$content"
            ;;
        esac
      done < <(inspect_profile_prefs "$user_js" "$watch_csv" "$risky_csv")
      if [[ -n "$user_lines" ]]; then
        echo "Profile graphics prefs (user.js):${user_lines}"
      fi
      if (( user_risky > 0 )); then
        echo "WARN: user.js force-enables ${user_risky} risky graphics/video pref(s); Firefox re-applies user.js on every startup."
        issues=$((issues + user_risky))
        gfx_warnings=$((gfx_warnings + user_risky))
      fi
    fi

    if (( gfx_warnings > 0 )); then
      echo
      echo "WARN: Forced graphics/video prefs can bypass Firefox's driver blocklist decisions."
      echo "      For stale surfaces on NVIDIA/Wayland, first test safe mode or reset these prefs."
    fi
  fi

  echo
  installed_firefox="$(find_installed_firefox)"
  if [[ -n "$installed_firefox" ]]; then
    echo "Built Firefox (${installed_firefox}):"
    "$installed_firefox" --version || true
    if [[ "$installed_firefox" != "${APP_DIR}/firefox" ]]; then
      echo "INFO: Legacy dist/bin install detected; next build will package into ${APP_DIR}."
    fi
    policies_file="$(dirname -- "$installed_firefox")/distribution/policies.json"
    if [[ ! -f "$policies_file" ]]; then
      echo "WARN: Missing policies.json: ${policies_file}"
      issues=$((issues + 1))
    elif command -v jq >/dev/null 2>&1 && ! jq empty "$policies_file" >/dev/null 2>&1; then
      echo "WARN: Invalid JSON in policies.json: ${policies_file}"
      issues=$((issues + 1))
    fi
  else
    echo "WARN: Built firefox binary not found under ${APP_DIR} or ${BUILD_DIR}/firefox"
    issues=$((issues + 1))
  fi

  for wrapper in run.sh run-x11.sh run-safe-mode.sh run-gfx-log.sh; do
    if [[ ! -x "${WRAP_DIR}/${wrapper}" ]]; then
      echo "WARN: Missing or non-executable wrapper: ${WRAP_DIR}/${wrapper}"
      issues=$((issues + 1))
    fi
  done

  if [[ ! -f "$desktop_file" ]]; then
    echo "WARN: Desktop entry not found: ${desktop_file}"
    issues=$((issues + 1))
  fi

  if [[ ! -f "$installed_icon" ]]; then
    echo "WARN: Installed icon not found: ${installed_icon}"
    issues=$((issues + 1))
  fi

  if command -v xdg-mime >/dev/null 2>&1; then
    local scheme=""
    local current=""
    for scheme in x-scheme-handler/http x-scheme-handler/https; do
      current="$(xdg-mime query default "$scheme" 2>/dev/null || true)"
      if [[ "$current" != "$expected_desktop" ]]; then
        echo "WARN: Default handler for ${scheme} is '${current:-unset}' (expected '${expected_desktop}')"
        issues=$((issues + 1))
      fi
    done
  fi

  if command -v nvidia-smi >/dev/null 2>&1; then
    echo
    echo "NVIDIA:"
    nvidia-smi --query-gpu=name,driver_version --format=csv,noheader || true
  fi

  echo
  if (( issues == 0 )); then
    echo "Doctor passed."
    return 0
  else
    echo "Doctor found ${issues} warning(s)."
    return 1
  fi
}

reset_risky_prefs() {
  local prefs_file="${PROFILE_DIR}/prefs.js"
  local user_js="${PROFILE_DIR}/user.js"
  local lock_pid=""
  local backup=""
  local tmp=""
  local risky_csv=""
  local removed=0
  local user_risky=0

  if [[ ! -f "$prefs_file" ]]; then
    echo "ERROR: prefs.js not found: $prefs_file" >&2
    return 1
  fi

  lock_pid="$(profile_lock_pid || true)"
  if [[ -n "$lock_pid" ]]; then
    echo "ERROR: VOiDFOX profile is in use by PID ${lock_pid}." >&2
    echo "Close all VOiDFOX windows before editing prefs.js." >&2
    return 1
  fi

  risky_csv="$(IFS=,; echo "${RISKY_GRAPHICS_PREFS[*]}")"

  if [[ -f "$user_js" ]]; then
    local tag=""
    local content=""
    while IFS=$'\t' read -r tag content; do
      if [[ "$tag" == "SUMMARY" ]]; then
        user_risky="$content"
      fi
    done < <(inspect_profile_prefs "$user_js" "$risky_csv" "$risky_csv")
    if (( user_risky > 0 )); then
      echo "WARN: ${user_js} still force-enables ${user_risky} risky pref(s); Firefox will re-apply them on launch unless removed from user.js."
    fi
  fi

  tmp="$(mktemp "${PROFILE_DIR}/.prefs.js.voidfox-tmp-XXXXXX")"

  if ! removed="$(
    python3 - "$prefs_file" "$tmp" "$risky_csv" << 'PY'
import re
import sys

src_path, dst_path, risky_csv = sys.argv[1], sys.argv[2], sys.argv[3]
risky = set(filter(None, risky_csv.split(",")))
pattern = re.compile(r'^\s*user_pref\(\s*"([^"]+)"\s*,\s*(.*?)\s*\)\s*;\s*(?://.*)?$')

removed = 0
with open(src_path, "r", encoding="utf-8", errors="replace") as src, \
     open(dst_path, "w", encoding="utf-8") as dst:
    for line in src:
        m = pattern.match(line)
        if m and m.group(1) in risky and m.group(2).strip().lower() != "false":
            print(f"Removing: {m.group(1)}", file=sys.stderr)
            removed += 1
            continue
        dst.write(line)

print(removed)
PY
  )"; then
    rm -f -- "$tmp"
    echo "ERROR: Failed while filtering prefs.js" >&2
    return 1
  fi

  if (( removed == 0 )); then
    rm -f -- "$tmp"
    echo "No risky prefs were present."
    return 0
  fi

  if ! mkdir -p "$VOIDFOX_DIAG_DIR" \
    || ! backup="$(mktemp "${VOIDFOX_DIAG_DIR}/voidfox-prefs-$(date +%Y%m%d-%H%M%S)-XXXXXX.js")" \
    || ! chmod 0600 "$backup" \
    || ! cp -- "$prefs_file" "$backup" \
    || ! chmod 0600 "$backup" \
    || ! chmod --reference="$prefs_file" "$tmp" \
    || ! mv -f -- "$tmp" "$prefs_file"; then
    rm -f -- "$tmp"
    echo "ERROR: Failed to back up or update prefs.js" >&2
    return 1
  fi

  echo "Backup: $backup"
  echo "Removed ${removed} risky pref line(s). Restart VOiDFOX and retest."
}

generate_mozconfig() {
  cat << 'EOF'
ac_add_options RUSTC="$topsrcdir/../toolchains/rustc/bin/rustc"
ac_add_options CARGO="$topsrcdir/../toolchains/rustc/bin/cargo"
ac_add_options RUSTDOC="$topsrcdir/../toolchains/rustc/bin/rustdoc"
ac_add_options RUSTFMT="$topsrcdir/../toolchains/rustc/bin/rustfmt"
ac_add_options RUSTFLAGS="-C target-cpu=znver5"

ac_add_options --enable-release
ac_add_options --enable-application=browser
ac_add_options --with-branding=browser/branding/unofficial

# Triggers mach's full 3-stage PGO build (instrumented build, training run,
# and profile-guided optimized rebuild).
ac_add_options MOZ_PGO=1

ac_add_options --enable-lto=thin,cross
ac_add_options --enable-linker=lld

# Optimized compiler flags for Zen 5 pipeline schedules
ac_add_options --enable-optimize="-O3 -march=znver5 -mtune=znver5 -fno-semantic-interposition"

ac_add_options --disable-debug
ac_add_options --disable-debug-symbols
ac_add_options --disable-tests
ac_add_options --disable-crashreporter
ac_add_options --disable-updater
# Build both GTK backends explicitly: Wayland for the primary KDE session,
# X11 for compatibility paths used by GTK/desktop integration.
ac_add_options --enable-default-toolkit=cairo-gtk3-x11-wayland
ac_add_options --enable-strip
ac_add_options --disable-artifact-builds
EOF

  if [[ -n "$VOIDFOX_JOBS" ]]; then
    printf 'mk_add_options MOZ_MAKE_FLAGS="-j%s"\n' "$VOIDFOX_JOBS"
  fi
}

display_is_reachable() {
  if [[ "$VOIDFOX_PGO_HEADLESS" == "1" ]]; then
    return 1
  fi

  if [[ -n "${WAYLAND_DISPLAY:-}" ]]; then
    if [[ "$WAYLAND_DISPLAY" == /* && -S "$WAYLAND_DISPLAY" ]]; then
      return 0
    fi
    if [[ -n "${XDG_RUNTIME_DIR:-}" && -S "${XDG_RUNTIME_DIR}/${WAYLAND_DISPLAY}" ]]; then
      return 0
    fi
  fi

  if [[ -n "${DISPLAY:-}" ]]; then
    if [[ "$DISPLAY" =~ ^:([0-9]+)(\.[0-9]+)?$ ]]; then
      [[ -S "/tmp/.X11-unix/X${BASH_REMATCH[1]}" ]] && return 0
      return 1
    fi
    # Non-local DISPLAY (e.g., TCP/SSH X11 forwarding)
    return 0
  fi

  return 1
}

extract_top_objdir() {
  local raw_output=""
  raw_output="$(./mach environment --format json 2>/dev/null || true)"
  [[ -n "$raw_output" ]] || return 1

  python3 - "$raw_output" << 'PY' 2>/dev/null || return 1
import json
import sys

text = sys.argv[1]
decoder = json.JSONDecoder()
for idx, ch in enumerate(text):
    if ch != "{":
        continue
    try:
        obj, _ = decoder.raw_decode(text, idx)
    except json.JSONDecodeError:
        continue
    if isinstance(obj, dict) and "topobjdir" in obj:
        print(obj["topobjdir"])
        raise SystemExit(0)
raise SystemExit(1)
PY
}

print_build_config_summary() {
  local status_json="$1"
  if [[ -f "$status_json" ]]; then
    jq -r '
      .substs | {
        DEVELOPER_OPTIONS,
        MOZ_PGO,
        MOZ_PROFILE_USE,
        MOZ_LTO_CFLAGS,
        MOZ_LTO_RUST_CROSS,
        MOZ_DEBUG_SYMBOLS,
        MOZ_OPTIMIZE_FLAGS,
        CARGO_INCREMENTAL,
        RUSTFLAGS,
        MOZ_CRASHREPORTER,
        MOZ_UPDATER,
        MOZ_WAYLAND,
        MOZ_X11,
        OS_LDFLAGS
      }
    ' "$status_json" 2>/dev/null || true
  fi
}

resolve_theme_xpi_url() {
  local addon_slug="$1"
  local fallback_url="https://addons.mozilla.org/firefox/downloads/latest/${addon_slug}/latest.xpi"
  local api_url="https://addons.mozilla.org/api/v5/addons/addon/${addon_slug}/"
  local xpi_url=""

  xpi_url="$(
    {
      curl -fsSL --connect-timeout 10 --max-time 30 --retry 2 "$api_url" \
        | jq -r '.current_version.file.url // empty'
    } 2>/dev/null || true
  )"

  if [[ "$xpi_url" == https://* ]]; then
    echo "$xpi_url"
  else
    echo "$fallback_url"
  fi
}

write_policies_json() {
  local target_file="$1"
  local xpi_url="$2"

  if [[ "$xpi_url" != https://* ]]; then
    echo "ERROR: Refusing non-HTTPS extension policy URL: ${xpi_url}" >&2
    return 1
  fi

  mkdir -p "$(dirname -- "$target_file")"
  jq -n --arg url "$xpi_url" '{
    policies: {
      Extensions: {
        Install: [$url]
      }
    }
  }' > "$target_file"
}

install_staged_app() {
  local staged_src="$1"
  local xpi_url="$2"
  local staging_dir="${WRAP_DIR}/app.new"
  local backup_dir="${WRAP_DIR}/app.old"

  if [[ ! -x "${staged_src}/firefox" ]]; then
    echo "ERROR: Packaged firefox binary not executable at: ${staged_src}/firefox" >&2
    return 1
  fi

  mkdir -p "$WRAP_DIR"
  rm -rf -- "$staging_dir" "$backup_dir"
  cp -a -- "$staged_src" "$staging_dir"

  write_policies_json "${staging_dir}/distribution/policies.json" "$xpi_url"

  if [[ -e "$APP_DIR" ]]; then
    mv -- "$APP_DIR" "$backup_dir"
  fi

  if ! mv -- "$staging_dir" "$APP_DIR"; then
    if [[ -e "$backup_dir" && ! -e "$APP_DIR" ]]; then
      mv -- "$backup_dir" "$APP_DIR" || true
    fi
    echo "ERROR: Failed to swap staged VOiDFOX app into ${APP_DIR}" >&2
    return 1
  fi

  rm -rf -- "$backup_dir"
}

write_wrappers() {
  local ffbin_q=""
  local desktop_id_q=""
  local profile_dir_q=""
  local diag_dir_q=""
  local run_sh_q=""

  ffbin_q="$(shell_single_quote "${APP_DIR}/firefox")"
  desktop_id_q="$(shell_single_quote "${DESKTOP_ID}")"
  profile_dir_q="$(shell_single_quote "${PROFILE_DIR}")"
  diag_dir_q="$(shell_single_quote "${VOIDFOX_DIAG_DIR}")"
  run_sh_q="$(shell_single_quote "${WRAP_DIR}/run.sh")"

  mkdir -p "$WRAP_DIR"
  rm -f -- \
    "$WRAP_DIR/run.sh" \
    "$WRAP_DIR/run-x11.sh" \
    "$WRAP_DIR/run-safe-mode.sh" \
    "$WRAP_DIR/run-gfx-log.sh"

  cat > "$WRAP_DIR/run.sh" << EOF
#!/usr/bin/env bash
set -euo pipefail

export MOZ_ENABLE_WAYLAND="\${MOZ_ENABLE_WAYLAND:-1}"

# Must match ${DESKTOP_ID}.desktop and StartupWMClass for KDE grouping.
export MOZ_APP_REMOTINGNAME=${desktop_id_q}

FFBIN=${ffbin_q}
DEFAULT_PROFILE_DIR=${profile_dir_q}
DEFAULT_DIAG_DIR=${diag_dir_q}
PROFILE_DIR="\${PROFILE_DIR:-\$DEFAULT_PROFILE_DIR}"
VOIDFOX_DIAG_DIR="\${VOIDFOX_DIAG_DIR:-\$DEFAULT_DIAG_DIR}"

if [[ "\${VOIDFOX_LOG_GFX:-0}" == "1" ]]; then
  if ! mkdir -p "\$VOIDFOX_DIAG_DIR"; then
    echo "WARN: Could not create diagnostics dir: \$VOIDFOX_DIAG_DIR" >&2
  fi
  export MOZ_LOG="\${MOZ_LOG:-PlatformDecoderModule:5,GfxInfo:5,WidgetWayland:5,Widget:3}"
  export MOZ_LOG_FILE="\${MOZ_LOG_FILE:-\$VOIDFOX_DIAG_DIR/voidfox-gfx.log}"
fi

has_profile_or_meta_arg=0
for arg in "\$@"; do
  case "\$arg" in
    -P|--profile|-profile|--profile=*|-profile=*|--ProfileManager|-ProfileManager|--version|-v|-h|--help)
      has_profile_or_meta_arg=1
      break
      ;;
  esac
done

if [[ "\${VOIDFOX_SAFE_MODE:-0}" == "1" ]]; then
  set -- --safe-mode "\$@"
fi

if (( has_profile_or_meta_arg == 0 )); then
  set -- --profile "\$PROFILE_DIR" "\$@"
fi

exec "\$FFBIN" --name ${desktop_id_q} --class ${desktop_id_q} "\$@"
EOF

  cat > "$WRAP_DIR/run-x11.sh" << EOF
#!/usr/bin/env bash
set -euo pipefail

export MOZ_ENABLE_WAYLAND=0
exec ${run_sh_q} "\$@"
EOF

  cat > "$WRAP_DIR/run-safe-mode.sh" << EOF
#!/usr/bin/env bash
set -euo pipefail

export VOIDFOX_SAFE_MODE=1
exec ${run_sh_q} "\$@"
EOF

  cat > "$WRAP_DIR/run-gfx-log.sh" << EOF
#!/usr/bin/env bash
set -euo pipefail

export VOIDFOX_LOG_GFX=1
exec ${run_sh_q} "\$@"
EOF

  chmod 0755 \
    "$WRAP_DIR/run.sh" \
    "$WRAP_DIR/run-x11.sh" \
    "$WRAP_DIR/run-safe-mode.sh" \
    "$WRAP_DIR/run-gfx-log.sh"
}

write_desktop_entry() {
  local desktop_file="$1"
  local exec_path_q=""

  exec_path_q="$(desktop_exec_quote "${WRAP_DIR}/run.sh")"

  mkdir -p "$(dirname -- "$desktop_file")"
  rm -f -- "$desktop_file"

  cat > "$desktop_file" << EOF
[Desktop Entry]
Type=Application
Version=1.0
Name=${APP_NAME}
Comment=Built from source - VOiDFOX
Exec=${exec_path_q} %U
Icon=${ICON_NAME}
Terminal=false
Categories=Network;WebBrowser;
StartupNotify=true
StartupWMClass=${DESKTOP_ID}
MimeType=text/html;text/xml;application/xhtml+xml;application/xml;application/pdf;x-scheme-handler/http;x-scheme-handler/https;application/x-extension-htm;application/x-extension-html;application/x-extension-shtml;application/x-extension-xht;application/x-extension-xhtml;
EOF

  chmod 0644 "$desktop_file"
}

install_desktop_integration() {
  local icon_theme="${XDG_DATA_HOME}/icons/hicolor"
  local icon_dest="${icon_theme}/scalable/apps/${ICON_NAME}.svg"
  local desktop_file="${XDG_DATA_HOME}/applications/${DESKTOP_ID}.desktop"
  local cache_tool=""

  validate_paths
  validate_icon_source
  if [[ ! -x "${APP_DIR}/firefox" ]]; then
    echo "ERROR: Packaged browser missing or not executable: ${APP_DIR}/firefox" >&2
    return 1
  fi

  if [[ ! -f "${icon_theme}/index.theme" ]]; then
    install -Dm 0644 /usr/share/icons/hicolor/index.theme "${icon_theme}/index.theme"
  fi
  if [[ ! "$ICON_SOURCE" -ef "$icon_dest" ]]; then
    install -Dm 0644 -- "$ICON_SOURCE" "$icon_dest"
  fi

  write_wrappers
  write_desktop_entry "$desktop_file"
  if command -v desktop-file-validate >/dev/null 2>&1; then
    desktop-file-validate "$desktop_file"
  fi

  if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -f -t "$icon_theme" ||
      echo "WARN: gtk-update-icon-cache failed for ${icon_theme}" >&2
  fi
  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "${XDG_DATA_HOME}/applications" ||
      echo "WARN: update-desktop-database failed for ${XDG_DATA_HOME}/applications" >&2
  fi
  for cache_tool in kbuildsycoca6 kbuildsycoca5 kbuildsycoca; do
    if command -v "$cache_tool" >/dev/null 2>&1; then
      "$cache_tool" || echo "WARN: ${cache_tool} failed" >&2
      break
    fi
  done

  echo "Desktop file: ${desktop_file}"
  echo "Icon installed: ${icon_dest}"
}

launch_speedometer() {
  if [[ -z "${WAYLAND_DISPLAY:-}" && -z "${DISPLAY:-}" ]]; then
    echo "INFO: No graphical display. Skipping Speedometer 3.1."
    return 0
  fi

  local browser="${APP_DIR}/firefox"
  local policy="${APP_DIR}/distribution/policies.json"
  local theme_install_pref=""
  if [[ -f "$policy" ]]; then
    # Firefox records the exact Extensions.Install list in this preference.
    # Seed it only in the benchmark profile to skip the packaged theme install.
    theme_install_pref="$(jq -r '
      .policies.Extensions.Install // empty
      | "user_pref(\"browser.policies.runOncePerModification.extensionsInstall\", \(tojson | @json));"
    ' "$policy")"
  fi

  setsid bash -euc '
    TMP_PROFILE="$(mktemp -d "${TMPDIR:-/tmp}/voidfox-speedometer.XXXXXX")"
    trap "rm -rf -- \"\$TMP_PROFILE\"" EXIT

    if [[ -n "${DISPLAY:-}" ]]; then
      export XAUTHORITY="${XAUTHORITY:-$HOME/.Xauthority}"
    fi
    export HOME="$TMP_PROFILE/home"
    export XDG_CONFIG_HOME="$HOME/.config"
    export XDG_CACHE_HOME="$HOME/.cache"
    export XDG_DATA_HOME="$HOME/.local/share"
    export XDG_STATE_HOME="$HOME/.local/state"
    mkdir -p "$HOME"

    cat > "$TMP_PROFILE/user.js" << "PREFS"
user_pref("extensions.enabledScopes", 1);
user_pref("extensions.installDistroAddons", false);
user_pref("extensions.systemAddon.update.enabled", false);
PREFS
    if [[ -n "$3" ]]; then
      printf "%s\n" "$3" >> "$TMP_PROFILE/user.js"
    fi

    export MOZ_APP_REMOTINGNAME="$2"
    "$1" --name "$2" --class "$2" -no-remote -profile "$TMP_PROFILE" \
      "https://browserbench.org/Speedometer3.1/"
  ' bash "$browser" "$DESKTOP_ID" "$theme_install_pref" </dev/null >/dev/null 2>&1 &
  echo "Starting Speedometer 3.1 with a temporary profile."
}

scrub_mimeapps_file() {
  local mimeapps_file="$1"
  shift
  [[ -f "$mimeapps_file" && $# -gt 0 ]] || return 0

  python3 - "$mimeapps_file" "$@" << 'PY'
import os
import stat
import sys
import tempfile

orig_path = sys.argv[1]
stale_ids = set(sys.argv[2:])
real_path = os.path.realpath(orig_path)

with open(real_path, "r", encoding="utf-8", errors="replace") as fh:
    lines = fh.readlines()

changed = False
out_lines = []

for line in lines:
    stripped = line.strip()
    if not stripped or stripped.startswith("#") or stripped.startswith("[") or "=" not in line:
        out_lines.append(line)
        continue

    key, rhs = line.split("=", 1)
    newline = "\r\n" if line.endswith("\r\n") else ("\n" if line.endswith("\n") else "")
    rhs_body = rhs.rstrip("\r\n")
    had_trailing_semi = rhs_body.endswith(";")
    handlers = [h for h in rhs_body.split(";") if h]
    kept = [h for h in handlers if h not in stale_ids]

    if len(kept) == len(handlers):
        out_lines.append(line)
        continue

    changed = True
    if not kept:
        continue

    new_rhs = ";".join(kept) + (";" if had_trailing_semi else "")
    out_lines.append(f"{key}={new_rhs}{newline}")

if not changed:
    raise SystemExit(0)

st = os.stat(real_path)
dir_name = os.path.dirname(real_path) or "."
fd, tmp_path = tempfile.mkstemp(prefix=".mimeapps.voidfox-", dir=dir_name)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as out:
        out.writelines(out_lines)
    os.chmod(tmp_path, stat.S_IMODE(st.st_mode))
    os.replace(tmp_path, real_path)
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
PY
}

run_dry_run() {
  echo "VOiDFOX dry-run"
  echo "Repo: ${SCRIPT_DIR}"
  echo "Build dir (nuked on build): ${BUILD_DIR}"
  echo "Wrapper dir: ${WRAP_DIR}"
  echo "App dir (atomic install target): ${APP_DIR}"
  echo "Profile: ${PROFILE_DIR}"
  echo "Icon source: ${ICON_SOURCE}"
  echo "XDG_CONFIG_HOME: ${XDG_CONFIG_HOME}"
  echo "XDG_DATA_HOME: ${XDG_DATA_HOME}"
  echo "Git source: ${FIREFOX_GIT_URL}"
  if display_is_reachable; then
    echo "PGO display mode: desktop session (set VOIDFOX_PGO_HEADLESS=1 for headless)"
  else
    echo "PGO display mode: headless (MOZ_HEADLESS=1)"
  fi
  echo

  validate_paths
  check_required_tools
  validate_icon_source
  check_running_instance_before_nuke

  echo
  echo "Generated mozconfig:"
  generate_mozconfig
  echo
  echo "Dry-run passed (no files modified)."
}

main() {
  if (( $# > 1 )); then
    echo "ERROR: Too many arguments: $*" >&2
    usage >&2
    exit 2
  fi

  case "${1:-}" in
    "")
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --dry-run|dry-run)
      run_dry_run
      exit $?
      ;;
    --install-desktop)
      install_desktop_integration
      exit 0
      ;;
    --doctor|doctor)
      run_doctor
      exit $?
      ;;
    --reset-risky-prefs|reset-risky-prefs)
      reset_risky_prefs
      exit $?
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac

  banner "FIREFOX - VOiD NIGHTLY EDITION"
  banner "SACRIFICING 9950X3D TO THE VOiD"

  # =========================
  # Phase 1: Safety checks
  # =========================
  banner "PHASE 1: SETTINGS VARIABLES"
  validate_paths

  # =========================
  # Phase 2: Dependency & preflight checks
  # =========================
  banner "PHASE 2: CHECKING RITUAL TOOLS"
  check_required_tools
  validate_icon_source
  check_running_instance_before_nuke

  # =========================
  # Phase 3: Remove old build tree
  # =========================
  banner "PHASE 3: NUKING FROM ORBIT"

  local p=""
  for p in "${NUKE_TARGETS[@]}"; do
    rm -rf -- "$p"
    if [[ -e "$p" ]]; then
      echo "ERROR: Failed to remove ${p}" >&2
      exit 1
    fi
  done

  mkdir -p "$BUILD_DIR"
  cd "$BUILD_DIR"

  # =========================
  # Phase 4: Clone source + mach bootstrap
  # =========================
  banner "PHASE 4: DOWNLOADING SOURCE + BOOTSTRAP"

  git clone -n "$FIREFOX_GIT_URL" "$BUILD_DIR/firefox"
  git -C "$BUILD_DIR/firefox" config pull.ff only
  git -C "$BUILD_DIR/firefox" -c checkout.workers=0 checkout main --

  if [[ ! -d "$BUILD_DIR/firefox/.git" ]]; then
    echo "ERROR: $BUILD_DIR/firefox clone failed." >&2
    exit 1
  fi

  # Isolate mach from ambient shell build settings.
  unset MOZCONFIG MOZ_OBJDIR CFLAGS CXXFLAGS LDFLAGS RUSTFLAGS

  (
    cd "$BUILD_DIR/firefox"
    ./mach --no-interactive bootstrap \
      --application-choice=browser \
      --no-system-changes \
      --no-agentic-tools
  )

  banner "FIREFOX SUMMONED"

  cat << 'EOF'
              _..--""""--.._
      _   .-""             .----.
     /( .'      _         /.--.. `.
    :  \_..._.-'/         `   .--.\`.
    |.-'       (             `  `. | \
   .'         | `-._            _ |, (
  /       .-   \  |/            `)\)\|.
 / _    .'      \""              ;|  '|
|/'    :   .---. \            ,_|'  . |
'| ,   | .::.(  `-'            )`\  )`|
 |(      ;:.  `.___.---.       | |  | :
 |'      '::          __)    , :    ' :
  ;       `.:.`. __.-'      /|/ /..' :
   \            `._       .' ' / '  /
    \ `\.`.        `-----'   .' '  /
     `.  `\`_             .-'  / .'
       `.       `-----      . '.'
         `-.                .-'
            `--..._____...-'
EOF

  # =========================
  # Phase 5: Enter source tree & log revision
  # =========================
  banner "PHASE 5: SOURCE REVISION"

  cd "$BUILD_DIR/firefox"
  git log -n 1 --oneline

  # =========================
  # Phase 6: Toolchain + Mozconfig
  # =========================
  banner "PHASE 6: MOZCONFIG FOR 9950X3D + WAYLAND"

  # Cross-language ThinLTO and Cargo build scripts need Firefox CI's
  # revision-selected Rust so its LLVM version matches Clang.
  mkdir -p "$BUILD_DIR/toolchains"
  (
    cd "$BUILD_DIR/toolchains"
    "$BUILD_DIR/firefox/mach" artifact toolchain --from-build linux64-rust
  )

  local tool=""
  for tool in rustc cargo rustdoc rustfmt; do
    if [[ ! -x "$BUILD_DIR/toolchains/rustc/bin/${tool}" ]]; then
      echo "ERROR: Expected toolchain binary missing or not executable: $BUILD_DIR/toolchains/rustc/bin/${tool}" >&2
      exit 1
    fi
  done

  generate_mozconfig > "$BUILD_DIR/firefox/mozconfig"
  export MOZCONFIG="$BUILD_DIR/firefox/mozconfig"

  banner "MOZCONFIG"
  cat "$MOZCONFIG"

  # =========================
  # Phase 7: Build & Package
  # =========================
  banner "PHASE 7: PGO + THINLTO BUILD & PACKAGE"

  if display_is_reachable; then
    ./mach build
  else
    echo "INFO: Running PGO build with MOZ_HEADLESS=1."
    env MOZ_HEADLESS=1 ./mach build
  fi

  ./mach package

  local top_objdir=""
  top_objdir="$(extract_top_objdir || true)"

  if [[ -z "$top_objdir" ]]; then
    echo "ERROR: TOP_OBJDIR empty. mach environment failed." >&2
    exit 1
  fi

  local staged_app="${top_objdir}/dist/firefox"
  if [[ ! -d "$staged_app" || ! -x "${staged_app}/firefox" ]]; then
    echo "ERROR: Could not find packaged Firefox at: ${staged_app}" >&2
    exit 1
  fi

  if [[ ! -f "${staged_app}/omni.ja" ]]; then
    echo "WARN: Expected packaged omni.ja not found at: ${staged_app}/omni.ja"
  fi

  echo "Top objdir: $top_objdir"
  print_build_config_summary "${top_objdir}/config.status.json"

  # =========================
  # Phase 8: Stage packaged app + theme policy
  # =========================
  banner "PHASE 8: INSTALLING APP + ICY VOID OLED THEME"

  local addon_slug="icy-void-oled"
  local xpi_url=""
  xpi_url="$(resolve_theme_xpi_url "$addon_slug")"
  echo "Theme XPI URL: ${xpi_url}"

  install_staged_app "$staged_app" "$xpi_url"

  # =========================
  # Phase 9: Install desktop integration
  # =========================
  banner "PHASE 9: INSTALL DESKTOP INTEGRATION"

  install_desktop_integration

  # =========================
  # Phase 10: Set defaults
  # =========================
  banner "PHASE 10: SETTING VOiDFOX DEFAULTS"

  local f=""
  local exec_line=""
  local stale_desktops=()
  for f in "${XDG_DATA_HOME}/applications"/userapp-Nightly-*.desktop; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    exec_line="$(sed -n 's/^Exec=//p' "$f")"
    case "$exec_line" in
      "${WRAP_DIR}/run.sh"|"\"${WRAP_DIR}/run.sh\""|"${WRAP_DIR}/run.sh "*|"\"${WRAP_DIR}/run.sh\" "*|\
      "${APP_DIR}/firefox"|"\"${APP_DIR}/firefox\""|"${APP_DIR}/firefox "*|"\"${APP_DIR}/firefox\" "*)
        rm -- "$f"
        stale_desktops+=("${f##*/}")
        echo "Removed duplicate VOiDFOX desktop entry: ${f}"
        ;;
    esac
  done
  for f in "${XDG_CONFIG_HOME}/mimeapps.list" "${XDG_DATA_HOME}/applications/mimeapps.list"; do
    scrub_mimeapps_file "$f" "${stale_desktops[@]}"
  done

  local mime=""
  for mime in x-scheme-handler/http x-scheme-handler/https text/html application/xhtml+xml application/pdf; do
    if ! xdg-mime default "${DESKTOP_ID}.desktop" "$mime"; then
      echo "WARN: xdg-mime default failed for ${mime}" >&2
    fi
  done

  xdg-settings set default-web-browser "${DESKTOP_ID}.desktop" || true

  # =========================
  # Phase 11: Verify defaults
  # =========================
  banner "PHASE 11: VERIFY DEFAULTS"

  local expected_desktop="${DESKTOP_ID}.desktop"
  local actual=""
  local verify_warnings=0

  for mime in x-scheme-handler/http x-scheme-handler/https text/html application/pdf; do
    actual="$(xdg-mime query default "$mime" 2>/dev/null || true)"
    if [[ "$actual" == "$expected_desktop" ]]; then
      echo "OK   ${mime}: ${actual}"
    else
      echo "WARN ${mime}: '${actual:-unset}' (expected '${expected_desktop}')"
      verify_warnings=$((verify_warnings + 1))
    fi
  done

  actual="$(xdg-settings get default-web-browser 2>/dev/null || true)"
  if [[ "$actual" == "$expected_desktop" ]]; then
    echo "OK   default-web-browser: ${actual}"
  else
    echo "WARN default-web-browser: '${actual:-unset}' (expected '${expected_desktop}')"
    verify_warnings=$((verify_warnings + 1))
  fi

  echo
  banner "MISSION COMPLETE"

  echo "Run it from KDE app launcher: ${APP_NAME}"
  echo "Or from terminal: ${WRAP_DIR}/run.sh"
  echo "Installed app: ${APP_DIR}"
  if (( verify_warnings > 0 )); then
    echo "NOTE: ${verify_warnings} desktop default check(s) did not match ${expected_desktop} (normal in headless/SSH sessions)."
  fi

  local running_pid=""
  running_pid="$(profile_lock_pid || true)"
  if [[ -n "$running_pid" ]]; then
    echo "NOTE: VOiDFOX (PID ${running_pid}) is currently open; restart VOiDFOX to launch the newly built version."
  fi

  echo
  echo "Important: do not use Firefox/Nightly's internal 'Set as default browser' button yet."
  echo "It can regenerate userapp-Nightly-*.desktop and bypass the VOiDFOX wrapper."

  launch_speedometer
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
