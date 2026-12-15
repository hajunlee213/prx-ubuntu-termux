#!/data/data/com.termux/files/usr/bin/bash
# setup-desktop.sh - one-command installer: Termux + prx + Ubuntu guest + KDE Plasma (Wayland) on Anland.
#
# Steps (each one is idempotent and is skipped when already done; --only forces one step):
#   1 preflight  Termux, aarch64, free space, Anland app, GPU, reminders (hard-fails only on the first three)
#   2 runtime    Termux packages, prx-hybrid checkout, make install, proot-prx, prx build
#   3 rootfs     Ubuntu Base 26.04 arm64 from cdimage.ubuntu.com, prx install
#   4 guest      copy guest/ into the rootfs and run guest/provision.sh as fake root
#   6 host       bin/* to PREFIX/bin, prx-hybrid contrib (system-bus, pipewire, sudo-bridge, prx-open, prx-apps), puland --dry-run
#
# Usage: setup-desktop.sh [options]     (see -h)
set -eu

REPO_DIR=$(cd "$(dirname "$0")" && pwd)

DISTRO=ubuntu
PREFIX_DIR=$HOME/.local
PRX_REPO=https://github.com/hajunlee213/prx-hybrid.git
PRX_REF=v1.1.0
PRX_SRC=""
ROOTFS_URL=""
ROOTFS_SHA=""
WITH_KOREAN=0
WITH_BROWSER=0
ONLY=""
FROM=""
DRY_RUN=0

UBUNTU_BASE_VERSIONS="26.04 24.04"
UBUNTU_BASE_ROOT=https://cdimage.ubuntu.com/ubuntu-base/releases
CACHE_DIR=${XDG_CACHE_HOME:-$HOME/.cache}/prx-ubuntu-termux
PRX_HOME=${PRX_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/prx}
MIN_FREE_KB=$((6 * 1024 * 1024))
TERMUX_PKGS="git clang make libtalloc curl python netcat-openbsd procps unzip"
ANLAND_TAG=5.13.4
GPU_OPT=auto
GPU_MODE=software
MESA_TAG=mesa-27.0.0-devel-20261129-r1

log()  { printf '%s\n' "$*"; }
info() { printf '  %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
hdr()  { printf '\n== %s ==\n' "$*"; }

# run CMD...: print in --dry-run mode, otherwise execute.
run() {
	if [ "$DRY_RUN" = 1 ]; then
		printf '  [dry-run] %s\n' "$*"
	else
		"$@"
	fi
}

usage() {
	cat <<'EOF'
Usage: setup-desktop.sh [options]

Installs prx, an Ubuntu 26.04 guest and the KDE Plasma desktop started by `puland`.

Options:
  --distro NAME          guest container name (default: ubuntu); the guest is always Ubuntu
  --prefix DIR           host install prefix for prx and puland (default: $HOME/.local)
  --prx-repo URL         prx-hybrid repository (default: https://github.com/hajunlee213/prx-hybrid.git)
  --prx-ref REF          branch, tag or commit to check out (default: v1.1.0, the tested release)
  --prx-src DIR          use a local prx-hybrid checkout instead of cloning
  --rootfs-url URL       rootfs archive to use instead of Ubuntu Base (needs --rootfs-sha256)
  --rootfs-sha256 HEX    SHA-256 of the rootfs archive (default for Ubuntu Base: read from SHA256SUMS)
  --with-korean          Korean input (fcitx5-hangul), CJK fonts, ko_KR.UTF-8 locale
  --with-browser         Google Chrome in the guest
  --gpu MODE             auto|kgsl|software (default: auto = kgsl if /dev/kgsl-3d0 exists)
  --mesa-release TAG     Mesa overlay release for kgsl mode (default: mesa-27.0.0-devel-20261129-r1)
  --anland-release TAG   Anland release for the KWin/Xwayland debs (default: 5.13.4)
  --only STEP            run only STEP (1-6 or name), even if it looks done
  --from STEP            run STEP and the following steps, skipping the ones already done
  --dry-run              print what would be done; change nothing
  -h, --help             show this help

Steps: 1 preflight, 2 runtime, 3 rootfs, 4 guest, 5 mesa (kgsl only), 6 host.
--distro only names the container; without --rootfs-url the guest is always Ubuntu Base 26.04 arm64.
EOF
}

# resolve_gpu_mode: GPU_MODE=kgsl (Adreno /dev/kgsl-3d0: Mesa overlay step runs) or software.
resolve_gpu_mode() {
	case "$GPU_OPT" in
		kgsl)
			GPU_MODE=kgsl
			[ -e /dev/kgsl-3d0 ] || warn "--gpu kgsl given but /dev/kgsl-3d0 is not visible"
			;;
		software) GPU_MODE=software ;;
		auto)
			if [ -e /dev/kgsl-3d0 ]; then GPU_MODE=kgsl; else GPU_MODE=software; fi
			;;
	esac
}

# ---- argument parsing -----------------------------------------------------
step_number() {
	case "$1" in
		1|preflight) echo 1 ;;
		2|runtime) echo 2 ;;
		3|rootfs) echo 3 ;;
		4|guest) echo 4 ;;
		5|mesa) echo 5 ;;
		6|host) echo 6 ;;
		*) die "unknown step: $1 (use 1-5 or preflight|runtime|rootfs|guest|host)" ;;
	esac
}

need_arg() { [ $# -ge 2 ] || die "$1 needs a value"; }

while [ $# -gt 0 ]; do
	case "$1" in
		--distro) need_arg "$@"; DISTRO=$2; shift 2 ;;
		--prefix) need_arg "$@"; PREFIX_DIR=$2; shift 2 ;;
		--prx-repo) need_arg "$@"; PRX_REPO=$2; shift 2 ;;
		--prx-ref) need_arg "$@"; PRX_REF=$2; shift 2 ;;
		--prx-src) need_arg "$@"; PRX_SRC=$2; shift 2 ;;
		--rootfs-url) need_arg "$@"; ROOTFS_URL=$2; shift 2 ;;
		--rootfs-sha256) need_arg "$@"; ROOTFS_SHA=$2; shift 2 ;;
		--with-korean) WITH_KOREAN=1; shift ;;
		--with-browser) WITH_BROWSER=1; shift ;;
		--gpu) need_arg "$@"; GPU_OPT=$2; shift 2 ;;
		--mesa-release) need_arg "$@"; MESA_TAG=$2; shift 2 ;;
		--anland-release) need_arg "$@"; ANLAND_TAG=$2; shift 2 ;;
		--only) need_arg "$@"; ONLY=$(step_number "$2"); shift 2 ;;
		--from) need_arg "$@"; FROM=$(step_number "$2"); shift 2 ;;
		--dry-run) DRY_RUN=1; shift ;;
		-h|--help) usage; exit 0 ;;
		*) die "unknown option: $1 (see --help)" ;;
	esac
done

[ -z "$ONLY" ] || [ -z "$FROM" ] || die "--only and --from cannot be used together"
case "$DISTRO" in
	""|*[!A-Za-z0-9._-]*|-*) die "invalid --distro name: $DISTRO" ;;
esac
if [ -n "$ROOTFS_URL" ] && [ -z "$ROOTFS_SHA" ]; then
	die "--rootfs-url needs --rootfs-sha256"
fi
if [ -n "$ROOTFS_SHA" ] && ! printf '%s' "$ROOTFS_SHA" | grep -Eq '^[0-9a-fA-F]{64}$'; then
	die "--rootfs-sha256 must be 64 hex digits"
fi
case "$GPU_OPT" in auto|kgsl|software) ;; *) die "invalid --gpu: $GPU_OPT (auto|kgsl|software)" ;; esac
if ! printf '%s' "$MESA_TAG" | grep -Eq '^[0-9A-Za-z._-]+$'; then
	die "invalid --mesa-release: $MESA_TAG"
fi
if ! printf '%s' "$ANLAND_TAG" | grep -Eq '^[0-9A-Za-z._-]+$'; then
	die "invalid --anland-release: $ANLAND_TAG"
fi
if [ -n "$PRX_SRC" ] && [ ! -f "$PRX_SRC/Makefile" ]; then
	die "--prx-src $PRX_SRC has no Makefile"
fi

PRX_BIN=$PREFIX_DIR/bin/prx
MARK_DIR=$PRX_HOME/setup-desktop/$DISTRO
ROOTFS_DIR=$PRX_HOME/rootfs/$DISTRO

# A step selected with --only always runs; otherwise a done step is skipped.
should_run() {
	local n=$1
	if [ -n "$ONLY" ]; then
		[ "$ONLY" = "$n" ] && return 0
		return 1
	fi
	if [ -n "$FROM" ] && [ "$n" -lt "$FROM" ]; then
		return 1
	fi
	return 0
}
forced() { [ -n "$ONLY" ]; }
mark_done() {
	[ "$DRY_RUN" = 1 ] && return 0
	mkdir -p "$MARK_DIR"
	date +%Y-%m-%dT%H:%M:%S > "$MARK_DIR/step$1.done"
}

# stage_file SRC DST MODE [SED_EXPR]: install SRC to DST when the content differs.
# An existing DST is kept as DST.bak-TIMESTAMP before it is replaced.
stage_file() {
	local src=$1 dst=$2 mode=$3 expr=${4:-}
	if [ "$DRY_RUN" = 1 ]; then
		printf '  [dry-run] install %s -> %s (%s)\n' "$src" "$dst" "$mode"
		return 0
	fi
	[ -f "$src" ] || die "missing source file: $src"
	mkdir -p "$CACHE_DIR/stage"
	local tmp
	tmp=$(mktemp "$CACHE_DIR/stage/f.XXXXXX")
	if [ -n "$expr" ]; then
		sed "$expr" "$src" > "$tmp"
	else
		cat "$src" > "$tmp"
	fi
	chmod "$mode" "$tmp"
	if [ -f "$dst" ] && cmp -s "$tmp" "$dst"; then
		rm -f "$tmp"
		info "unchanged $dst"
		return 0
	fi
	# Termux's umask is 077; guest system directories need the usual 755.
	(umask 022 && mkdir -p "$(dirname "$dst")")
	if [ -e "$dst" ]; then
		cp -p "$dst" "$dst.bak-$(date +%Y%m%d%H%M%S)"
	fi
	mv -f "$tmp" "$dst"
	chmod "$mode" "$dst"
	info "installed $dst"
}

# ---- step 1: preflight ----------------------------------------------------
step_preflight() {
	hdr "1 preflight"
	local termux_ok arch_ok space_ok anland_apk anland_bin gpu_ok rish_ok
	local avail_kb arch pm_out
	case "${PREFIX:-}" in
		*com.termux*) termux_ok="ok" ;;
		*) termux_ok="FAIL (not Termux)" ;;
	esac
	arch=$(uname -m 2>/dev/null || echo unknown)
	if [ "$arch" = aarch64 ]; then arch_ok="ok ($arch)"; else arch_ok="FAIL ($arch)"; fi
	avail_kb=$(df -Pk "$HOME" 2>/dev/null | tail -n 1 | awk '{print $4}')
	avail_kb=${avail_kb:-0}
	if [ "$avail_kb" -ge "$MIN_FREE_KB" ]; then
		space_ok="ok ($((avail_kb / 1024 / 1024)) GB free in \$HOME)"
	else
		space_ok="FAIL ($((avail_kb / 1024 / 1024)) GB free, need 6 GB)"
	fi
	# Anland Android app: read-only query, works without root. Package com.anland.termux.
	pm_out=$(timeout 15 pm path com.anland.termux 2>/dev/null || true)
	if [ -n "$pm_out" ]; then anland_apk="ok (com.anland.termux)"; else anland_apk="NOT DETECTED: install the Anland APK (package com.anland.termux)"; fi
	if command -v anland >/dev/null 2>&1; then
		anland_bin="ok ($(command -v anland))"
	else
		anland_bin="missing: Termux package 'anland' (Anland display daemon, not in the default repos)"
	fi
	case "$GPU_MODE" in
		kgsl) gpu_ok="mode kgsl: Adreno KGSL present, Mesa overlay step" ;;
		*) gpu_ok="mode software: no Adreno KGSL (non-Adreno untested, software rendering)" ;;
	esac
	if [ -x "$HOME/.local/bin/rish" ]; then rish_ok="present (optional)"; else rish_ok="not found (optional, Shizuku shell)"; fi

	printf '%-18s %s\n' "check" "result"
	printf '%-18s %s\n' "------------------" "------------------------------------------"
	printf '%-18s %s\n' "Termux" "$termux_ok"
	printf '%-18s %s\n' "CPU arch" "$arch_ok"
	printf '%-18s %s\n' "free space" "$space_ok"
	printf '%-18s %s\n' "Anland APK" "$anland_apk"
	printf '%-18s %s\n' "anland (Termux)" "$anland_bin"
	printf '%-18s %s\n' "GPU" "$gpu_ok"
	printf '%-18s %s\n' "rish/Shizuku" "$rish_ok"

	case "$termux_ok$arch_ok$space_ok" in
		*FAIL*) die "preflight failed (see table)" ;;
	esac
	case "$anland_apk$anland_bin" in
		*NOT*|*missing*)
			warn "Anland is needed for puland. Install the APK and the 'anland' Termux package, then re-run."
			;;
	esac
	cat <<'EOF'

Reminders:
  - Android battery optimization: set Termux and the Anland app to "Unrestricted" / "Don't optimize".
  - Android 12+ phantom process killer: if the desktop dies after a few seconds, turn it off
    (Developer options, or the vendor's app-freezer / process-limit setting).
  - Keep Anland running in the background while the desktop is up.
  - Shizuku is optional. It is only used by the perf tools (rish), not by the installer.
EOF
}

# ---- step 2: runtime ------------------------------------------------------
step_runtime() {
	hdr "2 runtime (prx-hybrid)"
	local src missing p
	if ! forced && [ -x "$PREFIX_DIR/bin/prx" ] && [ -x "$PREFIX_DIR/bin/proot-prx" ]; then
		info "already installed (prx and proot-prx in $PREFIX_DIR/bin): skip; use --only 2 to update"
		mark_done 2
		return 0
	fi

	missing=""
	for p in $TERMUX_PKGS; do
		dpkg -s "$p" >/dev/null 2>&1 || missing="$missing $p"
	done
	if [ -n "$missing" ]; then
		info "Termux packages to install:$missing"
		# shellcheck disable=SC2086
		run pkg install -y $missing
	else
		info "Termux packages present: $TERMUX_PKGS"
	fi

	if [ -n "$PRX_SRC" ]; then
		src=$PRX_SRC
		info "using local checkout $src"
	else
		src=$CACHE_DIR/prx-hybrid
		if [ ! -d "$src/.git" ]; then
			info "clone $PRX_REPO ($PRX_REF) -> $src"
			run mkdir -p "$src"
			run git -C "$src" init -q
			run git -C "$src" remote add origin "$PRX_REPO"
		fi
		info "fetch $PRX_REF"
		run env GIT_PAGER=cat git -C "$src" fetch -q --depth 1 origin "$PRX_REF"
		run env GIT_PAGER=cat git -C "$src" checkout -q -f FETCH_HEAD
	fi

	info "make install PREFIX=$PREFIX_DIR"
	run make -C "$src" install PREFIX="$PREFIX_DIR"
	info "make install-proot-prx PREFIX=$PREFIX_DIR"
	run make -C "$src" install-proot-prx PREFIX="$PREFIX_DIR"
	info "prx build"
	run "$PRX_BIN" build

	if [ "$DRY_RUN" = 1 ]; then
		info "[dry-run] check: $PRX_BIN --version; $PREFIX_DIR/bin/proot-prx --prx-escape-version"
	else
		[ -x "$PRX_BIN" ] || die "$PRX_BIN not installed"
		info "prx: $("$PRX_BIN" --version 2>&1 | head -n 1)"
		info "proot-prx escape contract: $("$PREFIX_DIR/bin/proot-prx" --prx-escape-version 2>&1 | head -n 1)"
	fi
	mark_done 2
}

# Ubuntu 26.04 links /usr/bin/<tool> to the Rust coreutils (uutils) multicall binary, whose argument
# parsing breaks under prx (`head: extra argument`). Base images also carry GNU coreutils as
# /usr/bin/gnu<tool>. Point the links at the GNU tools from the host, so apt and dpkg work until
# provision.sh installs coreutils-from-gnu properly. Idempotent.
gnu_coreutils_links() {
	local l t name n=0
	for l in "$ROOTFS_DIR"/usr/bin/* "$ROOTFS_DIR"/usr/sbin/*; do
		[ -L "$l" ] || continue
		t=$(readlink "$l")
		case "$t" in */cargo/bin/coreutils/*) ;; *) continue ;; esac
		name=${t##*/}
		[ -e "$ROOTFS_DIR/usr/bin/gnu$name" ] || continue
		if [ "${l%/*}" = "$ROOTFS_DIR/usr/bin" ]; then ln -sfn "gnu$name" "$l"; else ln -sfn "../bin/gnu$name" "$l"; fi
		n=$((n + 1))
	done
	[ "$n" -eq 0 ] || info "pointed $n coreutils links at the GNU tools (gnu*)"
}

# ---- step 3: rootfs -------------------------------------------------------
# Sets ROOTFS_FETCH_URL, ROOTFS_FETCH_SHA and ROOTFS_FETCH_NAME.
resolve_ubuntu_base() {
	local ver esc sums line file base
	for ver in $UBUNTU_BASE_VERSIONS; do
		base=$UBUNTU_BASE_ROOT/$ver/release
		sums=$(curl -fsSL --retry 3 "$base/SHA256SUMS") || continue
		esc=$(printf '%s' "$ver" | sed 's/\./\\./g')
		# Prefer the numbered point release (26.04.1) over the unsuffixed alias.
		line=$(printf '%s\n' "$sums" | grep -E "ubuntu-base-${esc}\.[0-9]+-base-arm64\.tar\.gz\$" | sort -V | tail -n 1)
		if [ -z "$line" ]; then
			line=$(printf '%s\n' "$sums" | grep -E "ubuntu-base-${esc}-base-arm64\.tar\.gz\$" | head -n 1)
		fi
		[ -n "$line" ] || continue
		ROOTFS_FETCH_SHA=$(printf '%s' "$line" | awk '{print $1}')
		file=$(printf '%s' "$line" | awk '{print $2}' | sed 's/^\*//')
		ROOTFS_FETCH_NAME=$file
		ROOTFS_FETCH_URL=$base/$file
		if [ "$ver" != "26.04" ]; then
			warn "Ubuntu 26.04 base not published; falling back to $ver"
		fi
		return 0
	done
	die "no Ubuntu Base arm64 archive found in $UBUNTU_BASE_ROOT (use --rootfs-url)"
}

step_rootfs() {
	hdr "3 rootfs ($DISTRO)"
	if [ -f "$ROOTFS_DIR/etc/os-release" ] && ! forced; then
		info "container $DISTRO exists at $ROOTFS_DIR: skip"
		return 0
	fi
	if [ -f "$ROOTFS_DIR/etc/os-release" ] && forced; then
		info "container $DISTRO exists; --only 3 would run prx install over it. Refusing."
		die "remove the container first (prx remove $DISTRO) to reinstall"
	fi
	if [ -n "$ROOTFS_URL" ]; then
		ROOTFS_FETCH_URL=$ROOTFS_URL
		ROOTFS_FETCH_SHA=$ROOTFS_SHA
		ROOTFS_FETCH_NAME=$(basename "$ROOTFS_URL")
	else
		info "looking up Ubuntu Base arm64 on cdimage.ubuntu.com"
		resolve_ubuntu_base
		if [ -n "$ROOTFS_SHA" ]; then
			ROOTFS_FETCH_SHA=$ROOTFS_SHA
			info "using --rootfs-sha256 instead of SHA256SUMS"
		fi
	fi
	info "archive: $ROOTFS_FETCH_URL"
	info "sha256 : $ROOTFS_FETCH_SHA"

	local file="$CACHE_DIR/rootfs/$ROOTFS_FETCH_NAME" actual
	if [ "$DRY_RUN" = 1 ]; then
		info "[dry-run] download to $file, verify sha256, then: $PRX_BIN install $DISTRO $file --sha256 <hex>"
		return 0
	fi
	mkdir -p "$CACHE_DIR/rootfs"
	if [ ! -f "$file" ]; then
		curl -fL --retry 3 -o "$file.part" "$ROOTFS_FETCH_URL"
		mv -f "$file.part" "$file"
	fi
	actual=$(sha256sum "$file" | awk '{print $1}')
	if [ "$actual" != "$(printf '%s' "$ROOTFS_FETCH_SHA" | tr 'A-F' 'a-f')" ]; then
		rm -f "$file"
		die "sha256 mismatch for $file (got $actual)"
	fi
	[ -x "$PRX_BIN" ] || die "$PRX_BIN missing: run step 2 first"
	run "$PRX_BIN" install "$DISTRO" "$file" --sha256 "$ROOTFS_FETCH_SHA"
	if [ "$DRY_RUN" = 0 ]; then
		gnu_coreutils_links
		# Post-install check: dangling links and whether head works (uutils multicall problem).
		chk=$("$PRX_BIN" login "$DISTRO" -- sh -c 'n=$(find /usr/bin /usr/sbin /usr/lib/cargo/bin -xtype l 2>/dev/null | wc -l); echo "dangling_links=$n"; if /usr/bin/head -n 1 /etc/os-release >/dev/null 2>&1; then echo head=ok; else echo head=broken; fi' 2>&1) || true
		printf '%s\n' "$chk" | sed 's/^/  guest: /'
		case "$chk" in *head=broken*) die "guest head is still broken after the GNU coreutils links (uutils multicall)" ;; esac
	else
		info "[dry-run] check: prx login $DISTRO -- head -n 1 /etc/os-release and dangling-link count"
	fi
	mark_done 3
}

# ---- step 4: guest provisioning -------------------------------------------
# Anland 5.13.4 release (lfdevs/anland-termux): patched Ubuntu KWin and Xwayland. Stock Ubuntu KWin
# cannot draw to Anland, so these are mandatory. Pinned SHA-256 of the assets (computed from the
# release downloads, 2026-12-15); other tags use the GitHub API digest of each asset.
# Format: TAG ASSET SHA256
ANLAND_PINNED="5.13.4 kwin_anland-5.13-4_6.6.6-0ubuntu91.zip aaefe8379aae8f1cbcb7fb11074d7eb4bf0d10331771ac2faf395a5d9afa0bdc
5.13.4 xwayland_24.1.10-92_arm64.deb 62b6ff60164b46e4eecad5b2e752d89c5fa47f58749570b654924d46e30bcf3d"
ANLAND_REPO=lfdevs/anland-termux
ANLAND_PY='
import json, re, sys
d = json.load(sys.stdin)
want = [("kwin", r"^kwin_anland-5\.13-[0-9]+_6\.6\.6-0ubuntu91\.zip$"),
        ("xwayland", r"^xwayland_24\.1\.10-92_arm64\.deb$")]
for role, rx in want:
    hits = [a for a in d.get("assets", []) if re.match(rx, a["name"])]
    if len(hits) != 1:
        sys.exit("asset for %s: %d matches" % (role, len(hits)))
    a = hits[0]
    dg = (a.get("digest") or "").replace("sha256:", "")
    print("|".join([role, a["name"], str(a["size"]), dg, a["browser_download_url"]]))
'

# fetch_anland: Anland KWin and Xwayland debs for ANLAND_TAG into ANLAND_DEBS_DIR (real run).
# Dry-run only reads the release metadata and prints what would be fetched.
fetch_anland() {
	local api json rows role name size dg url pin sha dir f zip xw n
	api=https://api.github.com/repos/$ANLAND_REPO/releases/tags/$ANLAND_TAG
	json=$(curl -fsSL --retry 3 "$api") || die "cannot read $api"
	rows=$(printf '%s' "$json" | python3 -I -c "$ANLAND_PY") || die "Anland release $ANLAND_TAG: unexpected asset list"
	dir=$CACHE_DIR/anland/$ANLAND_TAG
	ANLAND_DEBS_DIR=$dir/debs
	info "Anland $ANLAND_TAG (github.com/$ANLAND_REPO):"
	while IFS='|' read -r role name size dg url; do
		[ "$size" -le 52428800 ] || die "$name is $size bytes (> 50 MB): not downloaded, TODO"
		pin=$(printf '%s\n' "$ANLAND_PINNED" | awk -v t="$ANLAND_TAG" -v n="$name" '$1==t && $2==n {print $3}')
		sha=$dg
		if [ -n "$pin" ]; then
			if [ -n "$dg" ] && [ "$dg" != "$pin" ]; then
				die "$name: GitHub API digest differs from the pinned SHA-256"
			fi
			sha=$pin
		fi
		[ -n "$sha" ] || die "$name: no SHA-256 (no pin, no API digest)"
		info "  $role: $name ($size bytes) sha256 $sha [source: $([ -n "$pin" ] && echo pinned || echo GitHub API digest)]"
		[ "$DRY_RUN" = 1 ] && continue
		mkdir -p "$dir"
		f=$dir/$name
		if [ ! -f "$f" ] || [ "$(sha256sum "$f" | awk '{print $1}')" != "$sha" ]; then
			curl -fL --retry 3 -o "$f.part" "$url"
			mv -f "$f.part" "$f"
		fi
		if [ "$(sha256sum "$f" | awk '{print $1}')" != "$sha" ]; then
			rm -f "$f"
			die "$name: sha256 mismatch"
		fi
	done <<< "$rows"

	if [ "$DRY_RUN" = 1 ]; then
		info "[dry-run] unzip kwin zip into a fresh dir, verify its sha256sums.txt, stage 5 debs in $ANLAND_DEBS_DIR"
		return 0
	fi
	zip=$(find "$dir" -maxdepth 1 -name 'kwin_anland-*.zip' | head -n 1)
	xw=$(find "$dir" -maxdepth 1 -name 'xwayland_*.deb' | head -n 1)
	[ -n "$zip" ] && [ -n "$xw" ] || die "Anland assets missing in $dir"
	rm -rf "$dir/unzip"
	mkdir -p "$dir/unzip"
	unzip -q "$zip" -d "$dir/unzip"
	[ -f "$dir/unzip/sha256sums.txt" ] || die "zip has no sha256sums.txt"
	(cd "$dir/unzip" && sha256sum -c sha256sums.txt >/dev/null) || die "in-zip sha256sums.txt check failed"
	rm -rf "$ANLAND_DEBS_DIR"
	mkdir -p "$ANLAND_DEBS_DIR"
	find "$dir/unzip" -name '*.deb' -exec cp {} "$ANLAND_DEBS_DIR"/ \;
	cp "$xw" "$ANLAND_DEBS_DIR"/
	n=$(find "$ANLAND_DEBS_DIR" -name '*.deb' | wc -l)
	[ "$n" -eq 5 ] || die "expected 5 Anland debs, got $n"
	info "staged $n Anland debs in $ANLAND_DEBS_DIR"
}

# dpkg_has PKG: installed according to the guest dpkg database (host-side read only).
dpkg_has() {
	awk -v want="$1" 'BEGIN { RS = ""; FS = "\n" }
		{ name = ""; st = ""
		  for (i = 1; i <= NF; i++) {
			if ($i ~ /^Package: /) name = substr($i, 10)
			if ($i ~ /^Status: /) st = $i
		  }
		  if (name == want && st ~ / installed$/) found = 1 }
		END { exit (found ? 0 : 1) }' "$ROOTFS_DIR/var/lib/dpkg/status" 2>/dev/null
}

# guest_marker_ok: provision.sh wrote its marker, or (containers provisioned before this
# script existed) the packages it installs are present in the guest dpkg database.
guest_marker_ok() {
	local m=$ROOTFS_DIR/var/lib/prx-ubuntu-termux/provisioned p
	if [ -f "$m" ]; then
		if [ "$WITH_KOREAN" = 1 ]; then grep -q '^korean=1' "$m" || return 1; fi
		if [ "$WITH_BROWSER" = 1 ]; then grep -q '^browser=1' "$m" || return 1; fi
		return 0
	fi
	for p in plasma-desktop kwin-wayland pipewire; do
		dpkg_has "$p" || return 1
	done
	if [ "$WITH_KOREAN" = 1 ]; then dpkg_has fcitx5-hangul || return 1; fi
	if [ "$WITH_BROWSER" = 1 ]; then dpkg_has google-chrome-stable || return 1; fi
	return 0
}

step_guest() {
	hdr "4 guest provisioning ($DISTRO)"
	local flags="" guest_dst=$ROOTFS_DIR/root/prx-ubuntu-termux-guest
	[ "$WITH_KOREAN" = 1 ] && flags="$flags --with-korean"
	[ "$WITH_BROWSER" = 1 ] && flags="$flags --with-browser"
	if ! forced && guest_marker_ok; then
		info "already provisioned (flags:${flags:- none}): skip"
		mark_done 4
		return 0
	fi
	[ -f "$ROOTFS_DIR/etc/os-release" ] || [ "$DRY_RUN" = 1 ] || die "container $DISTRO is missing"
	fetch_anland
	[ "$DRY_RUN" = 1 ] || gnu_coreutils_links
	info "copy guest/ -> $guest_dst"
	run mkdir -p "$guest_dst"
	run cp -R "$REPO_DIR/guest/." "$guest_dst/"
	if [ "$DRY_RUN" = 1 ]; then
		info "[dry-run] copy Anland debs -> $guest_dst/anland/"
	else
		rm -rf "$guest_dst/anland"
		mkdir -p "$guest_dst/anland"
		cp "$ANLAND_DEBS_DIR"/*.deb "$guest_dst/anland/"
	fi
	run chmod 0755 "$guest_dst/provision.sh"
	# shellcheck disable=SC2086
	run "$PRX_BIN" login "$DISTRO" -w /root -e HOME=/root -- \
		bash /root/prx-ubuntu-termux-guest/provision.sh $flags
	if [ "$DRY_RUN" = 0 ] && ! guest_marker_ok; then
		die "provisioning did not finish (no marker in $ROOTFS_DIR/var/lib/prx-ubuntu-termux)"
	fi
	mark_done 4
}

# ---- step 5: Mesa overlay (KGSL Turnip) ----------------------------------
# lfdevs/mesa-for-android-container: Turnip/freedreno drivers and the Vulkan ICD for Adreno, laid
# over the Ubuntu Mesa packages of the guest (which provision.sh holds). Only for GPU_MODE=kgsl.
# Format of MESA_PINNED: TAG ASSET SHA256 SIZE (SHA from the GitHub API digest, 2026-12-15).
MESA_REPO=lfdevs/mesa-for-android-container
MESA_PINNED="mesa-27.0.0-devel-20261129-r1 mesa-for-android-container_27.0.0-devel-20261129-r1_ubuntu_resolute_arm64.tar.gz e17a5e5bf49b1fc11128d41c2e574baf95fc71c467a8d80d6b4547e06cda330d 12921151"
MESA_PY='
import json, re, sys
d = json.load(sys.stdin)
hits = [a for a in d.get("assets", []) if re.match(r"^mesa-for-android-container_.*_ubuntu_resolute_arm64\.tar\.gz$", a["name"])]
if len(hits) != 1:
    sys.exit("mesa: %d matching assets" % len(hits))
a = hits[0]
print("|".join([a["name"], str(a["size"]), (a.get("digest") or "").replace("sha256:", ""), a["browser_download_url"]]))
'

# check_mesa_archive FILE: refuse anything that is not a ./usr/... tree with relative links.
check_mesa_archive() {
	local bad
	bad=$(tar -tzf "$1" | grep -v -e '^\./$' -e '^\./usr/' | head -n 1 || true)
	[ -z "$bad" ] || die "Mesa archive member outside ./usr: $bad"
	bad=$(tar -tzf "$1" | grep -E '(^/|/\.\./|^\.\./)' | head -n 1 || true)
	[ -z "$bad" ] || die "Mesa archive has an unsafe path: $bad"
	bad=$(tar -tvzf "$1" | grep '^l' | grep -- ' -> /' | head -n 1 || true)
	[ -z "$bad" ] || die "Mesa archive has an absolute symlink: $bad"
}

step_mesa() {
	hdr "5 Mesa overlay (KGSL Turnip)"
	if [ "$GPU_MODE" != kgsl ]; then
		info "GPU mode is $GPU_MODE: Mesa overlay skipped (non-Adreno path untested)"
		return 0
	fi
	local mark=$ROOTFS_DIR/var/lib/prx-ubuntu-termux/mesa.sha256
	local icd=$ROOTFS_DIR/usr/share/vulkan/icd.d/freedreno_icd.aarch64.json
	if ! forced && [ -f "$mark" ] && [ -f "$icd" ]; then
		info "already applied ($(head -n 1 "$mark")): skip; use --only 5 to re-apply"
		return 0
	fi
	local api json row name size dg url pin sha dir f
	api=https://api.github.com/repos/$MESA_REPO/releases/tags/$MESA_TAG
	json=$(curl -fsSL --retry 3 "$api") || die "cannot read $api"
	row=$(printf '%s' "$json" | python3 -I -c "$MESA_PY") || die "Mesa release $MESA_TAG: asset not found"
	IFS='|' read -r name size dg url <<< "$row"
	[ "$size" -le 52428800 ] || die "$name is $size bytes (> 50 MB): not downloaded, TODO"
	pin=$(printf '%s\n' "$MESA_PINNED" | awk -v t="$MESA_TAG" -v n="$name" '$1==t && $2==n {print $3}')
	sha=$dg
	if [ -n "$pin" ]; then
		if [ -n "$dg" ] && [ "$dg" != "$pin" ]; then
			die "$name: GitHub API digest differs from the pinned SHA-256"
		fi
		sha=$pin
	fi
	[ -n "$sha" ] || die "$name: no SHA-256 (no pin, no API digest)"
	info "Mesa $MESA_TAG: $name ($size bytes) sha256 $sha [source: $([ -n "$pin" ] && echo pinned || echo GitHub API digest)]"
	if [ "$DRY_RUN" = 1 ]; then
		info "[dry-run] download to cache, check members, tar -xzf into $ROOTFS_DIR, write $mark"
		return 0
	fi
	dir=$CACHE_DIR/mesa/$MESA_TAG
	f=$dir/$name
	mkdir -p "$dir"
	if [ ! -f "$f" ] || [ "$(sha256sum "$f" | awk '{print $1}')" != "$sha" ]; then
		curl -fL --retry 3 -o "$f.part" "$url"
		mv -f "$f.part" "$f"
	fi
	if [ "$(sha256sum "$f" | awk '{print $1}')" != "$sha" ]; then
		rm -f "$f"
		die "$name: sha256 mismatch"
	fi
	check_mesa_archive "$f"
	# Host tar straight into the rootfs (prx's tar fails on symlinks and overwrites). Members were
	# checked above: all under ./usr, relative links only.
	tar -xzf "$f" -C "$ROOTFS_DIR" --no-same-owner
	[ -f "$icd" ] || die "freedreno ICD not found after extraction: $icd"
	mkdir -p "$(dirname "$mark")"
	printf '%s %s\n' "$sha" "$MESA_TAG" > "$mark"
	info "Mesa overlay applied; ICD: $icd"
	mark_done 5
}

# ---- step 6: host scripts and contrib -------------------------------------
step_host() {
	hdr "6 host scripts and contrib"
	local src f name me c
	src=$PRX_SRC
	[ -n "$src" ] || src=$CACHE_DIR/prx-hybrid
	me=$(id -un 2>/dev/null || echo u0)

	# This repo's bin/* (whatever exists at run time).
	for f in "$REPO_DIR"/bin/*; do
		[ -f "$f" ] || continue
		name=$(basename "$f")
		stage_file "$f" "$PREFIX_DIR/bin/$name" 0755
	done

	# contrib/system-bus: guest files (README "Install"). USER in the polkit rule = host user.
	c=$src/contrib/system-bus
	if [ "$DRY_RUN" = 1 ] && [ ! -d "$c" ]; then
		info "[dry-run] prx-hybrid checkout not present yet; contrib paths are checked at run time"
	else
		stage_file "$c/system-local.conf" "$ROOTFS_DIR/etc/dbus-1/system-local.conf" 0644
		stage_file "$c/prx-dbus-helper" "$ROOTFS_DIR/usr/local/libexec/prx-dbus-helper" 0755
		stage_file "$c/prx-timedate1" "$ROOTFS_DIR/usr/local/libexec/prx-timedate1" 0755
		stage_file "$c/org.freedesktop.timedate1.service" \
			"$ROOTFS_DIR/usr/local/share/dbus-1/system-services/org.freedesktop.timedate1.service" 0644
		stage_file "$c/org.freedesktop.timedate1.conf" \
			"$ROOTFS_DIR/etc/dbus-1/system.d/org.freedesktop.timedate1.conf" 0644
		stage_file "$c/49-prx.rules" "$ROOTFS_DIR/etc/polkit-1/rules.d/49-prx.rules" 0644 \
			"s/subject.user == \"USER\"/subject.user == \"$me\"/"
		stage_file "$c/session-start-snippet.sh" "$ROOTFS_DIR/usr/local/libexec/prx-system-bus-start" 0755
	fi

	# contrib/pipewire: no real-time threads for PipeWire clients (RLIMIT_RTTIME is 0 under prx).
	c=$src/contrib/pipewire
	if [ -f "$c/90-prx-no-rt.conf" ]; then
		stage_file "$c/90-prx-no-rt.conf" "$ROOTFS_DIR/etc/pipewire/client.conf.d/90-prx-no-rt.conf" 0644
	elif [ "$DRY_RUN" = 0 ]; then
		warn "$c/90-prx-no-rt.conf not found; PipeWire clients such as plasmashell may be killed (RLIMIT_RTTIME)"
	fi

	# contrib/sudo-bridge (README "Install").
	c=$src/contrib/sudo-bridge
	if [ "$DRY_RUN" = 1 ] && [ ! -d "$c" ]; then
		info "[dry-run] sudo-bridge files are checked at run time"
	else
		stage_file "$c/prx-sudo-daemon" "$PREFIX_DIR/bin/prx-sudo-daemon" 0755
		stage_file "$c/prx-sudo-client" "$ROOTFS_DIR/usr/local/lib/prx-sudo/prx-sudo-client" 0755
		stage_file "$c/sudo" "$ROOTFS_DIR/usr/local/bin/sudo" 0755
	fi

	# contrib/prx-apps: host launcher for the Termux-side X11 apps (own install script).
	if [ "$DRY_RUN" = 1 ]; then
		info "[dry-run] $src/contrib/prx-apps/install.sh --prefix $PREFIX_DIR --distro $DISTRO"
	else
		[ -f "$src/contrib/prx-apps/install.sh" ] || die "missing $src/contrib/prx-apps/install.sh"
		bash "$src/contrib/prx-apps/install.sh" --prefix "$PREFIX_DIR" --distro "$DISTRO"
	fi

	# contrib/prx-open: host daemon used by puland (added by prx-hybrid; skipped if absent).
	po=$src/contrib/prx-open/prx-open-daemon
	if [ -f "$po" ]; then
		stage_file "$po" "$PREFIX_DIR/bin/prx-open-daemon" 0755
	else
		warn "$po not found; prx-open-daemon not installed (puland needs it)"
	fi

	# Final check: puland dry-run prints the prx command line and checks; it starts nothing.
	if [ "$DRY_RUN" = 1 ]; then
		info "[dry-run] PRXPLASMA_DISTRO=$DISTRO $PREFIX_DIR/bin/puland --dry-run"
	else
		[ -x "$PREFIX_DIR/bin/puland" ] || die "$PREFIX_DIR/bin/puland not installed (is bin/ in this repo complete?)"
		run env PRXPLASMA_DISTRO="$DISTRO" "$PREFIX_DIR/bin/puland" --dry-run
	fi
	mark_done 6
}

# ---- main -----------------------------------------------------------------
resolve_gpu_mode
[ "$DRY_RUN" = 1 ] && log "DRY RUN: nothing will be changed"
log "distro=$DISTRO prefix=$PREFIX_DIR prx-ref=$PRX_REF korean=$WITH_KOREAN browser=$WITH_BROWSER"

if should_run 1; then step_preflight; fi
if should_run 2; then step_runtime; fi
if should_run 3; then step_rootfs; fi
if should_run 4; then step_guest; fi
if should_run 5; then step_mesa; fi
if should_run 6; then step_host; fi

if [ "$DRY_RUN" = 1 ]; then
	log ""
	log "dry run finished; nothing was changed."
	exit 0
fi

cat <<EOF

== next steps ==
  1. Open the Anland app (com.anland.termux) and leave it running.
  2. In Termux run: $( [ "$DISTRO" = ubuntu ] && echo puland || echo "PRXPLASMA_DISTRO=$DISTRO puland")
     (first start takes a while; puland --stop stops the desktop, puland --restart restarts it)
  3. Korean input: Shift/Hangul key on the keyboard; check fcitx5 in the Plasma tray.
  4. Chrome (if --with-browser): chrome-session inside the desktop, or from the app menu.
EOF
