#!/bin/sh
# zx one-line installer for Linux and macOS: the command line tool, and on
# a Linux desktop the app, in the user's home directory (no root).
#
#   curl -fsSL https://x1watt.github.io/zx/install.sh | sh
#   curl -fsSL https://x1watt.github.io/zx/install.sh | sh -s -- --cli
#   curl -fsSL https://x1watt.github.io/zx/install.sh | sh -s -- --uninstall
#
# Switches:
#   --cli              command line only (and the FUSE daemon, zx-mount)
#   --gui              the app too; fails when GTK 3 is missing
#   --no-integration   do not register the app with the desktop
#   --version=X        install release vX instead of the latest
#   --uninstall        remove what this script installed
#   --purge            with --uninstall, also remove ~/.config/zx
#   -h, --help         this text
#
# Files (user install):
#   ~/.local/bin/zx                         command line
#   ~/.local/bin/zx-gui                     launcher of the app
#   ~/.local/share/zx/app/                  the app bundle, version
#   ~/.local/lib/zx/zx-mount                the FUSE daemon of zx mount
#   ~/.local/share/applications/zx.desktop  desktop integration (zx-gui)
#
# Environment:
#   ZX_VERSION      release to install, as with --version
#   ZX_BASE_URL     address of the release files (tests: http://127.0.0.1)
set -eu

ALLOWED_SIGNERS="${ZX_ALLOWED_SIGNERS:-release@zx ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPRcDfKCR8Ldj+LQTaFk/RVAOGNazgdNkbvydg5Pr7x4}"
BASE_OVERRIDE="${ZX_BASE_URL:-}"
VERSION="${ZX_VERSION:-}"
MODE=auto
INTEGRATION=1
ACTION=install
PURGE=0
umask 022

usage() {
  cat <<'EOF'
zx one-line installer for Linux and macOS (user install, no root)

Usage:
  curl -fsSL https://x1watt.github.io/zx/install.sh | sh
  curl -fsSL https://x1watt.github.io/zx/install.sh | sh -s -- --cli
  curl -fsSL https://x1watt.github.io/zx/install.sh | sh -s -- --uninstall

Switches:
  --cli              command line only (and the FUSE daemon, zx-mount)
  --gui              the app too; fails when GTK 3 is missing
  --no-integration   do not register the app with the desktop
  --version=X        install release vX instead of the latest
  --uninstall        remove what this script installed
  --purge            with --uninstall, also remove ~/.config/zx
  -h, --help         this text
EOF
}

log() { printf 'zx installer: %s\n' "$*"; }
warn() { printf 'zx installer: warning: %s\n' "$*" >&2; }
die() {
  printf 'zx installer: error: %s\n' "$*" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --cli) MODE=cli ;;
    --gui) MODE=gui ;;
    --no-integration) INTEGRATION=0 ;;
    --version=*) VERSION=${1#*=} ;;
    --version)
      shift
      [ $# -gt 0 ] || die "--version needs a version"
      VERSION=$1
      ;;
    --uninstall) ACTION=uninstall ;;
    --purge) ACTION=uninstall; PURGE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
  shift
done

[ -n "${HOME:-}" ] || die "HOME is not set"
[ "$(id -u)" -ne 0 ] || die "do not run as root: this installs for one user under HOME"

BIN_DIR="$HOME/.local/bin"
DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/zx"
APP_DIR="$DATA_DIR/app"
MOUNT_DIR="$HOME/.local/lib/zx"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/zx"

uninstall() {
  log "removing zx from $HOME"
  if [ -x "$APP_DIR/zx-gui" ]; then
    "$APP_DIR/zx-gui" --remove-integration </dev/null >/dev/null 2>&1 ||
      warn "could not remove the desktop integration from zx-gui"
  fi
  rm -f "$BIN_DIR/zx" "$BIN_DIR/zx-gui" "$MOUNT_DIR/zx-mount"
  rm -rf "$DATA_DIR"
  rmdir "$MOUNT_DIR" 2>/dev/null || true
  if [ "$PURGE" = 1 ]; then
    rm -rf "$CONFIG_DIR"
    log "removed $CONFIG_DIR"
  fi
  log "done"
}

if [ "$ACTION" = uninstall ]; then
  uninstall
  exit 0
fi

if [ -n "$VERSION" ]; then
  case "$VERSION" in
    *[!0-9A-Za-z._-]*|"") die "bad version: $VERSION" ;;
  esac
  tag="v${VERSION#v}"
  if [ -n "$BASE_OVERRIDE" ]; then
    BASE_URL="$BASE_OVERRIDE/$tag"
  else
    BASE_URL="https://github.com/x1watt/zx/releases/download/$tag"
  fi
else
  BASE_URL="${BASE_OVERRIDE:-https://github.com/x1watt/zx/releases/latest/download}"
fi

OS="$(uname -s)"
case "$OS" in
  Linux|Darwin) ;;
  *) die "this installer is for Linux and macOS" ;;
esac
machine="$(uname -m)"
case "$machine" in
  x86_64|amd64) ARCH=x64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) die "no zx build for $machine (x86_64 and aarch64 have one)" ;;
esac

if [ "$OS" = Linux ] && command -v ldd >/dev/null 2>&1 &&
  ldd --version 2>&1 | sed -n '1p' | grep -qi musl; then
  die "zx needs glibc; this system uses musl (Alpine is not supported)"
fi

if command -v sha256sum >/dev/null 2>&1; then
  SHA_TOOL=sha256sum
elif command -v shasum >/dev/null 2>&1; then
  SHA_TOOL=shasum
elif command -v openssl >/dev/null 2>&1; then
  SHA_TOOL=openssl
else
  die "no SHA-256 tool (needs sha256sum, shasum or openssl)"
fi
sha256_of() {
  case "$SHA_TOOL" in
    sha256sum) sha256sum "$1" | awk '{ print tolower($1) }' ;;
    shasum) shasum -a 256 "$1" | awk '{ print tolower($1) }' ;;
    openssl) openssl dgst -sha256 "$1" | awk '{ print tolower($NF) }' ;;
  esac
}
command -v ssh-keygen >/dev/null 2>&1 ||
  die "ssh-keygen is needed to check the release signature (install openssh-client)"
command -v tar >/dev/null 2>&1 || die "tar is missing"
command -v mktemp >/dev/null 2>&1 || die "mktemp is missing"
if command -v curl >/dev/null 2>&1; then
  DOWNLOADER=curl
elif command -v wget >/dev/null 2>&1; then
  DOWNLOADER=wget
else
  die "needs curl or wget"
fi

has_gtk() {
  if command -v ldconfig >/dev/null 2>&1 &&
    ldconfig -p 2>/dev/null | grep -q 'libgtk-3\.so\.0'; then
    return 0
  fi
  for f in /usr/lib/*/libgtk-3.so.0 /usr/lib/libgtk-3.so.0 \
    /usr/lib64/libgtk-3.so.0 /lib/*/libgtk-3.so.0; do
    [ -e "$f" ] && return 0
  done
  return 1
}

has_display() {
  [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]
}

install_gui=0
if [ "$OS" = Darwin ]; then
  [ "$MODE" = gui ] &&
    die "no macOS app bundle in this release; omit --gui to install the command line"
else
  case "$MODE" in
    gui) install_gui=1 ;;
    cli) install_gui=0 ;;
    auto)
      if has_display && has_gtk; then
        install_gui=1
      elif has_display; then
        warn "desktop detected but GTK 3 is missing: installing the command line only (needs libgtk-3-0 or libgtk-3-0t64)"
      fi
      ;;
  esac
  if [ "$install_gui" = 1 ] && ! has_gtk; then
    if [ "$MODE" = gui ]; then
      die "zx-gui needs GTK 3 (install libgtk-3-0 or libgtk-3-0t64), or use --cli"
    fi
    install_gui=0
  fi
fi

tmp=""
cleanup() {
  [ -n "$tmp" ] && rm -rf "$tmp"
}
trap cleanup 0
trap 'exit 130' 1 2
trap 'exit 143' 15
tmp="$(mktemp -d "${TMPDIR:-/tmp}/zx-install.XXXXXX")" ||
  die "could not make a temporary directory"
mkdir -p "$tmp/dl"

fetch() { # url out
  url=$1
  out=$2
  case "$url" in
    https://*) secure=1 ;;
    http://127.0.0.1:*|http://localhost:*) secure=0 ;;
    *) die "refusing non-HTTPS address: $url" ;;
  esac
  if [ "$DOWNLOADER" = curl ]; then
    if [ "$secure" = 1 ]; then
      curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$out" "$url"
    else
      curl -fsSL --retry 3 -o "$out" "$url"
    fi
  else
    if [ "$secure" = 1 ]; then
      wget -q --https-only --tries=3 -O "$out" "$url"
    else
      wget -q --tries=3 -O "$out" "$url"
    fi
  fi
}

sum_of() { # asset name, prints its lower-case checksum
  awk -v f="$1" '
    {
      n = $2
      sub(/^\*/, "", n)
      if (n == f) { print tolower($1); found = 1; exit }
    }
    END { if (!found) exit 1 }
  ' "$tmp/dl/SHA256SUMS"
}

has_asset() {
  sum_of "$1" >/dev/null 2>&1
}

verify() {
  asset=$1
  expected="$(sum_of "$asset")" || die "no checksum for $asset in SHA256SUMS"
  case "$expected" in
    *[!0-9a-f]*|"") die "bad checksum for $asset" ;;
  esac
  [ "${#expected}" -eq 64 ] || die "bad checksum for $asset"
  actual="$(sha256_of "$tmp/dl/$asset")"
  [ "$expected" = "$actual" ] || die "checksum mismatch for $asset"
}

verify_release_signature() {
  printf '%s\n' "$ALLOWED_SIGNERS" >"$tmp/allowed_signers"
  if ! ssh-keygen -Y verify -f "$tmp/allowed_signers" -I release@zx \
    -n zx-release -s "$tmp/dl/SHA256SUMS.sig" <"$tmp/dl/SHA256SUMS" \
    >/dev/null 2>"$tmp/verify.err"; then
    cat "$tmp/verify.err" >&2 || true
    die "SHA256SUMS signature is not valid"
  fi
}

download_asset() {
  asset=$1
  if [ ! -f "$tmp/dl/$asset" ]; then
    log "downloading $asset"
    fetch "$BASE_URL/$asset" "$tmp/dl/$asset" ||
      die "could not download $asset"
  fi
  verify "$asset"
}

log "zx for $OS $ARCH, release ${VERSION:-latest}"
fetch "$BASE_URL/SHA256SUMS" "$tmp/dl/SHA256SUMS" ||
  die "could not download SHA256SUMS from $BASE_URL"
fetch "$BASE_URL/SHA256SUMS.sig" "$tmp/dl/SHA256SUMS.sig" ||
  die "could not download SHA256SUMS.sig from $BASE_URL"
verify_release_signature
log "verified the release signature"

if [ "$OS" = Darwin ]; then
  cli_asset="zx-macos-$ARCH"
  gui_asset=""
  mount_asset=""
else
  cli_asset="zx-linux-$ARCH"
  gui_asset="zx-linux-$ARCH-gui.tar.gz"
  mount_asset="zx-mount-linux-$ARCH"
fi

has_asset "$cli_asset" || die "release has no $cli_asset"
if [ "$install_gui" = 1 ] && ! has_asset "$gui_asset"; then
  if [ "$MODE" = gui ]; then
    die "release has no $gui_asset"
  fi
  warn "release has no GUI build for $ARCH: installing the command line only"
  install_gui=0
fi
install_mount=0
if [ -n "$mount_asset" ] && has_asset "$mount_asset"; then
  install_mount=1
fi

download_asset "$cli_asset"
if [ "$install_gui" = 1 ]; then
  download_asset "$gui_asset"
fi
if [ "$install_mount" = 1 ]; then
  download_asset "$mount_asset"
fi

if [ "$install_gui" = 1 ]; then
  tar -tzf "$tmp/dl/$gui_asset" >"$tmp/gui.list" ||
    die "$gui_asset is not a valid tar.gz"
  if grep -Eq '^/|(^|/)\.\.(/|$)' "$tmp/gui.list"; then
    die "$gui_asset has an unsafe path"
  fi
  if ! grep -Eq '^(\./)?zx-gui$' "$tmp/gui.list"; then
    die "$gui_asset has no zx-gui"
  fi
  mkdir -p "$tmp/app"
  tar -xzf "$tmp/dl/$gui_asset" -C "$tmp/app" --no-same-owner \
    --no-same-permissions || die "could not unpack $gui_asset"
  [ -x "$tmp/app/zx-gui" ] || die "$gui_asset has no executable zx-gui"
fi

mkdir -p "$BIN_DIR" "$MOUNT_DIR" "$DATA_DIR"

install -m 0755 "$tmp/dl/$cli_asset" "$BIN_DIR/.zx.new.$$"
mv -f "$BIN_DIR/.zx.new.$$" "$BIN_DIR/zx"

if [ "$install_mount" = 1 ]; then
  install -m 0755 "$tmp/dl/$mount_asset" "$MOUNT_DIR/.zx-mount.new.$$"
  mv -f "$MOUNT_DIR/.zx-mount.new.$$" "$MOUNT_DIR/zx-mount"
fi

if [ "$install_gui" = 1 ]; then
  new_app="$DATA_DIR/.app.new.$$"
  old_app="$DATA_DIR/.app.old.$$"
  rm -rf "$new_app" "$old_app"
  cp -Rp "$tmp/app" "$new_app"
  chmod 0755 "$new_app/zx-gui"
  if [ -e "$APP_DIR" ]; then
    mv "$APP_DIR" "$old_app"
  fi
  if mv "$new_app" "$APP_DIR"; then
    rm -rf "$old_app"
  else
    [ -e "$old_app" ] && mv "$old_app" "$APP_DIR"
    die "could not install the app in $APP_DIR"
  fi
  printf '%s\n' '#!/bin/sh' \
    "exec \"$APP_DIR/zx-gui\" \"\$@\"" >"$BIN_DIR/.zx-gui.new.$$"
  chmod 0755 "$BIN_DIR/.zx-gui.new.$$"
  mv -f "$BIN_DIR/.zx-gui.new.$$" "$BIN_DIR/zx-gui"
fi

version_label="${VERSION#v}"
if [ -z "$version_label" ] && [ "$DOWNLOADER" = curl ]; then
  loc="$(curl -fsSI "$BASE_URL/$cli_asset" 2>/dev/null | tr -d '\r' |
    awk 'tolower($1) == "location:" { print $2; exit }' || true)"
  case "$loc" in
    */releases/download/v*/*)
      version_label="${loc#*/releases/download/v}"
      version_label="${version_label%%/*}"
      ;;
  esac
fi
[ -n "$version_label" ] || version_label=unknown
printf '%s\n' "$version_label" >"$DATA_DIR/version"

if [ "$install_gui" = 1 ] && [ "$INTEGRATION" = 1 ]; then
  log "registering the app with the desktop"
  if ! "$APP_DIR/zx-gui" --install-integration --associations \
    --context-menu </dev/null; then
    warn "desktop integration failed: run zx-gui --install-integration later"
  fi
fi

case ":$PATH:" in
  *":$BIN_DIR:"*) ;;
  *)
    warn "$BIN_DIR is not on PATH; add: export PATH=\"$BIN_DIR:\$PATH\""
    ;;
esac

first_zx=""
old_ifs=$IFS
IFS=:
for d in ${PATH:-}; do
  if [ "$d" = "$BIN_DIR" ]; then
    [ -n "$first_zx" ] || first_zx="$BIN_DIR"
    break
  fi
  if [ -x "$d/zx" ]; then
    first_zx="$d/zx"
    break
  fi
done
IFS=$old_ifs
if [ "$first_zx" != "$BIN_DIR" ]; then
  if [ -n "$first_zx" ]; then
    warn "zx resolves to $first_zx first; put $BIN_DIR before it on PATH"
  fi
fi

log "installed zx in $BIN_DIR/zx"
if [ "$install_gui" = 1 ]; then
  log "installed zx-gui in $APP_DIR (launcher: $BIN_DIR/zx-gui)"
  log "per-user install: in Nautilus the menu entry is under Scripts (the top level entry needs the .deb)"
elif [ "$OS" = Linux ]; then
  log "no app installed (use --gui on a desktop, or the .deb)"
else
  log "installed the command line only (no macOS app bundle in this release)"
fi
if [ "$install_mount" = 1 ]; then
  if ! command -v fusermount3 >/dev/null 2>&1; then
    warn "fuse3/fusermount3 is not installed: zx mount needs it"
  fi
  log "installed the FUSE daemon in $MOUNT_DIR/zx-mount"
fi
if [ "$install_gui" = 1 ] && [ "$INTEGRATION" = 0 ]; then
  log "desktop integration skipped (--no-integration)"
fi
log "uninstall: curl -fsSL https://x1watt.github.io/zx/install.sh | sh -s -- --uninstall"
log "done"
