# prx-ubuntu-termux

**Ubuntu with KDE Plasma on your Android phone**

> [!WARNING]
> **Tested only on Qualcomm Snapdragon (Adreno GPU, `/dev/kgsl-3d0`).**
> GPU acceleration uses Mesa Turnip/Freedreno through KGSL. On other SoCs (Mali, Exynos,
> MediaTek, Tensor) the installer and `puland` fall back to software rendering (llvmpipe).
> That path is untested and will be slow. Reports from other devices are welcome.

This repository sets up a full Ubuntu 26.04 desktop (KDE Plasma 6, KWin on Wayland) inside
Termux, without root, and shows it on screen through the [Anland](https://github.com/lfdevs/anland-termux)
display app.

- **Runtime:** [prx-hybrid](https://github.com/hajunlee213/prx-hybrid) runs the Ubuntu guest
  (an `LD_PRELOAD` container, no root, no ptrace for ordinary programs).
- **Display:** the guest's own `kwin_wayland` draws to the Anland daemon on the Android side.
- **Launcher:** `puland` starts and stops the Plasma session.

This combination (Ubuntu + KDE Plasma + KWin Wayland + Anland) is the reference desktop of
prx-hybrid: the runtime is tested against it and it is maintained with each prx-hybrid release.

## Before you start

You need:

- **Termux from F-Droid or GitHub.** The Google Play build is not supported.
- **The Anland app.** Install the `AnlandTermux-*.apk` from the
  [anland-termux releases](https://github.com/lfdevs/anland-termux/releases) by hand
  (Android apps cannot be installed from a Termux shell). The Termux-side `anland` daemon comes
  from the same release (`anland_*_aarch64.deb`): `pkg install ./anland_*_aarch64.deb`.
- **An aarch64 device**, Android 12 or later recommended.
- **About 6 GB of free space** and Wi-Fi (the desktop is a large download).
- **Battery settings:** set Termux and Anland to "Unrestricted" / "Don't optimize".
- **Android 12+ phantom process killer:** if the desktop dies a few seconds or minutes after it
  starts, turn the phantom process killer off (Developer options, or your vendor's
  app-freezer / process-limit setting).

Optional: [Shizuku](https://shizuku.rikka.app/) with `rish`, so `puland` can bring the Anland app
to the front by itself. Without it, open the Anland app by hand.

## Install

    git clone https://github.com/hajunlee213/prx-ubuntu-termux
    cd prx-ubuntu-termux
    bash setup-desktop.sh --dry-run     # see what it will do
    bash setup-desktop.sh               # do it

Add `--with-korean` for Korean input (fcitx5-hangul), CJK fonts and the `ko_KR.UTF-8` locale,
and `--with-browser` for Google Chrome in the guest.

The installer runs six steps. Each step is skipped when it is already done, so you can rerun
the script after a failure. `--only STEP` and `--from STEP` rerun a part.

| Step | What it does |
| --- | --- |
| 1 preflight | Checks Termux, aarch64, free space, the Anland app and daemon, the GPU, Shizuku |
| 2 runtime | Installs Termux build packages, then prx and proot-prx from prx-hybrid |
| 3 rootfs | Downloads Ubuntu Base 26.04 arm64 from cdimage.ubuntu.com, checks its SHA-256 against the official `SHA256SUMS`, `prx install` |
| 4 guest | Inside the guest: GNU coreutils, Anland's patched KWin and Xwayland (held), KDE Plasma, PipeWire, locales |
| 5 mesa | Adreno only: overlays the Anland Mesa build (Turnip/Freedreno for KGSL), checked by SHA-256 |
| 6 host | Installs `puland`, the prx-hybrid desktop helpers (system bus, sudo bridge, open bridge, app launchers), then runs `puland --dry-run` |

Run `bash setup-desktop.sh --help` for all options.

## Use

1. Open the Anland app.
2. In Termux: `puland`.

| Command | Effect |
| --- | --- |
| `puland` | Start Plasma in the background and show boot progress |
| `puland --stop` | Stop the session |
| `puland --restart` | Stop every running session, then start again |
| `puland --dry-run` | Check everything and print the command line; start nothing |

Settings are environment variables; see `puland --help`. The most useful ones:

- `PULAND_GPU=software` forces software rendering.
- `PULAND_LOCALE`, `PULAND_TZ` override the guest locale and time zone (default: the guest's
  `LANG`, else `en_US.UTF-8`; the Android time zone).
- `PULAND_SDCARD=/storage/XXXX-XXXX` binds an SD card into the guest.
- `PRXPLASMA_DISTRO` selects another guest container (default `ubuntu`).

Logs: `$PREFIX/tmp/puland.log`, and guest logs under `$PREFIX/tmp/anland/guest-logs/`.

## Known limits

- No systemd and no logind inside the guest (Android does not allow it). `puland` starts the
  D-Bus system bus itself; prx-hybrid's `contrib/system-bus` provides polkit and timedate1.
- `sudo` in the guest is passwordless. Do not run untrusted code in it.
- Mesa and the Anland KWin/Xwayland packages are held (`apt-mark hold`). An `apt upgrade` will
  not replace them; to update them, rerun steps 4 and 5 with a newer `--anland-release` /
  `--mesa-release`.
- Only Ubuntu 26.04 (arm64) is supported, because Anland's patched KWin is built for it.

## Credits

- [prx](https://github.com/HilmiRidho/prx) by HilmiCode, and its fork prx-hybrid.
- [anland-termux](https://github.com/lfdevs/anland-termux) and
  [mesa-for-android-container](https://github.com/lfdevs/mesa-for-android-container) by lfdevs:
  the display app, the patched KWin/Xwayland and the Mesa build this setup depends on.
- [Termux](https://termux.dev), [Ubuntu](https://ubuntu.com), [KDE Plasma](https://kde.org/plasma-desktop/).

## License and trademarks

The scripts in this repository are licensed under the Apache License 2.0 (see [LICENSE](LICENSE)).
Packages downloaded by the installer keep their own licenses.

This is an unofficial community project. It is not affiliated with or endorsed by Canonical Ltd.
or KDE e.V. Ubuntu is a trademark of Canonical Ltd. KDE and Plasma are trademarks of KDE e.V.
Android is a trademark of Google LLC.
