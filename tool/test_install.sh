#!/usr/bin/env bash
# Tests site/install.sh against a local fake release served over HTTP:
# install, rerun, GUI, integration, uninstall, checksum failure and arch.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/zx-install-test.XXXXXX")"
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

command -v python3 >/dev/null || { echo "python3 is needed" >&2; exit 1; }

machine=$(uname -m)
case "$machine" in
  x86_64|amd64) ARCH=x64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) echo "skip: no fixture for $machine"; exit 0 ;;
esac

REL="$TMP/release"
mkdir -p "$REL" "$TMP/fakebin" "$TMP/app"

cat >"$TMP/fakebin/ldconfig" <<'EOF'
#!/bin/sh
[ "${1:-}" = "-p" ] && echo "libgtk-3.so.0 (libc6,x86-64) => /lib/libgtk-3.so.0"
exit 0
EOF
chmod +x "$TMP/fakebin/ldconfig"

printf '#!/bin/sh\necho zx-fixture\n' >"$REL/zx-linux-$ARCH"
printf '#!/bin/sh\necho zx-mount-fixture\n' >"$REL/zx-mount-linux-$ARCH"
chmod +x "$REL/zx-linux-$ARCH" "$REL/zx-mount-linux-$ARCH"

cat >"$TMP/app/zx-gui" <<'EOF'
#!/bin/sh
case "${1:-}" in
  --install-integration)
    printf '%s\n' "$*" >>"$HOME/.integration.log"
    ;;
  --remove-integration)
    printf '%s\n' "$*" >>"$HOME/.remove.log"
    ;;
esac
exit 0
EOF
chmod +x "$TMP/app/zx-gui"
tar -czf "$REL/zx-linux-$ARCH-gui.tar.gz" -C "$TMP/app" .

(cd "$REL" && sha256sum zx-linux-* zx-mount-linux-* >SHA256SUMS)
ln -s . "$REL/v0.7.0"

PORTFILE="$TMP/port"
python3 - "$REL" "$PORTFILE" <<'PY' &
import http.server, os, socketserver, sys
root, portfile = sys.argv[1], sys.argv[2]
os.chdir(root)
class Handler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass
class Server(socketserver.TCPServer):
    allow_reuse_address = True
with Server(("127.0.0.1", 0), Handler) as httpd:
    with open(portfile, "w") as f:
        f.write(str(httpd.server_address[1]))
    httpd.serve_forever()
PY
SERVER_PID=$!
for _ in $(seq 1 100); do
  [ -s "$PORTFILE" ] && break
  sleep 0.05
done
[ -s "$PORTFILE" ] || { echo "fake release server did not start" >&2; exit 1; }
URL="http://127.0.0.1:$(cat "$PORTFILE")"

NEW_HOME="$TMP/home"
mkdir -p "$NEW_HOME"

run_install() {
  HOME="$NEW_HOME" \
  XDG_DATA_HOME="$NEW_HOME/.local/share" \
  XDG_CONFIG_HOME="$NEW_HOME/.config" \
  PATH="$TMP/fakebin:$PATH" \
  DISPLAY="" WAYLAND_DISPLAY="" \
  ZX_BASE_URL="$URL" \
  sh "$ROOT/site/install.sh" "$@"
}

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok: $*"; }

# 1. CLI only, fresh and rerun
run_install --cli >"$TMP/out1" 2>&1 || { cat "$TMP/out1" >&2; fail "cli install"; }
[ -x "$NEW_HOME/.local/bin/zx" ] || fail "zx not installed"
[ ! -e "$NEW_HOME/.local/bin/zx-gui" ] || fail "zx-gui installed with --cli"
[ -x "$NEW_HOME/.local/lib/zx/zx-mount" ] || fail "zx-mount not installed"
[ "$(HOME="$NEW_HOME" "$NEW_HOME/.local/bin/zx")" = zx-fixture ] || fail "zx does not run"
run_install --cli >"$TMP/out2" 2>&1 || { cat "$TMP/out2" >&2; fail "cli rerun"; }
[ "$(HOME="$NEW_HOME" "$NEW_HOME/.local/bin/zx")" = zx-fixture ] || fail "zx after rerun"
pass "CLI install and rerun"

# 2. GUI without integration
run_install --gui --no-integration >"$TMP/out3" 2>&1 || { cat "$TMP/out3" >&2; fail "gui install"; }
[ -x "$NEW_HOME/.local/bin/zx-gui" ] || fail "zx-gui launcher not installed"
[ -x "$NEW_HOME/.local/share/zx/app/zx-gui" ] || fail "app bundle not installed"
[ ! -e "$NEW_HOME/.integration.log" ] || fail "integration ran with --no-integration"
pass "GUI install without integration"

# 3. GUI with integration
run_install --gui >"$TMP/out4" 2>&1 || { cat "$TMP/out4" >&2; fail "gui integration"; }
grep -q -- "--install-integration --associations --context-menu" \
  "$NEW_HOME/.integration.log" || fail "integration flags missing"
pass "desktop integration"

# 4. auto-detection: no display means CLI only, a display means GUI
AUTO_HOME="$TMP/auto-home"
mkdir -p "$AUTO_HOME"
HOME="$AUTO_HOME" XDG_DATA_HOME="$AUTO_HOME/.local/share" \
  XDG_CONFIG_HOME="$AUTO_HOME/.config" PATH="$TMP/fakebin:$PATH" \
  DISPLAY="" WAYLAND_DISPLAY="" ZX_BASE_URL="$URL" \
  sh "$ROOT/site/install.sh" >"$TMP/auto1" 2>&1 ||
  { cat "$TMP/auto1" >&2; fail "auto headless"; }
[ ! -e "$AUTO_HOME/.local/bin/zx-gui" ] || fail "GUI installed without display"
HOME="$AUTO_HOME" XDG_DATA_HOME="$AUTO_HOME/.local/share" \
  XDG_CONFIG_HOME="$AUTO_HOME/.config" PATH="$TMP/fakebin:$PATH" \
  DISPLAY=":0" WAYLAND_DISPLAY="" ZX_BASE_URL="$URL" \
  sh "$ROOT/site/install.sh" >"$TMP/auto2" 2>&1 ||
  { cat "$TMP/auto2" >&2; fail "auto desktop"; }
[ -x "$AUTO_HOME/.local/bin/zx-gui" ] || fail "GUI not installed on a desktop"
pass "desktop auto-detection"

# 5. uninstall keeps config; purge removes it
mkdir -p "$NEW_HOME/.config/zx"
echo keep >"$NEW_HOME/.config/zx/settings"
run_install --uninstall >"$TMP/out5" 2>&1 || { cat "$TMP/out5" >&2; fail "uninstall"; }
[ ! -e "$NEW_HOME/.local/bin/zx" ] || fail "zx left after uninstall"
[ ! -e "$NEW_HOME/.local/bin/zx-gui" ] || fail "zx-gui left after uninstall"
[ ! -e "$NEW_HOME/.local/share/zx" ] || fail "app left after uninstall"
[ ! -e "$NEW_HOME/.local/lib/zx/zx-mount" ] || fail "zx-mount left after uninstall"
[ -f "$NEW_HOME/.config/zx/settings" ] || fail "config removed without --purge"
grep -q -- "--remove-integration" "$NEW_HOME/.remove.log" ||
  fail "integration not removed"
run_install --cli >/dev/null 2>&1
run_install --uninstall --purge >"$TMP/out6" 2>&1 ||
  { cat "$TMP/out6" >&2; fail "uninstall purge"; }
[ ! -e "$NEW_HOME/.config/zx" ] || fail "config left after --purge"
pass "uninstall and purge"

# 6. checksum mismatch refuses to install
BAD_HOME="$TMP/bad-home"
mkdir -p "$BAD_HOME"
cp "$REL/zx-linux-$ARCH" "$REL/zx-linux-$ARCH.good"
printf '#!/bin/sh\necho tampered\n' >"$REL/zx-linux-$ARCH"
if HOME="$BAD_HOME" XDG_DATA_HOME="$BAD_HOME/.local/share" \
  XDG_CONFIG_HOME="$BAD_HOME/.config" PATH="$TMP/fakebin:$PATH" \
  DISPLAY="" WAYLAND_DISPLAY="" ZX_BASE_URL="$URL" \
  sh "$ROOT/site/install.sh" --cli >"$TMP/bad-out" 2>&1; then
  fail "tampered asset was accepted"
fi
grep -q "checksum mismatch" "$TMP/bad-out" || fail "no checksum mismatch message"
[ ! -e "$BAD_HOME/.local/bin/zx" ] || fail "tampered binary installed"
mv "$REL/zx-linux-$ARCH.good" "$REL/zx-linux-$ARCH"
pass "checksum mismatch"

# 7. pinned version and help text
VER_HOME="$TMP/ver-home"
mkdir -p "$VER_HOME"
HOME="$VER_HOME" XDG_DATA_HOME="$VER_HOME/.local/share" \
  XDG_CONFIG_HOME="$VER_HOME/.config" PATH="$TMP/fakebin:$PATH" \
  DISPLAY="" WAYLAND_DISPLAY="" ZX_BASE_URL="$URL" \
  sh "$ROOT/site/install.sh" --cli --version=0.7.0 >"$TMP/ver-out" 2>&1 ||
  { cat "$TMP/ver-out" >&2; fail "version install"; }
[ "$(cat "$VER_HOME/.local/share/zx/version")" = "0.7.0" ] ||
  fail "version file"
sh "$ROOT/site/install.sh" --help | grep -q -- "--uninstall" ||
  fail "help text"
pass "pinned version and help"

# 8. unsupported architecture
mkdir -p "$TMP/badarch"
cat >"$TMP/badarch/uname" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-m" ]; then echo riscv64; else echo Linux; fi
EOF
chmod +x "$TMP/badarch/uname"
if PATH="$TMP/badarch:$TMP/fakebin:$PATH" HOME="$BAD_HOME" \
  ZX_BASE_URL="$URL" sh "$ROOT/site/install.sh" --cli \
  >"$TMP/arch-out" 2>&1; then
  fail "unsupported arch accepted"
fi
grep -q "no zx build for riscv64" "$TMP/arch-out" ||
  fail "no unsupported arch message"
pass "unsupported architecture"

echo "all installer tests passed"
