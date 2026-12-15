#!/bin/bash
# provision.sh - KDE Plasma desktop provisioning for the prx Ubuntu guest.
# Runs INSIDE the guest as root (prx fake root), started by setup-desktop.sh step 4:
#   prx login ubuntu -w /root -e HOME=/root -- bash /root/prx-ubuntu-termux-guest/provision.sh [flags]
# Idempotent: safe to re-run. Config files are compared first and backed up before they are replaced.
#
# Usage: provision.sh [--with-korean] [--with-browser] [--locale LOCALE] [-h|--help]
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
WITH_KOREAN=0
WITH_BROWSER=0
LOCALE=en_US.UTF-8
MARK_DIR=/var/lib/prx-ubuntu-termux
MARK=$MARK_DIR/provisioned
CHROME_KEYRING=/usr/share/keyrings/google-chrome.gpg
CHROME_KEY_URL=https://dl.google.com/linux/linux_signing_key.pub
CHROME_KEY_FPR=EB4C1BFD4F042F6DDDCCEC917721F63BD38B4796
# Anland's patched Ubuntu builds (lfdevs/anland-termux 5.13.4). Stock Ubuntu KWin cannot draw to Anland.
ANLAND_HOLD="kwin-common kwin-data kwin-wayland libkwin6 xwayland"
KWIN_VERSION_WANT="6.6.6-0ubuntu91"
XWAYLAND_VERSION_WANT="24.1.10-92"

log() { printf '[provision] %s\n' "$*"; }
die() { printf '[provision] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
	cat <<'EOF'
Usage: provision.sh [options]

Installs the Anland KWin/Xwayland debs (held), the KDE Plasma (Wayland) desktop packages and the
guest config files (files/<group>/ mirrors the guest root). Run as root in the guest.
Expects the Anland debs in anland/ next to this script (setup-desktop.sh step 4 copies them).

  --with-korean     Korean input (fcitx5-hangul), CJK fonts, ko_KR.UTF-8 locale,
                    kwin input method set to fcitx5
  --with-browser    Google Chrome from Google's apt repository (+ chrome-session wrapper)
  --locale LOCALE   default system locale (default en_US.UTF-8)
  -h, --help        this text
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
		--with-korean) WITH_KOREAN=1; shift ;;
		--with-browser) WITH_BROWSER=1; shift ;;
		--locale) [ $# -ge 2 ] || die "--locale needs a value"; LOCALE=$2; shift 2 ;;
		-h|--help) usage; exit 0 ;;
		*) die "unknown option: $1" ;;
	esac
done

[ "$(id -u)" = 0 ] || die "must run as root in the guest (prx login ubuntu, fake root)"
export DEBIAN_FRONTEND=noninteractive

# -o Dpkg::Options force-confold: sudo-common asks a conffile question otherwise.
APT="apt-get -y -q --no-install-recommends -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef"

dpkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'; }

# Desktop packages (stock Ubuntu archive). Derived from the manually installed set of the working guest.
#  plasma-desktop plasma-workspace  Plasma shell, KDE settings modules and session
#  xsettingsd                       X11 app theming (Xwayland clients)
#  xdg-desktop-portal(-kde)         file dialogs and portals for Chrome and Electron apps
#  dbus dbus-user-session           session bus (system bus: see contrib/system-bus)
#  pipewire pipewire-pulse pipewire-alsa wireplumber libcanberra-pulse plasma-pa
#                                   audio; plasma-pa for the volume applet, libcanberra for event sounds
#  powerdevil kscreen systemsettings  power/display/settings UI (systemsettings is the KCM host)
#  konsole dolphin                  terminal and file manager
#  libvulkan1                       Vulkan loader. Turnip/freedreno and Mesa come from the
#                                   Mesa overlay (setup-desktop.sh step 5), not from apt
#  breeze-gtk-theme kde-config-gtk-style librsvg2-common
#                                   GTK apps look like Breeze; librsvg2-common draws the window-button SVGs
#  locales ca-certificates curl python3
#                                   TLS, and python3 for contrib/sudo-bridge and the timedate1 stub
# kwin-wayland and xwayland are NOT here: they come from the Anland debs (installed and held first).
BASE_PKGS="plasma-desktop plasma-workspace xsettingsd
 xdg-desktop-portal xdg-desktop-portal-kde dbus dbus-user-session
 pipewire pipewire-pulse pipewire-alsa wireplumber libcanberra-pulse plasma-pa
 powerdevil kscreen systemsettings konsole dolphin
 libvulkan1
 breeze-gtk-theme kde-config-gtk-style librsvg2-common
 locales ca-certificates curl python3"

KOREAN_PKGS="fcitx5 fcitx5-hangul fcitx5-frontend-gtk3 fcitx5-frontend-gtk4 fcitx5-frontend-qt6
 kde-config-fcitx5 fonts-noto-cjk"

BROWSER_PKGS="google-chrome-stable gnupg"

# install_tree GROUPDIR: copy every file under GROUPDIR to the same path under /.
# Unchanged files are skipped; a changed existing file is kept as FILE.bak-TIMESTAMP first.
install_tree() {
	local src=$1 rel dst mode
	[ -d "$src" ] || return 0
	(cd "$src" && find . -type f | sed 's|^\./||') | while IFS= read -r rel; do
		dst="/$rel"
		case "$rel" in
			usr/local/bin/*|usr/local/libexec/*) mode=0755 ;;
			*) mode=0644 ;;
		esac
		if [ -f "$dst" ] && cmp -s "$src/$rel" "$dst"; then
			continue
		fi
		mkdir -p "$(dirname "$dst")"
		if [ -e "$dst" ]; then
			cp -p "$dst" "$dst.bak-$(date +%Y%m%d%H%M%S)"
		fi
		install -m "$mode" "$src/$rel" "$dst"
		log "installed $dst"
	done
}

# ensure_locale NAME.UTF-8: generate with localedef --no-archive (locale-gen archive mode fails in prx).
ensure_locale() {
	local name=$1 i18n=${1%%.*}
	if [ -d "/usr/lib/locale/$name" ]; then
		log "locale $name present"
		return 0
	fi
	log "localedef $name"
	localedef --no-archive -i "$i18n" -f UTF-8 "$name" || die "localedef failed for $name"
}

# --- 0. apt index and GNU coreutils --------------------------------------
apt-get -q update

# Ubuntu 26.04 ships Rust coreutils (uutils). Its multicall binary misparses arguments under prx
# (`head: extra argument`), so switch to GNU coreutils before anything else runs.
if dpkg_installed coreutils-from-uutils; then
	log "switching to GNU coreutils"
	# The two packages conflict, so swap them in one transaction (trailing "-" removes).
	$APT --allow-remove-essential install coreutils-from-gnu coreutils-from-uutils-
fi
/usr/bin/head -n 1 /etc/os-release >/dev/null 2>&1 || die "head still fails (uutils multicall?); see notes"

# --- 1. Anland KWin and Xwayland, then hold them ---------------------------
install_anland() {
	local d=$HERE/anland
	ls "$d"/*.deb >/dev/null 2>&1 || die "no Anland debs in $d (setup-desktop.sh step 4 copies them)"
	log "Anland KWin and Xwayland (patched Ubuntu builds)"
	(cd "$d" && $APT install ./*.deb)
	# shellcheck disable=SC2086
	apt-mark hold $ANLAND_HOLD >/dev/null
	log "held: $ANLAND_HOLD"
}
install_anland

# --- 2. locales ------------------------------------------------------------
dpkg_installed locales || $APT install locales
ensure_locale en_US.UTF-8
if [ "$WITH_KOREAN" = 1 ]; then
	ensure_locale ko_KR.UTF-8
fi
ensure_locale "$LOCALE"
printf 'LANG=%s\n' "$LOCALE" > /etc/default/locale

# --- 3. base desktop packages ----------------------------------------------
log "base desktop packages"
# shellcheck disable=SC2086
$APT install $BASE_PKGS

# Ubuntu Mesa GL packages are held so upgrades do not overwrite the Mesa overlay (setup step 5).
# shellcheck disable=SC2086
apt-mark hold libegl-mesa0 libgbm1 libgl1-mesa-dri libglx-mesa0 mesa-libgallium >/dev/null || true
log "held Mesa GL packages (overlay on top)"

# Held packages must still be the Anland builds.
kv=$(dpkg-query -W -f='${Version}' kwin-wayland 2>/dev/null || echo none)
xv=$(dpkg-query -W -f='${Version}' xwayland 2>/dev/null || echo none)
case "$kv" in *"$KWIN_VERSION_WANT"*) ;; *) log "warn: kwin-wayland is $kv, expected $KWIN_VERSION_WANT" ;; esac
case "$xv" in *"$XWAYLAND_VERSION_WANT"*) ;; *) log "warn: xwayland is $xv, expected $XWAYLAND_VERSION_WANT" ;; esac

# --- 4. config drop-ins (files/common) -------------------------------------
install_tree "$HERE/files/common"

# --- 5. Korean input and fonts ---------------------------------------------
if [ "$WITH_KOREAN" = 1 ]; then
	log "Korean packages"
	# shellcheck disable=SC2086
	$APT install $KOREAN_PKGS
	install_tree "$HERE/files/korean"
	# KWin starts fcitx5 as the Wayland input method.
	if command -v kwriteconfig6 >/dev/null 2>&1; then
		kwriteconfig6 --file kwinrc --group Wayland --key InputMethod \
			/usr/share/applications/org.fcitx.Fcitx5.desktop
		log "kwinrc [Wayland] InputMethod set to fcitx5"
	else
		log "warn: kwriteconfig6 not found; set [Wayland] InputMethod in kwinrc by hand"
	fi
else
	log "Korean input skipped (use --with-korean)"
fi

# --- 6. browser ------------------------------------------------------------
if [ "$WITH_BROWSER" = 1 ]; then
	$APT install gnupg ca-certificates curl
	if [ ! -s "$CHROME_KEYRING" ]; then
		tmp=$(mktemp -d)
		curl -fsSL -o "$tmp/key.pub" "$CHROME_KEY_URL" || die "cannot download the Chrome signing key"
		fpr=$(gpg --batch --with-colons --show-keys "$tmp/key.pub" | awk -F: '$1=="fpr"{print $10; exit}')
		[ "$fpr" = "$CHROME_KEY_FPR" ] || die "Chrome signing key fingerprint mismatch: got '$fpr'"
		gpg --batch --yes --dearmor -o "$CHROME_KEYRING" "$tmp/key.pub"
		rm -rf "$tmp"
		log "Chrome signing key installed (fingerprint checked)"
	fi
	install_tree "$HERE/files/browser"
	apt-get -q update
	# shellcheck disable=SC2086
	$APT install $BROWSER_PKGS
	log "Google Chrome: $(dpkg-query -W -f='${Version}' google-chrome-stable 2>/dev/null || echo unknown)"
	log "launch with chrome-session (default CHROME_OZONE=wayland, x11 fallback)"
else
	log "browser skipped (use --with-browser)"
fi

# --- 7. checks -------------------------------------------------------------
missing=""
for bin in plasmashell kwin_wayland dbus-daemon pipewire wireplumber Xwayland; do
	command -v "$bin" >/dev/null 2>&1 || missing="$missing $bin"
done
[ -z "$missing" ] || die "missing after install:$missing"
if [ ! -f /usr/share/vulkan/icd.d/freedreno_icd.aarch64.json ]; then
	log "warn: no freedreno Vulkan ICD found (/usr/share/vulkan/icd.d); GPU will fall back to software"
fi

mkdir -p "$MARK_DIR"
{
	echo "provisioned=$(date +%Y-%m-%dT%H:%M:%S)"
	echo "korean=$WITH_KOREAN"
	echo "browser=$WITH_BROWSER"
	echo "locale=$LOCALE"
	echo "anland_kwin=$kv"
	echo "anland_xwayland=$xv"
} > "$MARK"
log "done (marker $MARK)"
