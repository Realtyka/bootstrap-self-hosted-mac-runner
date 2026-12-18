#!/usr/bin/env bash
set -euo pipefail

# ==================================================
# REQUIRED VERSIONS (FAIL IF NOT EXACT)
# ==================================================
REQUIRED_XCODE_VERSION="27.2"
REQUIRED_NODE_VERSION="24.16.0"
REQUIRED_RUBY_VERSION="3.1.2"
REQUIRED_COCOAPODS_VERSION="1.16.2"
NVM_VERSION="v0.40.4"

# Xcode 27 raised the floor from macOS 26.2 to macOS 26.6. An older runner can
# install Xcode 27.2 but the app will refuse to launch, so fail before the
# multi-gigabyte download rather than halfway through provisioning.
REQUIRED_MACOS_VERSION="26.6"

# Simulator runtime pinning.
#
# Deliberately NOT pinned here: the required version is the iOS SDK version of
# the selected Xcode, read off the toolchain at run time (IOS_SDK_VERSION, in
# the iOS platform section). Apple does not keep runtime versions in step with
# Xcode minor versions — Xcode 26.6 ships the iOS 26.5 SDK and no "iOS 26.6"
# runtime exists — so a literal pin would need re-editing on every Xcode bump,
# and a major-only pin ("any iOS 26.x") is actively harmful; see that section.
REQUIRED_SIM_DEVICE_TYPE="iPhone 17 Pro"
# Optional escape hatch if runtime install isn't supported automatically:
# Provide a local path to a downloaded runtime DMG matching the SDK version
# Example: export IOS_RUNTIME_DMG_PATH="/path/to/iOS_26.5_Simulator_Runtime.dmg"
IOS_RUNTIME_DMG_PATH="${IOS_RUNTIME_DMG_PATH:-}"

# Superseded toolchains removed by this script. Exact versions only, so anything
# installed on a runner outside this script is left alone.
LEGACY_XCODE_VERSIONS=("16.4" "26.0")
LEGACY_NODE_VERSIONS=("22.12.0")

# Previous Xcode kept installed during a switch-over, together with the iOS
# simulator runtime that matches its SDK. Workflows on branches that have not
# picked up the new Xcode still set DEVELOPER_DIR to this one, and without that
# runtime its device archives fail with "iOS <ver> is not installed". Never
# installed or selected by this script: it is only spared from the runtime
# cleanup. Once every branch builds with REQUIRED_XCODE_VERSION, move the
# version to LEGACY_XCODE_VERSIONS and empty this list.
RETAINED_XCODE_VERSIONS=("26.6")

# ==================================================
# Helpers
# ==================================================
log() { echo -e "\n\033[1;34m==>\033[0m $*"; }
die() { echo -e "\n\033[1;31mERROR:\033[0m $*" >&2; exit 1; }
command_exists() { command -v "$1" >/dev/null 2>&1; }

# True when $1 >= $2, comparing dotted version strings.
version_gte() {
  [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]
}

# ==================================================
# Command Line Tools helpers
# ==================================================
# Every developer shim in /usr/bin (git, clang, xcodebuild, xcrun) resolves
# through the active developer directory. With none set they all fail with
# "No developer tools were found, requesting install." — which is how a runner
# ends up with a Homebrew that can never run `brew update`.
developer_dir_is_usable() {
  local dir
  dir="$(/usr/bin/xcode-select -p 2>/dev/null)" || return 1
  [[ -n "${dir}" && -d "${dir}" ]] || return 1
  /usr/bin/git --version >/dev/null 2>&1
}

# Headless CLT install. `xcode-select --install` is deliberately NOT used: it
# opens a GUI dialog nobody can click on an unattended runner. softwareupdate
# only offers the CLT package while the sentinel file exists — that pairing is
# the long-standing non-interactive route.
install_command_line_tools() {
  local sentinel="/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress"
  local label rc=0
  sudo touch "${sentinel}"
  # Newest label wins: several "Command Line Tools for Xcode-<ver>" rows can be
  # offered at once, and sort -V orders them by version rather than by the order
  # softwareupdate happens to print them in.
  label="$(softwareupdate -l 2>/dev/null \
           | awk -F'Label: ' '/Label: Command Line Tools/ {print $2}' \
           | sort -V | tail -n1)"
  if [[ -n "${label}" ]]; then
    log "Installing ${label} (this takes a few minutes)..."
    sudo softwareupdate -i "${label}" --verbose || rc=1
  else
    rc=1
  fi
  sudo rm -f "${sentinel}"
  return "${rc}"
}

# ==================================================
# Xcode uninstall helpers
# ==================================================
# `xcodes installed <version>` is the only non-interactive presence probe: it
# prints the app bundle path and exits 0, or exits 1 when the version is absent.
#
# Deliberately NOT used here:
#   * `xcodes installed | grep "^<ver>\b"` — the `.` is a regex wildcard and the
#     `\b` sits on the 0/. boundary, so `^26.0\b` also matches a `26.0.1` row.
#   * a constructed path — xcodes always writes three version components, so
#     `xcodes install 26.6` yields /Applications/Xcode-26.6.0.app and a
#     hand-rolled `Xcode-26.6.app` guess would never match.
#
# xcodes logs everything through print() — including errors — to stdout, and an
# unparseable version makes `installed` dump the entire table and still exit 0.
# So require a zero exit AND a single-line path to an existing bundle.
xcode_path_for_version() {
  local version="$1" out
  command_exists xcodes || return 1
  out="$(xcodes installed "${version}" --no-color 2>/dev/null)" || return 1
  [[ "${out}" == *$'\n'* ]] && return 1          # multi-line => the whole table
  [[ "${out}" == /*.app && -d "${out}" ]] || return 1
  printf '%s\n' "${out}"
}

# True when the given app bundle is what xcode-select currently points at.
xcode_is_selected() {
  local selected
  selected="$(xcode-select -p 2>/dev/null || true)"
  [[ -n "${selected}" && "${selected}" == "${1}/"* ]]
}

_uninstall_xcode_bundle() {
  local version="$1" app="$2"
  # A running Xcode or Simulator from this bundle blocks the delete. Anchored to
  # the bundle path so the pattern cannot match this script itself.
  pkill -f "^${app}/Contents/MacOS/" 2>/dev/null || true

  log "Uninstalling Xcode ${version} (${app})..."
  # --empty-trash : without it the ~30 GB bundle only moves to ~/.Trash and the
  #                 runner's disk is never actually reclaimed. Nothing empties
  #                 the Trash on a headless auto-login box.
  # </dev/null    : if the version disappears between the probe and this call,
  #                 xcodes falls back to an INTERACTIVE picker (it calls
  #                 readLine on stdin). On a TTY that hangs provisioning
  #                 forever; at EOF it exits non-zero instead.
  # no sudo       : xcodes deletes as the invoking user (/Applications is
  #                 drwxrwxr-x root:admin); sudo would relocate its config,
  #                 keychain and Trash to /var/root.
  if ! xcodes uninstall "${version}" --empty-trash --no-color </dev/null; then
    die "xcodes uninstall ${version} failed (bundle still at ${app})"
  fi
  if [[ -d "${app}" ]]; then
    die "Xcode ${version} still present at ${app} after uninstall"
  fi
  log "Xcode ${version} removed"
}

# Strict: idempotent no-op when absent, hard failure when the target is the
# currently selected Xcode. Use only AFTER the replacement has been selected.
uninstall_xcode_if_present() {
  local version="$1" app
  if ! app="$(xcode_path_for_version "${version}")"; then
    log "Xcode ${version} is not installed — nothing to uninstall"
    return 0
  fi
  if xcode_is_selected "${app}"; then
    die "Refusing to uninstall Xcode ${version}: it is the currently selected Xcode.
     Select Xcode ${REQUIRED_XCODE_VERSION} first (sudo xcode-select -s <app>/Contents/Developer)."
  fi
  _uninstall_xcode_bundle "${version}" "${app}"
}

# Opportunistic: used BEFORE the replacement is selected, to cap peak disk use.
# Skips (never aborts) when the target is the selected Xcode — removing it there
# would leave /var/db/xcode_select_link dangling, and xcode-select does not fall
# back, so every later xcodebuild/xcrun call would fail. The strict pass removes
# it once Xcode ${REQUIRED_XCODE_VERSION} is active.
try_uninstall_xcode() {
  local version="$1" app
  app="$(xcode_path_for_version "${version}")" || return 0
  if xcode_is_selected "${app}"; then
    log "Xcode ${version} is currently selected — deferring removal until ${REQUIRED_XCODE_VERSION} is active"
    return 0
  fi
  _uninstall_xcode_bundle "${version}" "${app}"
}

# ==================================================
# macOS version floor (FAIL FAST)
# ==================================================
# First real statement in the script on purpose: sw_vers and sort -V are both in
# the base system, so this can run before Homebrew, before any download, and
# before anything is removed.
MACOS_VERSION="$(sw_vers -productVersion)"
version_gte "${MACOS_VERSION}" "${REQUIRED_MACOS_VERSION}" \
  || die "Xcode ${REQUIRED_XCODE_VERSION} requires macOS ${REQUIRED_MACOS_VERSION} or later; this host runs ${MACOS_VERSION}. Upgrade macOS before provisioning this runner."
log "macOS OK: ${MACOS_VERSION}"

# ==================================================
# 0) Command Line Tools (git, clang) — BEFORE Homebrew
# ==================================================
# Ordering is load-bearing. Homebrew's own installer normally drags the CLT in,
# but the Homebrew step below skips that installer whenever brew already exists,
# so a runner that acquired Homebrew by any other route (tarball, restored disk
# image, another provisioning script) reaches `brew update` with no git at all.
#
# CLT rather than Xcode is the right early dependency: it supplies git and clang
# on a virgin box, installs unattended, and needs neither an Apple ID nor a 12 GB
# download. Xcode cannot go first — `xcodes` is installed into $(brew --prefix)/bin,
# so Homebrew necessarily precedes it.
log "Ensuring Command Line Tools (git, clang)..."
if ! developer_dir_is_usable; then
  # Common on a runner whose selected Xcode was deleted out from under
  # xcode-select: the CLT are on disk but nothing points at them.
  if [[ -x /Library/Developer/CommandLineTools/usr/bin/git ]]; then
    log "Command Line Tools present but not active — selecting them"
    sudo xcode-select -s /Library/Developer/CommandLineTools
  fi
  if ! developer_dir_is_usable; then
    install_command_line_tools \
      || die "Could not install the Command Line Tools automatically. Run 'xcode-select --install' on this host, finish the dialog, then re-run this script."
    if ! developer_dir_is_usable && [[ -x /Library/Developer/CommandLineTools/usr/bin/git ]]; then
      sudo xcode-select -s /Library/Developer/CommandLineTools
    fi
  fi
  developer_dir_is_usable \
    || die "Command Line Tools still unusable after install. git is required before Homebrew can run."
fi
# Only ever reached without touching an already-valid selection, so a runner that
# already has an Xcode selected keeps it — the Xcode step below owns that choice.
log "Developer tools OK: $(/usr/bin/xcode-select -p) ($(/usr/bin/git --version))"

# ==================================================
# 1) Homebrew (official installer)
# ==================================================
log "Ensuring Homebrew is installed..."

# Ensure brew is on PATH (Apple Silicon + Intel)
if [[ -x /opt/homebrew/bin/brew ]]; then
  eval "$(/opt/homebrew/bin/brew shellenv)"
elif [[ -x /usr/local/bin/brew ]]; then
  eval "$(/usr/local/bin/brew shellenv)"
fi

if ! command_exists brew; then
  log "Installing Homebrew..."
  # Fetched to a file rather than `bash -c "$(curl ...)"`: with -f -s a failed
  # fetch prints nothing and expands to the empty string, so `bash -c ""` exits 0
  # and the run sails on to `brew update` as though Homebrew had been installed.
  HOMEBREW_INSTALLER="$(mktemp -t homebrew-install)"
  curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh \
    -o "${HOMEBREW_INSTALLER}" \
    || die "Could not download the Homebrew installer from raw.githubusercontent.com."
  [[ -s "${HOMEBREW_INSTALLER}" ]] || die "Homebrew installer downloaded empty."
  /bin/bash "${HOMEBREW_INSTALLER}"
  rm -f "${HOMEBREW_INSTALLER}"
  # Set up PATH after fresh install
  if [[ -x /opt/homebrew/bin/brew ]]; then
    eval "$(/opt/homebrew/bin/brew shellenv)"
  elif [[ -x /usr/local/bin/brew ]]; then
    eval "$(/usr/local/bin/brew shellenv)"
  else
    die "Homebrew installed but brew not found on PATH"
  fi
fi

# Best effort, never fatal. `brew update` hard-fails on a Homebrew that has no
# git repository — `brew config` reports "shallow or no git repository" — and it
# exits 1 printing NOTHING at all, so under `set -e` it killed the entire run
# with a blank screen and no diagnostic. Homebrew 4.x resolves formulae from the
# JSON API and refreshes that index during `brew install`, so the only cost of a
# skipped update is slightly staler metadata.
BREW_UPDATE_RC=0
brew update || BREW_UPDATE_RC=$?
if (( BREW_UPDATE_RC != 0 )); then
  log "Warning: 'brew update' exited ${BREW_UPDATE_RC} — continuing with the JSON API package index"
  if [[ ! -d "$(brew --repository)/.git" ]]; then
    log "  Cause: $(brew --repository) has no git repository, so 'brew update' can never succeed on this host. Reinstall Homebrew with the official installer to restore it."
  fi
fi

# ==================================================
# Xcode install (skip xcodes if already present)
# ==================================================
log "Ensuring Xcode ${REQUIRED_XCODE_VERSION} is installed..."

XCODE_ALREADY_INSTALLED=false
if command_exists xcodebuild; then
  CURRENT_XCODE_VERSION="$(xcodebuild -version 2>/dev/null | head -n1 | awk '{print $2}' || true)"
  if [[ "${CURRENT_XCODE_VERSION}" == "${REQUIRED_XCODE_VERSION}" ]]; then
    log "Xcode ${REQUIRED_XCODE_VERSION} is already installed and selected — skipping install"
    XCODE_ALREADY_INSTALLED=true
  fi
fi

# Ensure the xcodes binary. Hoisted out of the install branch on purpose: even on
# a re-run where the required Xcode is already selected we still need xcodes for
# the legacy cleanup below, and uninstalling requires no Apple ID.
# (Use the pre-built binary — the brew formula requires Xcode to compile from
# source, which defeats the purpose.)
if ! command_exists xcodes; then
  log "Installing xcodes (pre-built binary)..."
  curl -sL "https://github.com/XcodesOrg/xcodes/releases/latest/download/xcodes.zip" -o /tmp/xcodes.zip
  unzip -o /tmp/xcodes.zip -d /tmp
  install -m 755 /tmp/xcodes "$(brew --prefix)/bin/xcodes"
  rm -f /tmp/xcodes.zip /tmp/xcodes
fi

# Validate the download precondition BEFORE anything destructive runs. The
# pre-pass below permanently deletes Xcode bundles (xcodes --empty-trash calls
# removeItem, so there is no Trash copy to restore), and a missing Apple ID would
# otherwise abort the run *after* the old toolchain is gone but before the new one
# is installed — leaving the runner unable to build anything.
# xcodes README: you can provide Apple ID creds via XCODES_USERNAME / XCODES_PASSWORD
XCODE_NEEDS_DOWNLOAD=false
if [[ "${XCODE_ALREADY_INSTALLED}" == false ]] \
   && ! xcode_path_for_version "${REQUIRED_XCODE_VERSION}" >/dev/null; then
  if [[ -z "${XCODE_APPLE_ID:-}" || -z "${XCODE_APPLE_ID_PASSWORD:-}" ]]; then
    die "Xcode ${REQUIRED_XCODE_VERSION} is not installed and must be downloaded, which requires the XCODE_APPLE_ID and XCODE_APPLE_ID_PASSWORD env vars. Nothing has been removed — export them and re-run."
  fi
  export XCODES_USERNAME="${XCODE_APPLE_ID}"
  export XCODES_PASSWORD="${XCODE_APPLE_ID_PASSWORD}"
  XCODE_NEEDS_DOWNLOAD=true
fi

# Opportunistic legacy cleanup BEFORE the download, so a migrating runner never
# needs disk for three Xcodes plus a ~12 GB .xip at once.
log "Removing superseded Xcode versions (pre-pass)..."
for _legacy_xcode in "${LEGACY_XCODE_VERSIONS[@]}"; do
  try_uninstall_xcode "${_legacy_xcode}"
done

if [[ "${XCODE_ALREADY_INSTALLED}" == false ]]; then
  if [[ "${XCODE_NEEDS_DOWNLOAD}" == true ]]; then
    log "Downloading and installing Xcode ${REQUIRED_XCODE_VERSION} (this will take a while)..."
    xcodes install "${REQUIRED_XCODE_VERSION}" --select
  else
    log "Xcode ${REQUIRED_XCODE_VERSION} already installed — selecting it"
    xcodes select "${REQUIRED_XCODE_VERSION}"
  fi
fi

# Accept license (required for xcodebuild, CocoaPods, etc.)
sudo xcodebuild -license accept

# Install required system packages (CoreSimulator, simctl, etc.)
# This is critical: if a previous install was interrupted (e.g. SSH timeout),
# the Xcode app may exist but system components will be missing.
log "Installing Xcode first-launch system packages..."
sudo xcodebuild -runFirstLaunch

# Kill stale CoreSimulatorService — changing the active Xcode version causes a
# framework version mismatch (e.g. 1048 vs 1010.15) that makes simctl and runtime
# downloads fail. A migrating runner switches 16.4 -> 26.6 above, so this must
# run before the simctl functional check below.
log "Resetting CoreSimulatorService after Xcode version change..."
sudo killall -9 com.apple.CoreSimulator.CoreSimulatorService 2>/dev/null || true
sleep 2

# ==================================================
# Validate Xcode version (FAIL FAST)
# ==================================================
ACTUAL_XCODE_VERSION="$(xcodebuild -version | head -n1 | awk '{print $2}')"
[[ "${ACTUAL_XCODE_VERSION}" == "${REQUIRED_XCODE_VERSION}" ]] \
  || die "Xcode version mismatch: expected ${REQUIRED_XCODE_VERSION}, got ${ACTUAL_XCODE_VERSION}"
log "Xcode OK: ${ACTUAL_XCODE_VERSION}"

# Validate Xcode components are functional (catches partial installs)
if ! xcrun simctl list devicetypes >/dev/null 2>&1; then
  die "Xcode ${REQUIRED_XCODE_VERSION} appears broken (simctl not functional). Remove it and re-run this script:\n  xcodes uninstall ${REQUIRED_XCODE_VERSION} --empty-trash && xcodes install ${REQUIRED_XCODE_VERSION} --select"
fi

# ==================================================
# Remove superseded Xcode versions (strict pass)
# ==================================================
# Safe only here: Xcode ${REQUIRED_XCODE_VERSION} is installed, selected and
# validated, so neither legacy version can still be the xcode-select target.
log "Removing superseded Xcode versions..."
for _legacy_xcode in "${LEGACY_XCODE_VERSIONS[@]}"; do
  uninstall_xcode_if_present "${_legacy_xcode}"
done

# Both passes gate on `xcodes installed`, which resolves a bundle by reading its
# Info.plist. A bundle left half-deleted by an interrupted run has no readable
# version, so it reports as "not installed" forever and its disk is never
# reclaimed. Check the canonical path xcodes would have used and say so out loud.
# Warn rather than die: a leftover directory wastes disk but does not make the
# provisioned toolchain wrong, and failing here would block the runner for it.
for _legacy_xcode in "${LEGACY_XCODE_VERSIONS[@]}"; do
  _legacy_app="/Applications/Xcode-${_legacy_xcode}.0.app"
  if [[ -d "${_legacy_app}" ]]; then
    log "Warning: ${_legacy_app} still exists but xcodes cannot resolve its version (likely a partially deleted bundle from an interrupted run). Remove it manually to reclaim the disk:\n  rm -rf '${_legacy_app}'"
  fi
done
unset _legacy_xcode _legacy_app

# Simulator runtimes are CoreSimulator disk images under
# /Library/Developer/CoreSimulator, and CoreSimulator.framework lives in
# /Library/Developer/PrivateFrameworks — none of it sits inside an Xcode bundle,
# so the uninstalls cannot have removed a runtime. Prove it rather than assume.
xcrun simctl list runtimes >/dev/null \
  || die "simctl is broken after removing the superseded Xcode versions"

# ==================================================
# iOS platform (device SDK + matching simulator runtime)
# ==================================================
# This section is not simulator-only housekeeping — it gates device archives.
# Xcode reports its entire iOS platform as "not installed" unless the simulator
# runtime matching its own bundled iOS SDK is present, and in that state EVERY
# iOS destination becomes ineligible, including the "Any iOS Device" placeholder
# that `xcodebuild archive -destination 'generic/platform=iOS'` resolves to. Such
# a runner still builds and tests on a simulator, so it looks healthy, but every
# Fastlane build_app fails with:
#   error:iOS <ver> is not installed. Please download and install the platform
#         from Xcode > Settings > Components.
#
# Hence the required runtime version is the SDK version of the selected Xcode,
# resolved here rather than pinned. Matching on the major version alone ("any
# iOS 26.x") is the specific trap this replaces: CoreSimulator runtimes live
# under /Library/Developer, outside the Xcode bundle, so they survive an Xcode
# uninstall (see the check above) — a runtime left behind by a superseded Xcode
# satisfies a major-only test and silently suppresses the download the newly
# installed Xcode actually needs.
IOS_SDK_VERSION="$(xcrun --sdk iphoneos --show-sdk-version 2>/dev/null || true)"
[[ -n "${IOS_SDK_VERSION}" ]] \
  || die "Xcode ${REQUIRED_XCODE_VERSION} exposes no iPhoneOS SDK (xcrun --sdk iphoneos failed), so this runner cannot build for iOS at all. Reinstall it:\n  xcodes uninstall ${REQUIRED_XCODE_VERSION} --empty-trash && xcodes install ${REQUIRED_XCODE_VERSION} --select"

log "Ensuring the iOS ${IOS_SDK_VERSION} runtime (the SDK Xcode ${REQUIRED_XCODE_VERSION} builds against) and a '${REQUIRED_SIM_DEVICE_TYPE}' device exist..."

# Ensure the device type exists in this Xcode, and capture its identifier — the
# device creation below needs the identifier, not the display name. Anchored on
# the whole line so "iPhone 17 Pro" cannot be satisfied by an "iPhone 17 Pro Max"
# row. `sed -n …p` rather than the `;t;d` idiom: BSD sed rejects a label that is
# not the last thing on its line, so `;t;d` fails with "undefined label" here.
SIM_DEVICE_TYPE_ID="$(xcrun simctl list devicetypes 2>/dev/null \
  | sed -E -n "s/^${REQUIRED_SIM_DEVICE_TYPE} \((com\.apple\.CoreSimulator\.SimDeviceType\.[^)]+)\)$/\1/p" \
  | head -n1 || true)"
[[ -n "${SIM_DEVICE_TYPE_ID}" ]] \
  || die "Simulator device type '${REQUIRED_SIM_DEVICE_TYPE}' not found in this Xcode. Check Xcode version/components."

# Resolve the installed runtime matching the Xcode iOS SDK version. Runtime
# display names carry <major>.<minor> even for patch builds ("iOS 26.3 (26.3.1 -
# 23D8133)"), so the SDK version is matched against the name and anchored on the
# following space — otherwise 26.5 would also accept a future "iOS 26.50".
# Prints "<version> <identifier>", or nothing when it is not installed.
get_runtime_entry() {
  xcrun simctl list runtimes 2>/dev/null \
    | grep -E "^iOS ${IOS_SDK_VERSION//./\\.} " \
    | grep -v -i 'unavailable' \
    | sed -E 's/^iOS ([0-9.]+) .* - (com\.apple\.CoreSimulator\.SimRuntime\.[A-Za-z0-9.-]+).*$/\1 \2/' \
    | head -n1 || true
}

# Build identifier of that runtime ("23F77"). The build is the only key shared by
# `simctl list runtimes` and `simctl runtime list`, and the cleanup below needs
# it: the two commands disagree on the version column for patch releases, where a
# runtime `simctl list runtimes` names "iOS 26.3" appears as "iOS 26.3.1" in
# `simctl runtime list`. Matching those on version would fail to recognise the
# required image and delete it.
get_runtime_build() {
  local version="${1:-${IOS_SDK_VERSION}}"
  xcrun simctl list runtimes 2>/dev/null \
    | grep -E "^iOS ${version//./\\.} " \
    | grep -v -i 'unavailable' \
    | sed -E 's/^iOS [0-9.]+ \([0-9.]+ - ([0-9A-Za-z]+)\).*$/\1/' \
    | head -n1 || true
}

runtime_entry="$(get_runtime_entry)"

if [[ -z "${runtime_entry}" ]]; then
  log "iOS ${IOS_SDK_VERSION} runtime is not installed — Xcode ${REQUIRED_XCODE_VERSION} therefore treats its iOS platform as missing, which breaks device archives as well as simulator builds."

  # Primary: xcodebuild -downloadPlatform (Apple's native approach, Xcode 15+).
  # Fetches the platform matching the selected Xcode, which is exactly the
  # runtime version resolved above. Runs on every provisioning pass where that
  # runtime is absent — it must not be reachable only when NO iOS runtime exists.
  # sudo on purpose: the runtime installs under /Library/Developer, and without
  # it xcodebuild raises a GUI admin-auth prompt no one answers on a headless
  # runner. Consistent with -license accept / -runFirstLaunch above.
  log "Downloading the iOS ${IOS_SDK_VERSION} platform via xcodebuild..."
  set +e
  sudo xcodebuild -downloadPlatform iOS
  set -e
  runtime_entry="$(get_runtime_entry)"

  # Fallback: xcodes runtimes install, asked for the exact version Xcode wants
  # rather than the newest on offer — a newer runtime does not satisfy Xcode.
  if [[ -z "${runtime_entry}" ]] && command_exists xcodes; then
    log "xcodebuild did not yield the iOS ${IOS_SDK_VERSION} runtime — falling back to xcodes..."
    if xcodes runtimes 2>/dev/null | grep -qE "^iOS ${IOS_SDK_VERSION//./\\.}( |$)"; then
      set +e
      xcodes runtimes install "iOS ${IOS_SDK_VERSION}"
      set -e
      runtime_entry="$(get_runtime_entry)"
    else
      log "xcodes offers no iOS ${IOS_SDK_VERSION} runtime"
    fi
  fi

  # Last resort: local DMG
  if [[ -z "${runtime_entry}" && -n "${IOS_RUNTIME_DMG_PATH}" ]]; then
    log "Trying simctl runtime add from DMG: ${IOS_RUNTIME_DMG_PATH}"
    [[ -f "${IOS_RUNTIME_DMG_PATH}" ]] || die "IOS_RUNTIME_DMG_PATH does not exist: ${IOS_RUNTIME_DMG_PATH}"
    xcrun simctl runtime add "${IOS_RUNTIME_DMG_PATH}"
    runtime_entry="$(get_runtime_entry)"
  fi

  # Hard failure on purpose. A runner missing this runtime provisions
  # "successfully" and then fails every device archive with "iOS
  # ${IOS_SDK_VERSION} is not installed", so refuse to hand one over rather than
  # letting the breakage surface later in a release build.
  [[ -n "${runtime_entry}" ]] \
    || die "Unable to install the iOS ${IOS_SDK_VERSION} runtime that Xcode ${REQUIRED_XCODE_VERSION} requires. Without it every iOS destination is ineligible and 'xcodebuild archive -destination generic/platform=iOS' fails with \"iOS ${IOS_SDK_VERSION} is not installed\".\nInstalled runtimes:\n$(xcrun simctl list runtimes 2>/dev/null || true)\nInstall it via Xcode > Settings > Components, or provide IOS_RUNTIME_DMG_PATH to the matching runtime DMG."
fi

RUNTIME_VERSION="${runtime_entry%% *}"
runtime_identifier="${runtime_entry##* }"
RUNTIME_BUILD="$(get_runtime_build)"
log "Runtime OK: iOS ${RUNTIME_VERSION} (${runtime_identifier}) — matches the iOS ${IOS_SDK_VERSION} SDK, so the iOS platform is complete and device archives can resolve 'generic/platform=iOS'"

# ==================================================
# Remove superseded simulator runtimes and stranded devices
# ==================================================
# Nothing else reclaims these. Runtime disk images are ~8 GB each and live under
# /Library/Developer/CoreSimulator, outside the Xcode bundle, so the image an
# uninstalled Xcode pulled in stays on disk forever; only the image matching the
# selected Xcode's SDK is ever used for a build, so the rest is dead weight that
# accumulates with every Xcode bump. Devices are worse: each keeps its data
# directory under ~/Library/Developer/CoreSimulator/Devices whether or not its
# runtime still exists.
#
# Deliberately placed after the required runtime is confirmed present, for the
# same reason the strict Xcode uninstall pass waits for Xcode
# ${REQUIRED_XCODE_VERSION} to be selected: never remove the old thing before the
# new one is proven. Warns rather than dies throughout — wasted disk does not make
# the provisioned toolchain wrong, and failing here would block a runner that is
# otherwise ready to serve jobs.
if [[ -z "${RUNTIME_BUILD}" ]]; then
  log "Warning: could not read the build of the iOS ${RUNTIME_VERSION} runtime, so superseded images cannot be told apart from the one this runner needs — skipping runtime cleanup rather than risk deleting the wrong image. Inspect and reclaim manually:\n  xcrun simctl runtime list"
else
  # Builds to keep: the required runtime, plus the runtime matching the SDK of
  # each retained Xcode that is still installed (see RETAINED_XCODE_VERSIONS).
  keep_runtime_args=(-e " ${RUNTIME_BUILD} ")
  # ${arr[@]+...}: an empty array trips `set -u` in macOS's bash 3.2.
  for _retained_xcode in ${RETAINED_XCODE_VERSIONS[@]+"${RETAINED_XCODE_VERSIONS[@]}"}; do
    _retained_app="$(xcode_path_for_version "${_retained_xcode}")" || continue
    _retained_sdk="$(DEVELOPER_DIR="${_retained_app}/Contents/Developer" xcrun --sdk iphoneos --show-sdk-version 2>/dev/null || true)"
    _retained_build=""
    if [[ -n "${_retained_sdk}" ]]; then
      _retained_build="$(get_runtime_build "${_retained_sdk}")"
    fi
    if [[ -n "${_retained_build}" ]]; then
      log "Keeping iOS ${_retained_sdk} runtime (build ${_retained_build}) for retained Xcode ${_retained_xcode}"
      keep_runtime_args+=(-e " ${_retained_build} ")
    else
      log "Warning: retained Xcode ${_retained_xcode} is installed but its iOS ${_retained_sdk:-?} runtime is not, so its device archives will fail. Install it with:\n  sudo DEVELOPER_DIR='${_retained_app}/Contents/Developer' xcodebuild -downloadPlatform iOS"
    fi
  done
  unset _retained_xcode _retained_app _retained_sdk _retained_build

  log "Removing superseded iOS simulator runtimes (keeping iOS ${RUNTIME_VERSION} build ${RUNTIME_BUILD} and any retained runtime)..."

  # Scoped to the "-- iOS --" section so watchOS/tvOS/visionOS images — which this
  # script does not manage — are left alone, and to rows starting "iOS " so the
  # trailing "Total Disk Images:" summary line is not mistaken for an entry.
  superseded_runtimes="$(xcrun simctl runtime list 2>/dev/null \
    | awk '
        /^== / { in_ios = 0; next }
        /^-- / { in_ios = ($0 == "-- iOS --"); next }
        in_ios && /^iOS / { print }
      ' \
    | sed -E 's/^iOS ([0-9.]+) \(([0-9A-Za-z]+)\) - ([0-9A-Fa-f-]{36}).*$/\1 \2 \3/' \
    | grep -v -F "${keep_runtime_args[@]}" || true)"

  if [[ -z "${superseded_runtimes}" ]]; then
    log "No superseded iOS runtime images on disk"
  else
    while read -r _rt_version _rt_build _rt_uuid; do
      # An unparsed row must never reach `runtime delete` with a garbage
      # argument, so require the image UUID to look like one.
      if [[ ! "${_rt_uuid}" =~ ^[0-9A-Fa-f-]{36}$ ]]; then
        log "  Warning: could not parse runtime row '${_rt_version} ${_rt_build} ${_rt_uuid}' — skipping"
        continue
      fi
      log "  Deleting iOS ${_rt_version} (${_rt_build})..."
      # </dev/null twice over: it stops any auth prompt from hanging a headless
      # runner, and stops the command from consuming this loop's input.
      xcrun simctl runtime delete "${_rt_uuid}" </dev/null \
        || log "  Warning: could not delete iOS ${_rt_version} (${_rt_build}). Reclaim it manually:\n    xcrun simctl runtime delete ${_rt_uuid}"
    done <<< "${superseded_runtimes}"
    unset _rt_version _rt_build _rt_uuid
  fi

  log "Runtime images remaining: $(xcrun simctl runtime list 2>/dev/null | grep -E '^Total Disk Images:' || echo 'unknown')"
fi

# Sweeps devices whose runtime no longer exists: the images just deleted, plus
# anything stranded earlier by the superseded Xcode removals. They cannot boot, so
# their data directories are pure waste. Runs before the warm-up below so the
# device lookup there cannot land on one of them.
log "Removing simulator devices left without a runtime..."
xcrun simctl delete unavailable </dev/null \
  || log "Warning: 'simctl delete unavailable' failed; stale device data remains under ~/Library/Developer/CoreSimulator/Devices"

# UDID of the pinned device on the resolved runtime. Scoped to that runtime's
# section of `simctl list devices`, so a device of the same type on some other
# runtime cannot be mistaken for it, and anchored on "<device type> (" so the
# lookup cannot drift onto a "... Pro Max" device.
get_default_udid() {
  xcrun simctl list devices 2>/dev/null \
    | awk -v want="-- iOS ${RUNTIME_VERSION} --" '
        /^-- / { in_section = ($0 == want); next }
        in_section { print }
      ' \
    | grep -E "^[[:space:]]*${REQUIRED_SIM_DEVICE_TYPE} \(" \
    | grep -oE '[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}' \
    | head -n1 || true
}

default_udid="$(get_default_udid)"

# Create the device when it is absent rather than warning and moving on. Xcode
# seeds a default device set when it installs a runtime, but that set does not
# survive everything: `simctl delete unavailable` above reclaims devices stranded
# by a runtime removal, and an operator clearing simulators by hand leaves the
# same hole. Warning here used to hand back a runner that provisioned
# "successfully" with nothing to boot — the same failure shape as the missing
# platform this script now guards against, so it is a hard failure instead.
if [[ -z "${default_udid}" ]]; then
  log "No ${REQUIRED_SIM_DEVICE_TYPE} device on iOS ${RUNTIME_VERSION} — creating one..."
  xcrun simctl create "${REQUIRED_SIM_DEVICE_TYPE}" "${SIM_DEVICE_TYPE_ID}" "${runtime_identifier}" </dev/null \
    || die "Could not create a '${REQUIRED_SIM_DEVICE_TYPE}' simulator on iOS ${RUNTIME_VERSION}. Create it manually and re-run:\n  xcrun simctl create '${REQUIRED_SIM_DEVICE_TYPE}' ${SIM_DEVICE_TYPE_ID} ${runtime_identifier}"

  # Re-resolved through the runtime-scoped lookup rather than trusting the UDID
  # `simctl create` prints: that also proves the device landed on the runtime this
  # runner builds against.
  default_udid="$(get_default_udid)"
  [[ -n "${default_udid}" ]] \
    || die "'simctl create' succeeded but no '${REQUIRED_SIM_DEVICE_TYPE}' device appears under iOS ${RUNTIME_VERSION}.\n$(xcrun simctl list devices 2>/dev/null || true)"
  log "Created ${REQUIRED_SIM_DEVICE_TYPE} on iOS ${RUNTIME_VERSION}: ${default_udid}"
fi

# Boot once to warm it up, then leave it shut down as it was found.
log "Warming up simulator: ${REQUIRED_SIM_DEVICE_TYPE} (${default_udid})..."
xcrun simctl boot "${default_udid}" || true
xcrun simctl bootstatus "${default_udid}" -b
xcrun simctl shutdown "${default_udid}" || true
log "Simulator ready: ${default_udid}"

# ==================================================
# 2) NVM + Node.js (official installer)
# ==================================================
log "Ensuring NVM and Node ${REQUIRED_NODE_VERSION}..."

if [[ ! -d "$HOME/.nvm" ]]; then
  log "Installing NVM (${NVM_VERSION})..."
  curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/${NVM_VERSION}/install.sh | bash
fi

export NVM_DIR="$HOME/.nvm"
# shellcheck disable=SC1090
source "$NVM_DIR/nvm.sh"

ACTUAL_NODE_VERSION="$(node -v 2>/dev/null | sed 's/^v//' || true)"
if [[ "${ACTUAL_NODE_VERSION}" == "${REQUIRED_NODE_VERSION}" ]]; then
  log "Node already at ${REQUIRED_NODE_VERSION} — skipping"
else
  log "Installing Node ${REQUIRED_NODE_VERSION}..."
  nvm install "${REQUIRED_NODE_VERSION}"
  nvm alias default "${REQUIRED_NODE_VERSION}"
  nvm use "${REQUIRED_NODE_VERSION}"

  ACTUAL_NODE_VERSION="$(node -v | sed 's/^v//')"
  [[ "${ACTUAL_NODE_VERSION}" == "${REQUIRED_NODE_VERSION}" ]] \
    || die "Node version mismatch: expected ${REQUIRED_NODE_VERSION}, got ${ACTUAL_NODE_VERSION}"
fi
log "Node OK: ${ACTUAL_NODE_VERSION}"

# ==================================================
# 2b) Remove superseded Node versions
# ==================================================
# Placement matters: `source nvm.sh` above takes no arguments, so nvm auto-uses
# whatever the `default` alias points at. On an un-migrated runner that is the
# legacy version, and `nvm uninstall` on the *active* version returns 1 — which
# would kill the script under `set -e`. Running after the pin block guarantees
# ${REQUIRED_NODE_VERSION} is active first.
nvm_uninstall_if_present() {
  local version="$1"
  local version_dir="${NVM_DIR}/versions/node/v${version}"

  # Exact-path probe — byte-for-byte what nvm_is_version_installed does.
  # `nvm ls` / `nvm version` are NOT safe here: a partial pattern resolves onto a
  # DIFFERENT installed version and still returns 0 (e.g. `22.12` -> v22.12.1),
  # so a shortened version string could uninstall the wrong Node.
  if [[ ! -x "${version_dir}/bin/node" ]]; then
    log "Node ${version} not installed — nothing to remove"
    return 0
  fi

  # Guarantee the target is not the active version, and leave the pin active for
  # the Corepack step below.
  nvm use "${REQUIRED_NODE_VERSION}" >/dev/null || true

  # `if` consumes the exit status: nvm returns 1 for an active version and for
  # bad permissions on the install dir — neither should fail provisioning.
  if nvm uninstall "${version}"; then
    log "Removed Node ${version}"
    REMOVED_NODE_VERSIONS+=("${version}")
  else
    log "Warning: could not remove Node ${version} — continuing"
  fi

  # nvm only prunes a `.cache/bin/<slug>/files` directory, which this layout does
  # not have, so the downloaded tarball would otherwise be stranded.
  rm -rf "${NVM_DIR}/.cache/bin/node-v${version}-"* 2>/dev/null || true
}

REMOVED_NODE_VERSIONS=()
for _legacy_node in "${LEGACY_NODE_VERSIONS[@]}"; do
  nvm_uninstall_if_present "${_legacy_node}"
done
unset _legacy_node

# The runner service reads its PATH from actions-runner/.path, which pins an
# absolute nvm node bin dir. If that file still points at a version just removed,
# the service's PATH is now broken — setup-runner-launchagent.sh rewrites it from
# the nvm default alias, so tell the operator to re-run it.
if (( ${#REMOVED_NODE_VERSIONS[@]} > 0 )); then
  RUNNER_PATH_FILE="${RUNNER_DIR:-$HOME/actions-runner}/.path"
  for _removed_node in "${REMOVED_NODE_VERSIONS[@]}"; do
    if [[ -f "${RUNNER_PATH_FILE}" ]] && grep -Fq "versions/node/v${_removed_node}/" "${RUNNER_PATH_FILE}"; then
      log "Warning: ${RUNNER_PATH_FILE} still references the removed Node v${_removed_node}.\n  The runner service PATH is now stale — re-run setup-runner-launchagent.sh to rewrite it."
    fi
  done
  unset _removed_node
fi

# Re-assert the default alias. nvm's own alias cleanup on uninstall is a no-op
# (its glob is double-quoted, so the loop never runs), which leaves `default`
# pointing at the version just deleted. setup-runner-launchagent.sh resolves that
# alias and hard-fails if it dangles.
if [[ -x "${NVM_DIR}/versions/node/v${REQUIRED_NODE_VERSION}/bin/node" ]]; then
  nvm alias default "${REQUIRED_NODE_VERSION}" >/dev/null
  log "nvm default alias -> v${REQUIRED_NODE_VERSION}"
else
  log "Warning: Node v${REQUIRED_NODE_VERSION} is not managed by nvm — leaving default alias untouched"
fi

# ==================================================
# Corepack (yarn shim)
# ==================================================
# actions/setup-node resolves Node from the runner's tool cache, never from nvm,
# and `cache: yarn` looks up `yarn` on PATH inside its own step — before a
# workflow's own `corepack enable` step gets a chance to run. setup-node only
# *prepends* the tool-cache bin dir, so the lookup falls through to the rest of
# PATH and finds the shim below. The shim then execs under whichever Node
# setup-node activated, and resolves the yarn version from the repo's own
# packageManager field — so .nvmrc stays the single source of truth for Node.
#
# The shim goes in Homebrew's bin rather than the nvm bin dir on purpose: that
# path is already on the runner's .path (setup-runner-launchagent.sh) and does
# not move when the Node pin changes, so bumping REQUIRED_NODE_VERSION never
# strands the shim outside the runner's PATH.
COREPACK_SHIM_DIR="$(brew --prefix)/bin"
log "Enabling Corepack (shims -> ${COREPACK_SHIM_DIR})..."

corepack enable --install-directory "${COREPACK_SHIM_DIR}"

YARN_SHIM="${COREPACK_SHIM_DIR}/yarn"
[[ -x "${YARN_SHIM}" ]] || die "Corepack enable failed: yarn shim not found at ${YARN_SHIM}"
log "Corepack OK: yarn shim at ${YARN_SHIM}"

# ==================================================
# 3) applesimutils (MUST be before Ruby)
# ==================================================
log "Ensuring applesimutils..."
if command_exists applesimutils; then
  log "applesimutils already installed — skipping"
else
  brew tap wix/brew
  brew install applesimutils
  command_exists applesimutils || die "applesimutils installation failed"
fi
log "applesimutils OK"

# ==================================================
# 4) Ruby via rbenv
# ==================================================
log "Ensuring rbenv and Ruby ${REQUIRED_RUBY_VERSION}..."

# openssl is deliberately NOT bundled into this invocation. openssl@1.1 was
# disabled in Homebrew on 2024-10-24 (EOL upstream), so on any machine that does
# not already have it the formula cannot be installed at all — and pairing it
# with rbenv/ruby-build here risks taking them down with it, leaving the
# `rbenv init` below with no rbenv to run. Resolved separately at build time.
if ! command_exists rbenv; then
  log "Installing rbenv and ruby-build..."
  brew install rbenv ruby-build \
    || die "Could not install rbenv/ruby-build via Homebrew."
else
  log "rbenv already installed — skipping brew install"
fi

export PATH="$HOME/.rbenv/shims:$HOME/.rbenv/bin:$PATH"
eval "$(rbenv init - bash)"
rbenv rehash 2>/dev/null || true

# Prefer openssl@1.1 where a runner still has it, so existing machines keep
# building exactly what they built before; fall back to openssl@3 (which Ruby
# 3.1 supports) because a freshly imaged runner can no longer obtain the
# disabled formula. Deliberately NOT a bare `OPENSSL_DIR="$(brew --prefix
# openssl@1.1)"`: that exits non-zero for a formula that is not installed, and
# under `set -e` a failed command substitution in an assignment killed the whole
# run mid-provision.
resolve_openssl_dir() {
  local dir
  if dir="$(brew --prefix openssl@1.1 2>/dev/null)" && [[ -d "${dir}" ]]; then
    printf '%s\n' "${dir}"
    return 0
  fi
  brew list --formula openssl@3 >/dev/null 2>&1 || brew install openssl@3 >/dev/null 2>&1 || true
  if dir="$(brew --prefix openssl@3 2>/dev/null)" && [[ -d "${dir}" ]]; then
    printf '%s\n' "${dir}"
    return 0
  fi
  return 1
}

# Ruby 3.0.x and 3.1.x hardcode a path that no longer exists in
# ext/socket/extconf.rb:
#
#   in6 = File.read("/usr/include/#{hdr}")
#
# macOS 26 ships no /usr/include at all — the system headers live only inside
# the active SDK — so that read raises and extconf.rb aborts:
#
#   fixing apple's netinet6/in6.h ...*** extconf.rb failed ***
#   No such file or directory @ rb_sysopen - /usr/include/netinet6/in6.h
#
# A failed extension is NOT fatal to a Ruby build: `make install` still succeeds
# and `rbenv install` still exits 0, so the runner ends up with a Ruby that
# reports the right version from `ruby -v` but has no socket extension. Every
# `gem install` then dies with "cannot load such file -- socket" (followed by a
# red-herring "undefined method `deprecated?' for nil:NilClass" as RubyGems' own
# error handler crashes), which is how this surfaced — CocoaPods refusing to
# install on an otherwise healthy-looking runner.
#
# Ruby 3.2 fixed this upstream by resolving the header's real location instead
# of hardcoding it; the patch below is a backport. It is applied only to
# versions that still carry the bug: 3.1.7, the FINAL 3.1 release, still has it,
# so no 3.1.x builds on macOS 26 without this. The pin itself is not a free
# choice — real-app's .ruby-version requires ${REQUIRED_RUBY_VERSION}.
#
# Note this only affects BUILDING on macOS 26. A Ruby ${REQUIRED_RUBY_VERSION}
# compiled on an older macOS keeps working after an OS upgrade, which is why
# runners provisioned before macOS 26 are unaffected.
write_ruby_socket_sdk_patch() {
  cat >"$1" <<'RUBY_SOCKET_SDK_PATCH'
--- a/ext/socket/extconf.rb
+++ b/ext/socket/extconf.rb
@@ -660,7 +660,17 @@
 int t(struct in6_addr *addr) {return IN6_IS_ADDR_UNSPECIFIED(addr);}
 SRC
     print "fixing apple's netinet6/in6.h ..."; $stdout.flush
-    in6 = File.read("/usr/include/#{hdr}")
+    # macOS 26 ships no /usr/include at all: the system headers live only inside
+    # the active SDK, so the hardcoded path this replaces aborted extconf with
+    # ENOENT and silently dropped the entire socket extension from the build.
+    # Ruby 3.2 removed the same hardcoding upstream; this is a backport of it.
+    # Falling back to "" (rather than raising) lands in the "not needed" branch,
+    # which is exactly how Ruby 3.2+ behaves on a modern SDK.
+    in6_sdk = (IO.popen(%w[xcrun --show-sdk-path], err: IO::NULL, &:read).to_s.strip rescue "")
+    in6_path = ["/usr/include/#{hdr}",
+                (in6_sdk.empty? ? nil : File.join(in6_sdk, "usr/include", hdr))
+               ].compact.find {|path| File.exist?(path)}
+    in6 = in6_path ? File.read(in6_path) : ""
     if in6.gsub!(/\*\(const\s+__uint32_t\s+\*\)\(const\s+void\s+\*\)\(&(\(\w+\))->s6_addr\[(\d+)\]\)/) do
         i, r = $2.to_i.divmod(4)
         if r.zero?
RUBY_SOCKET_SDK_PATCH
}

# Presence proves nothing (see above): a Ruby whose C extensions failed to build
# still satisfies both `rbenv versions` and `ruby -v`, which is why the previous
# version-only gate declared a broken install healthy and skipped the rebuild on
# every subsequent run. Probe what gem, bundler and CocoaPods actually need.
#
# Deliberately NOT probing `json` or other default *gems*: those can be shadowed
# by a same-named gem from an unrelated GEM_HOME, producing a load failure that
# says nothing about this Ruby.
ruby_install_is_healthy() {
  local prefix="$1"
  [[ -x "${prefix}/bin/ruby" ]] || return 1
  "${prefix}/bin/ruby" -e 'require "socket"; require "openssl"; require "zlib"; require "psych"' \
    >/dev/null 2>&1
}

RUBY_PREFIX="$(rbenv root)/versions/${REQUIRED_RUBY_VERSION}"

if [[ ! -d "${RUBY_PREFIX}" ]]; then
  log "Ruby ${REQUIRED_RUBY_VERSION} is not installed"
  RUBY_NEEDS_BUILD=true
elif ruby_install_is_healthy "${RUBY_PREFIX}"; then
  log "Ruby ${REQUIRED_RUBY_VERSION} already installed and healthy — skipping build"
  RUBY_NEEDS_BUILD=false
else
  log "Ruby ${REQUIRED_RUBY_VERSION} is installed but cannot load its core C extensions — rebuilding.\n  This is the state that makes every 'gem install' fail with \"cannot load such file -- socket\"."
  RUBY_NEEDS_BUILD=true
fi

if [[ "${RUBY_NEEDS_BUILD}" == true ]]; then
  OPENSSL_DIR="$(resolve_openssl_dir)" \
    || die "Could not resolve an OpenSSL prefix via Homebrew (tried openssl@1.1, then openssl@3). Ruby ${REQUIRED_RUBY_VERSION} cannot be built without one."
  log "Building Ruby ${REQUIRED_RUBY_VERSION} against OpenSSL at ${OPENSSL_DIR} (this may take a while)..."

  # --force rebuilds over the existing (broken) install rather than uninstalling
  # first. ruby-build only runs `make install` after a successful compile, so a
  # failed rebuild leaves whatever is already there untouched; uninstalling
  # first would strand the runner with no Ruby at all if the build then failed.
  if version_gte "${REQUIRED_RUBY_VERSION}" "3.2.0"; then
    RUBY_CONFIGURE_OPTS="--with-openssl-dir=${OPENSSL_DIR} --disable-shared" \
      rbenv install --force "${REQUIRED_RUBY_VERSION}"
  else
    RUBY_SOCKET_PATCH="$(mktemp -t ruby-socket-sdk)"
    write_ruby_socket_sdk_patch "${RUBY_SOCKET_PATCH}"
    # ruby-build reads the patch from stdin and selects -p1 itself, because the
    # diff uses a/ and b/ prefixes.
    RUBY_CONFIGURE_OPTS="--with-openssl-dir=${OPENSSL_DIR} --disable-shared" \
      rbenv install --force --patch "${REQUIRED_RUBY_VERSION}" <"${RUBY_SOCKET_PATCH}"
    rm -f "${RUBY_SOCKET_PATCH}"
  fi

  ruby_install_is_healthy "${RUBY_PREFIX}" \
    || die "Ruby ${REQUIRED_RUBY_VERSION} built but still cannot load its core C extensions, so every 'gem install' would fail.\n  Find the extension that failed to configure:\n    grep -il 'could not be configured' ${RUBY_PREFIX}/lib/ruby/${REQUIRED_RUBY_VERSION%.*}.0/*/mkmf.log"
fi

rbenv global "${REQUIRED_RUBY_VERSION}"
rbenv rehash

# Ensure rbenv is available in future zsh sessions (GitHub Actions runner shell)
RBENV_PATH_LINE='export PATH="$HOME/.rbenv/shims:$HOME/.rbenv/bin:$PATH"'
RBENV_INIT='eval "$(rbenv init - zsh)"'
for rcfile in "$HOME/.zshrc" "$HOME/.zprofile"; do
  if ! grep -Fq '.rbenv' "${rcfile}" 2>/dev/null; then
    echo "${RBENV_PATH_LINE}" >> "${rcfile}"
    echo "${RBENV_INIT}" >> "${rcfile}"
    log "Added rbenv PATH and init to ${rcfile}"
  fi
done

# Validate rbenv shims are active and correct version is running
if [[ "$(command -v ruby)" != "$HOME/.rbenv/shims/ruby" ]]; then
  die "rbenv is not active: ruby resolves to '$(command -v ruby)'"
fi

ACTUAL_RUBY_VERSION="$(ruby -v | awk '{print $2}')"
[[ "${ACTUAL_RUBY_VERSION}" == "${REQUIRED_RUBY_VERSION}"* ]] \
  || die "Ruby runtime mismatch: expected ${REQUIRED_RUBY_VERSION}, got ${ACTUAL_RUBY_VERSION}"

# Re-probed through the shim rather than reusing the ${RUBY_PREFIX} result
# above, so this proves the Ruby the runner will actually resolve can load its
# extensions — the prefix check cannot catch a shim pointing somewhere else.
ruby -e 'require "socket"; require "openssl"; require "zlib"; require "psych"' >/dev/null 2>&1 \
  || die "Ruby ${ACTUAL_RUBY_VERSION} is active but cannot load its core C extensions, so every 'gem install' would fail with \"cannot load such file -- socket\"."
log "Ruby OK: ${ACTUAL_RUBY_VERSION} (socket, openssl, zlib, psych all load)"

# ==================================================
# 5) CocoaPods (exact version)
# ==================================================
log "Ensuring CocoaPods ${REQUIRED_COCOAPODS_VERSION}..."

ACTUAL_COCOAPODS_VERSION="$(pod --version 2>/dev/null || true)"
if [[ "${ACTUAL_COCOAPODS_VERSION}" == "${REQUIRED_COCOAPODS_VERSION}" ]]; then
  log "CocoaPods already at ${REQUIRED_COCOAPODS_VERSION} — skipping"
else
  log "Installing CocoaPods ${REQUIRED_COCOAPODS_VERSION}..."
  gem install bundler --no-document || true
  gem install cocoapods -v "${REQUIRED_COCOAPODS_VERSION}" --no-document
  rbenv rehash

  ACTUAL_COCOAPODS_VERSION="$(pod --version)"
  [[ "${ACTUAL_COCOAPODS_VERSION}" == "${REQUIRED_COCOAPODS_VERSION}" ]] \
    || die "CocoaPods version mismatch: expected ${REQUIRED_COCOAPODS_VERSION}, got ${ACTUAL_COCOAPODS_VERSION}"
fi
log "CocoaPods OK: ${ACTUAL_COCOAPODS_VERSION}"

# ==================================================
# 6) Summary
# ==================================================
log "Bootstrap complete ✅"
cat <<EOF

Locked versions:
- macOS           : ${MACOS_VERSION}
- Xcode           : ${ACTUAL_XCODE_VERSION}
- Node            : ${ACTUAL_NODE_VERSION}
- Yarn (corepack) : ${YARN_SHIM}
- Ruby            : ${ACTUAL_RUBY_VERSION}
- CocoaPods       : ${ACTUAL_COCOAPODS_VERSION}
- applesimutils   : $(applesimutils --version 2>/dev/null || echo "installed")
- Simulator       : ${REQUIRED_SIM_DEVICE_TYPE} (${default_udid:-none})
- iOS SDK         : ${IOS_SDK_VERSION}
- Runtime         : iOS ${RUNTIME_VERSION} (${runtime_identifier})

Removed if present: Xcode ${LEGACY_XCODE_VERSIONS[*]}, Node ${LEGACY_NODE_VERSIONS[*]}
Kept if present   : Xcode ${RETAINED_XCODE_VERSIONS[*]:-none} (with its iOS runtime)

To use the installed tools in your current shell, run:
  source ~/.zshrc
Or open a new terminal session.

EOF
