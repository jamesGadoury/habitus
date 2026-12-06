#!/usr/bin/env bash
# Install headless Chrome for Neovim's split markdown preview
# (nvim/lua/md_pane.lua, <Leader>Mv), on Debian/Ubuntu x86_64.
# Usage: sudo ./install-chrome-headless.sh [version]
#        (re-runs itself under sudo if needed; rerun it to update)
#
# Installs:
#   - the shared libraries chrome-headless-shell links against, and fonts for
#     the faces the preview page asks for (Noto Sans, a monospace, emoji);
#   - Google's chrome-headless-shell build from Chrome for Testing, current
#     Stable unless a version is given, into /opt/chrome-headless-shell;
#   - where the kernel restricts unprivileged user namespaces (Ubuntu 24.04
#     on), the AppArmor profile in apparmor/, without which Chrome's sandbox
#     cannot start.
#
# The install is root-owned because the AppArmor grant follows the path:
# anything able to replace that binary would inherit it.
# This build never updates itself, and Chrome ships security fixes most
# weeks; md_pane.lua warns when it is getting old. Google publishes no
# checksums for these builds, so integrity rests on HTTPS; the sha256 is
# printed for your records.

set -euo pipefail
IFS=$'\n\t'

readonly DEST=/opt/chrome-headless-shell
readonly PROFILE_DEST=/etc/apparmor.d/chrome-headless-shell
readonly VERSIONS_JSON=https://googlechromelabs.github.io/chrome-for-testing/last-known-good-versions-with-downloads.json
readonly DOWNLOAD_BASE=https://storage.googleapis.com/chrome-for-testing-public

# Libraries from the binary's own DT_NEEDED list. The package metadata in the
# zip (deb.deps) lists desktop Chrome's, GTK and cups included, which the
# headless build does not use. X11 client libraries are linked in, but no X
# server or display is needed.
readonly LIBS=(
  libasound2
  libatk-bridge2.0-0
  libatk1.0-0
  libatspi2.0-0
  libdbus-1-3
  libexpat1
  libgbm1
  libglib2.0-0
  libnspr4
  libnss3
  libudev1
  libx11-6
  libxcb1
  libxcomposite1
  libxdamage1
  libxext6
  libxfixes3
  libxkbcommon0
  libxrandr2
)
readonly OTHER_PACKAGES=(
  ca-certificates
  curl
  fontconfig
  fonts-dejavu-core
  fonts-noto-color-emoji
  fonts-noto-core
  python3
  unzip
)

if [[ -t 1 && -z "${NO_COLOR:-}" ]] && tput sgr0 >/dev/null 2>&1; then
  c_info=$(tput setaf 6)
  c_ok=$(tput setaf 2)
  c_warn=$(tput setaf 3)
  c_err=$(tput setaf 1)
  c_off=$(tput sgr0)
else
  c_info=''
  c_ok=''
  c_warn=''
  c_err=''
  c_off=''
fi

log() { printf '%s==>%s %s\n' "$c_info" "$c_off" "$*"; }
ok() { printf '%s==>%s %s\n' "$c_ok" "$c_off" "$*"; }
warn() { printf '%sWarning:%s %s\n' "$c_warn" "$c_off" "$*" >&2; }
err() { printf '%sError:%s %s\n' "$c_err" "$c_off" "$*" >&2; }

# Debian trixie and Ubuntu 24.04 renamed some libraries with a t64 suffix (the
# 64-bit time_t transition); the old name is then a virtual package that apt
# refuses to pick on its own.
resolve_package() {
  local pkg="$1"
  if apt-cache show "${pkg}t64" >/dev/null 2>&1; then
    printf '%st64\n' "$pkg"
  else
    printf '%s\n' "$pkg"
  fi
}

latest_stable() {
  curl -fsSL "$VERSIONS_JSON" |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["channels"]["Stable"]["version"])'
}

install_apparmor_profile() {
  local restrict=/proc/sys/kernel/apparmor_restrict_unprivileged_userns
  if [[ ! -r "$restrict" || "$(cat "$restrict")" != 1 ]]; then
    log "User namespaces are not restricted here; no AppArmor profile needed"
    return
  fi
  if ! command -v apparmor_parser >/dev/null 2>&1; then
    warn "user namespaces are restricted but apparmor_parser is missing; Chrome's sandbox will not start"
    return
  fi
  local src
  src="$(dirname "${BASH_SOURCE[0]}")/apparmor/chrome-headless-shell"
  install -m 644 "$src" "$PROFILE_DEST"
  apparmor_parser -r "$PROFILE_DEST"
  ok "Loaded AppArmor profile $PROFILE_DEST"
}

main() {
  if ! command -v apt-get >/dev/null 2>&1; then
    err "apt-get not found; this script supports Debian and Ubuntu only."
    exit 1
  fi
  if [[ "$(uname -m)" != x86_64 ]]; then
    err "Chrome for Testing publishes Linux builds for x86_64 only; this is $(uname -m)."
    exit 1
  fi
  if [[ $EUID -ne 0 ]]; then
    exec sudo -E "${BASH_SOURCE[0]}" "$@"
  fi

  export DEBIAN_FRONTEND=noninteractive
  log "Updating package lists"
  apt-get update -qq

  local packages=("${OTHER_PACKAGES[@]}") lib
  for lib in "${LIBS[@]}"; do
    packages+=("$(resolve_package "$lib")")
  done
  log "Installing libraries and fonts"
  apt-get install -y -qq --no-install-recommends "${packages[@]}" >/dev/null

  local version="${1:-}"
  if [[ -z "$version" ]]; then
    version=$(latest_stable)
  fi
  local url="$DOWNLOAD_BASE/$version/linux64/chrome-headless-shell-linux64.zip"

  local tmp
  tmp=$(mktemp -d)
  # shellcheck disable=SC2064 # expand now: tmp is local to main
  trap "rm -rf '$tmp'" EXIT
  log "Downloading chrome-headless-shell $version"
  curl -fsSL -o "$tmp/chrome.zip" "$url"
  local sha
  sha=$(sha256sum "$tmp/chrome.zip")
  unzip -q "$tmp/chrome.zip" -d "$tmp"
  if [[ ! -x "$tmp/chrome-headless-shell-linux64/chrome-headless-shell" ]]; then
    err "the download has no chrome-headless-shell binary"
    exit 1
  fi

  # Swap in place, so a failed copy never leaves a half-written install.
  rm -rf "$DEST.new" "$DEST.old"
  cp -R "$tmp/chrome-headless-shell-linux64" "$DEST.new"
  chown -R root:root "$DEST.new"
  chmod -R go-w "$DEST.new"
  if [[ -e "$DEST" ]]; then mv "$DEST" "$DEST.old"; fi
  mv "$DEST.new" "$DEST"
  rm -rf "$DEST.old"

  install_apparmor_profile
  ok "Installed chrome-headless-shell $version in $DEST"
  printf 'sha256 of the download: %s\n' "${sha%% *}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
