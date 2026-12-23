#!/usr/bin/env bash
#
# setup-remote.sh
#
# Prepares a Linux PC for full remote control from an iPad:
#   - RustDesk host (remote desktop + two-way file transfer), set to start on boot
#   - a permanent password so the iPad can connect unattended
#   - Tailscale (optional) for a private encrypted link from anywhere
#   - sleep/suspend disabled (optional) so the PC stays reachable
#   - an X11 advisory, since screen capture is more reliable on X11 than Wayland
#
# Usage:
#   sudo bash setup-remote.sh              # interactive (recommended)
#   sudo bash setup-remote.sh --yes        # accept all defaults, no prompts
#   sudo bash setup-remote.sh --help
#
# Safe to re-run: every step checks before it changes anything.

set -Eeuo pipefail

# ---------------------------------------------------------------- appearance
if [[ -t 1 ]]; then
  B=$'\033[1m'; DIM=$'\033[2m'; R=$'\033[0m'
  GRN=$'\033[32m'; YLW=$'\033[33m'; RED=$'\033[31m'; CYN=$'\033[36m'
else
  B=''; DIM=''; R=''; GRN=''; YLW=''; RED=''; CYN=''
fi

step() { printf '\n%s==>%s %s%s%s\n' "$CYN" "$R" "$B" "$*" "$R"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    %s[ok]%s %s\n' "$GRN" "$R" "$*"; }
warn() { printf '    %s[!]%s  %s\n' "$YLW" "$R" "$*"; }
die()  { printf '\n%serror:%s %s\n' "$RED" "$R" "$*" >&2; exit 1; }

on_err() {
  local rc=$? line=${1:-?}
  printf '\n%serror:%s failed at line %s (exit %s).\n' "$RED" "$R" "$line" "$rc" >&2
  printf 'Nothing further was changed. Re-running this script is safe.\n' >&2
}
trap 'on_err $LINENO' ERR

ASSUME_YES=0
for a in "$@"; do
  case "$a" in
    -y|--yes) ASSUME_YES=1 ;;
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
    *) die "unknown option: $a (try --help)" ;;
  esac
done

# Ask a yes/no question. $2 is the default ("y" or "n").
ask() {
  local prompt="$1" def="${2:-y}" reply
  if (( ASSUME_YES )); then [[ $def == y ]]; return; fi
  local hint='[Y/n]'; [[ $def == n ]] && hint='[y/N]'
  read -r -p "    $prompt $hint " reply </dev/tty || reply=''
  reply="${reply:-$def}"
  [[ ${reply,,} == y* ]]
}

# ---------------------------------------------------------------- preflight
step "Checking the system"

(( EUID == 0 )) || die "run this with sudo:  sudo bash $0"

ARCH=$(uname -m)
[[ $ARCH == x86_64 || $ARCH == aarch64 ]] || die "unsupported architecture: $ARCH"

command -v systemctl >/dev/null 2>&1 || die "this script needs systemd"

# The human who will actually sit in front of / own the desktop session.
TARGET_USER="${SUDO_USER:-}"
if [[ -z $TARGET_USER || $TARGET_USER == root ]]; then
  TARGET_USER=$(loginctl list-sessions --no-legend 2>/dev/null \
                | awk '$3!="root" && $3!="" {print $3; exit}') || true
fi
[[ -n ${TARGET_USER:-} ]] || TARGET_USER=root

if   command -v apt-get >/dev/null 2>&1; then PKG=apt
elif command -v dnf     >/dev/null 2>&1; then PKG=dnf
elif command -v pacman  >/dev/null 2>&1; then PKG=pacman
else die "no supported package manager found (need apt, dnf or pacman)"
fi

PRETTY=$(. /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-unknown}")
ok "$PRETTY  ($ARCH, $PKG, desktop user: $TARGET_USER)"

for c in curl systemctl; do
  command -v "$c" >/dev/null 2>&1 || die "missing required command: $c"
done

# ---------------------------------------------------------------- RustDesk
step "Installing RustDesk"

WORKDIR=$(mktemp -d /tmp/rustdesk-setup.XXXXXX)
cleanup() { rm -rf "$WORKDIR"; }
trap 'cleanup' EXIT

# Pick the right asset for this distro + arch.
case "$PKG:$ARCH" in
  apt:x86_64)     WANT='x86_64\.deb$|amd64\.deb$' ;;
  apt:aarch64)    WANT='aarch64\.deb$|arm64\.deb$' ;;
  dnf:x86_64)     WANT='x86_64\.rpm$' ;;
  dnf:aarch64)    WANT='aarch64\.rpm$' ;;
  pacman:x86_64)  WANT='x86_64\.pkg\.tar\.zst$' ;;
  pacman:aarch64) WANT='aarch64\.pkg\.tar\.zst$' ;;
esac

if command -v rustdesk >/dev/null 2>&1; then
  ok "already installed: $(rustdesk --version 2>/dev/null || echo 'version unknown')"
  if ! ask "Reinstall / upgrade to the latest release?" n; then
    SKIP_INSTALL=1
  fi
fi

if [[ -z ${SKIP_INSTALL:-} ]]; then
  info "Finding the latest release..."

  # RUSTDESK_URL=... can be exported to bypass release discovery entirely.
  URL="${RUSTDESK_URL:-}"

  if [[ -z $URL ]]; then
    API='https://api.github.com/repos/rustdesk/rustdesk/releases/latest'
    JSON=$(curl -fsSL --retry 3 --retry-delay 2 "$API") \
      || die "could not reach the GitHub API. Check the network, or download the installer
       manually from https://github.com/rustdesk/rustdesk/releases and re-run with:
       sudo RUSTDESK_URL=file:///path/to/the/file bash $0"

    if command -v python3 >/dev/null 2>&1; then
      URL=$(printf '%s' "$JSON" | python3 -c '
import json, re, sys
want = re.compile(sys.argv[1])
rel = json.load(sys.stdin)
for a in rel.get("assets", []):
    if want.search(a["name"]):
        print(a["browser_download_url"]); break
' "$WANT") || true
    else
      URL=$(printf '%s' "$JSON" \
            | grep -o '"browser_download_url":[[:space:]]*"[^"]*"' \
            | sed 's/.*"\(https[^"]*\)"/\1/' \
            | grep -E "$WANT" | head -n1) || true
    fi
  fi

  [[ -n $URL ]] || die "no RustDesk package found matching /$WANT/ in the latest release.
       List the assets at https://github.com/rustdesk/rustdesk/releases and re-run with:
       sudo RUSTDESK_URL=<direct link> bash $0"

  PKGFILE="$WORKDIR/${URL##*/}"
  info "Downloading ${URL##*/}"
  curl -fL --retry 3 --retry-delay 2 --progress-bar -o "$PKGFILE" "$URL" \
    || die "download failed: $URL"

  [[ -s $PKGFILE ]] || die "downloaded file is empty: $PKGFILE"

  info "Installing (this pulls in dependencies and may take a minute)..."
  case "$PKG" in
    apt)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq || warn "apt-get update reported a problem; continuing"
      apt-get install -y -qq "$PKGFILE"
      ;;
    dnf)    dnf install -y "$PKGFILE" ;;
    pacman) pacman -U --noconfirm "$PKGFILE" ;;
  esac
  ok "installed: $(rustdesk --version 2>/dev/null || echo 'version unknown')"
fi

command -v rustdesk >/dev/null 2>&1 || die "rustdesk is still not on PATH after install"

# ---------------------------------------------------------------- service
step "Enabling the RustDesk background service"

if systemctl list-unit-files 2>/dev/null | grep -q '^rustdesk\.service'; then
  systemctl enable --now rustdesk >/dev/null 2>&1 || warn "could not enable rustdesk.service"
  sleep 3
  if systemctl is-active --quiet rustdesk; then
    ok "rustdesk.service is running and will start on boot"
  else
    warn "rustdesk.service is not active. Diagnose with:  systemctl status rustdesk"
  fi
else
  warn "no rustdesk.service unit found; start RustDesk from the applications menu
         and turn on 'Start on boot' in its settings"
fi

# ---------------------------------------------------------------- password
step "Setting the permanent password"

info "This is the password you will type on the iPad. Without it, every"
info "connection has to be approved by hand at the PC."
echo

PW=''
if (( ASSUME_YES )); then
  warn "--yes given: skipping password setup"
  warn "set one later with:  sudo rustdesk --password 'YOUR-PASSWORD'"
else
  for attempt in 1 2 3; do
    read -r -s -p "    Password (min 8 chars, blank to skip): " PW </dev/tty; echo
    [[ -z $PW ]] && { warn "skipped"; break; }
    if (( ${#PW} < 8 )); then
      warn "too short (${#PW} chars); use at least 8"
      PW=''
      continue
    fi
    read -r -s -p "    Confirm: " PW2 </dev/tty; echo
    if [[ $PW == "$PW2" ]]; then
      unset PW2
      break
    fi
    warn "passwords did not match"
    PW=''
    unset PW2
  done
fi

if [[ -n $PW ]]; then
  if rustdesk --password "$PW" >/dev/null 2>&1; then
    ok "permanent password set"
  else
    warn "could not set the password from the command line (older RustDesk builds
         do not support --password). Set it in the app:
         Settings -> Security -> Use permanent password"
  fi
  unset PW
fi

# ---------------------------------------------------------------- device ID
step "Reading this PC's RustDesk ID"

RD_ID=$(rustdesk --get-id 2>/dev/null | tr -dc '0-9') || true
if [[ -z $RD_ID ]]; then
  for conf in /root/.config/rustdesk/RustDesk.toml \
              "/home/$TARGET_USER/.config/rustdesk/RustDesk.toml"; do
    [[ -r $conf ]] || continue
    RD_ID=$(grep -m1 -E "^[[:space:]]*id[[:space:]]*=" "$conf" \
            | sed 's/.*=[[:space:]]*//; s/"//g' | tr -dc '0-9') || true
    [[ -n $RD_ID ]] && break
  done
fi

if [[ -n $RD_ID ]]; then
  ok "ID: $RD_ID"
else
  warn "ID not available yet — it appears on RustDesk's main window once the
         service has registered. Re-check with:  sudo rustdesk --get-id"
fi

# ---------------------------------------------------------------- Tailscale
step "Tailscale (private encrypted link from anywhere)"

info "Without it, RustDesk reaches your PC through public relay servers."
info "With it, the iPad connects straight to the PC over an encrypted tunnel,"
info "on any network, and SSH and file shares work too."
echo

if command -v tailscale >/dev/null 2>&1; then
  ok "already installed"
  if tailscale status >/dev/null 2>&1; then
    ok "connected as: $(tailscale status --json 2>/dev/null \
         | grep -m1 '"DNSName"' | sed 's/.*": *"//; s/\.$//; s/".*//' || echo 'unknown')"
    TS_IP=$(tailscale ip -4 2>/dev/null | head -n1) || true
    [[ -n ${TS_IP:-} ]] && ok "Tailscale IP: $TS_IP"
  else
    warn "installed but not logged in. Run:  sudo tailscale up"
  fi
elif ask "Install Tailscale?" y; then
  curl -fsSL https://tailscale.com/install.sh | sh \
    || die "Tailscale install failed. See https://tailscale.com/download/linux"
  systemctl enable --now tailscaled >/dev/null 2>&1 || true
  ok "installed"
  echo
  info "${B}Next:${R} run ${B}sudo tailscale up${R} and open the printed link to sign in."
  info "Then install Tailscale on the iPad and sign in with the same account."
  TS_PENDING=1
else
  info "skipped"
fi

# ---------------------------------------------------------------- stay awake
step "Keeping the PC reachable"

SLEEP_MASKED=0
if systemctl is-enabled sleep.target >/dev/null 2>&1; then
  info "A suspended PC cannot answer the iPad."
  if ask "Disable suspend/hibernate system-wide?" y; then
    systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target >/dev/null 2>&1
    ok "suspend disabled"
    SLEEP_MASKED=1
  else
    info "skipped"
  fi
else
  ok "suspend is already disabled"
  SLEEP_MASKED=1
fi

# The desktop environment has its own idle/lock settings that systemd does not cover.
if [[ $TARGET_USER != root ]] && command -v gsettings >/dev/null 2>&1; then
  if ask "Also stop the desktop blanking the screen and auto-locking?" y; then
    UID_T=$(id -u "$TARGET_USER")
    run_gs() {
      sudo -u "$TARGET_USER" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$UID_T/bus" \
        gsettings "$@" >/dev/null 2>&1 || true
    }
    run_gs set org.gnome.desktop.session idle-delay 0
    run_gs set org.gnome.desktop.screensaver lock-enabled false
    run_gs set org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type nothing
    ok "screen blanking and auto-lock turned off for $TARGET_USER"
    info "(GNOME only; on KDE/XFCE set this in the power settings panel)"
  fi
fi

# ---------------------------------------------------------------- X11 / Wayland
step "Checking the display server"

SESSION_TYPE=''
SESS=$(loginctl list-sessions --no-legend 2>/dev/null \
       | awk -v u="$TARGET_USER" '$3==u {print $1; exit}') || true
[[ -n ${SESS:-} ]] && SESSION_TYPE=$(loginctl show-session "$SESS" -p Type --value 2>/dev/null) || true

if [[ $SESSION_TYPE == x11 ]]; then
  ok "X11 — this is the reliable option for remote control"
elif [[ $SESSION_TYPE == wayland ]]; then
  warn "Wayland detected."
  info "Recent RustDesk handles Wayland, but screen capture and input can"
  info "misbehave (black screen, ignored clicks). X11 is more dependable."
  echo
  info "Easiest fix, no system changes: log out, click the gear icon on the"
  info "login screen, choose ${B}Xorg${R} / ${B}GNOME on Xorg${R}, log back in."
  echo
  GDM_CONF=''
  for c in /etc/gdm3/custom.conf /etc/gdm/custom.conf; do
    [[ -f $c ]] && { GDM_CONF=$c; break; }
  done
  if [[ -n $GDM_CONF ]] && ask "Or make X11 the default at the login screen now?" n; then
    cp -a "$GDM_CONF" "$GDM_CONF.bak.$(date +%Y%m%d%H%M%S)"
    if grep -qE '^[[:space:]]*#?[[:space:]]*WaylandEnable' "$GDM_CONF"; then
      sed -i -E 's/^[[:space:]]*#?[[:space:]]*WaylandEnable[[:space:]]*=.*/WaylandEnable=false/' "$GDM_CONF"
    else
      sed -i '0,/^\[daemon\]/s//[daemon]\nWaylandEnable=false/' "$GDM_CONF"
    fi
    if grep -q '^WaylandEnable=false' "$GDM_CONF"; then
      ok "X11 set as default in $GDM_CONF (backup kept alongside it)"
      info "Takes effect after a reboot or a restart of the login screen."
      X11_PENDING=1
    else
      warn "could not edit $GDM_CONF; use the login-screen gear icon instead"
    fi
  fi
else
  warn "could not determine the session type${SESSION_TYPE:+ (reported: $SESSION_TYPE)}"
  info "Check it from the desktop with:  echo \$XDG_SESSION_TYPE"
fi

# ---------------------------------------------------------------- summary
printf '\n%s%s\n' "$B" "────────────────────────────────────────────────────────────"
printf ' Setup complete\n'
printf '%s%s\n\n' "────────────────────────────────────────────────────────────" "$R"

printf ' %sOn the iPad:%s\n' "$B" "$R"
printf '   1. Install %sRustDesk%s from the App Store\n' "$B" "$R"
if [[ -n ${RD_ID:-} ]]; then
  printf '   2. Enter ID: %s%s%s\n' "$B" "$RD_ID" "$R"
else
  printf '   2. Enter the ID shown on RustDesk'"'"'s main window on this PC\n'
fi
printf '   3. Enter the permanent password you set above\n'
printf '   4. Pair a Bluetooth mouse + keyboard to the iPad, then switch the\n'
printf '      RustDesk app to mouse mode — far better than touch control\n\n'

printf ' %sWhat you get:%s browsing through this PC'"'"'s network, every app, editing\n' "$B" "$R"
printf ' and saving, and two-way file transfer via the toolbar'"'"'s file button.\n\n'

if [[ -n ${TS_PENDING:-} || -n ${X11_PENDING:-} ]]; then
  printf ' %sStill to do:%s\n' "$YLW" "$R"
  [[ -n ${TS_PENDING:-} ]] && printf '   - sudo tailscale up     (then sign in on the iPad too)\n'
  [[ -n ${X11_PENDING:-} ]] && printf '   - reboot to switch the login screen to X11\n'
  echo
fi

printf ' %sUseful later:%s\n' "$DIM" "$R"
printf '   sudo rustdesk --get-id              show this PC'"'"'s ID\n'
printf '   sudo rustdesk --password '"'"'NEW'"'"'       change the password\n'
printf '   systemctl status rustdesk           check the service\n'
if (( SLEEP_MASKED )); then
  printf '   sudo systemctl unmask sleep.target suspend.target \\\n'
  printf '        hibernate.target hybrid-sleep.target    re-enable suspend\n'
fi
echo
