# AGENTS.md

This file provides guidance to AI coding agents when working with code in this repository.

Follow the org-wide agent guidance in [WLAN-Pi/developers](https://github.com/WLAN-Pi/developers/blob/main/agents/AGENTS.md).

## What this repo is

Build scripts and configuration for cross-compiling a custom Linux kernel for WLAN Pi devices (Raspberry Pi 4/CM4 and Pi 5). The output is installable Debian packages, not a kernel source tree — the actual kernel source is cloned from `raspberrypi/linux` at build time into a `linux/` directory.

## Build commands

```bash
# Build both kernel variants (default)
./build-kernel.sh

# Build Pi 4/CM4 kernel only (v8, 4KB pages)
./build-kernel.sh v8

# Build Pi 5 kernel only (2712, 16KB pages)
./build-kernel.sh 2712

# Via environment variable (CI style)
BUILD_TARGET=v8 ./build-kernel.sh
```

`DEBIAN_RELEASE` defaults to `trixie`. Build output lands in `output/`. A `build_kernel.log` is written alongside. The `linux/` kernel source directory is cached between builds; `make mrproper` is run between the v8 and 2712 builds.

**Required tools:** `gcc-aarch64-linux-gnu`, `build-essential`, `git`, `libncurses-dev`, `flex`, `bison`, `libssl-dev`, `bc`, `libelf-dev`, `dpkg-dev`

## Architecture

Document architectural decisions that are consequential or difficult to infer from the code. Explain why they were made, what constraints they impose and when relevant, their trade-offs. Remove obsolete decisions.

### Two kernel variants, three packages

Pi 4 (BCM2711) uses 4KB pages; Pi 5 (BCM2712) uses 16KB pages — they are binary incompatible. The build produces (names use `$DEBIAN_RELEASE`, `trixie` by default):

| Package | Contents | Use case |
|---------|----------|----------|
| `wlanpi-kernel-trixie-v8` | Pi 4 kernel only | wlanpi1-lite (8GB eMMC, space-constrained) |
| `wlanpi-kernel-trixie-2712` | Pi 5 kernel only | Pi 5-only deployments |
| `wlanpi-kernel-trixie` | Both kernels | wlanpi2-full (32GB+ SD, boots either hardware) |

Plus separate `wlanpi-kernel-headers-trixie-v8` and `wlanpi-kernel-headers-trixie-2712` packages for out-of-tree module builds. They hold the tree `scripts/package/install-extmod-build` collects (the same as `make bindeb-pkg`) and own `/lib/modules/<release>/build`; the kernel packages don't ship `build` or `source`. No `/usr/include` uapi headers: those belong to `linux-libc-dev`. Each headers package depends on its own kernel package at the same version, or on the dual package from the same build (v8 headers always; 2712 headers only when the build also made the dual package, whose version is v8-based). Both declare `Replaces` on those kernel packages, which shipped `build` before.

Package version is `<kernelrelease>-<YYYYMMDDHH>` (UTC build hour, e.g. `7.3.0-v8-wlanpi-2026092714`); the dual package uses the v8 kernelrelease. The hour lets several builds ship on one day; two builds in the same hour collide and packagecloud rejects the second push.

For the unified dual package, the Raspberry Pi firmware auto-selects the correct kernel at boot based on hardware detection — no manual config needed.

### Kernel customization

Each variant starts from an upstream Raspberry Pi defconfig, then merges WLAN Pi-specific options:

- **Pi 4:** `bcm2711_defconfig` + `wlanpi_v8_defconfig` → `wlanpi-kernel8.img`, local version `-v8-wlanpi`
- **Pi 5:** `bcm2712_defconfig` + `wlanpi_2712_defconfig` → `wlanpi-kernel_2712.img`, local version `-2712-wlanpi`

The `wlanpi_*_defconfig` files in this repo are fragment configs (merged via `scripts/kconfig/merge_config.sh`), not full defconfigs. They add WiFi adapter support (Atheros, Intel, MediaTek, Realtek), Bluetooth drivers, and GPIO sysfs.

Key differences between the two configs: `CONFIG_ARM64_16K_PAGES`, `CONFIG_ARM64_VA_BITS_47`, and `CONFIG_LOCALVERSION` differ; everything else should stay in sync.

### Patches

The `patches/` directory contains patches applied to the kernel source before each build:

- `0001-MAX3421_NAK_fix_and_shutdown_crash.patch` — fixes NAK retry storm and a spinlock ordering crash in the MAX3421 USB host driver
- No `ath/ath-next` backports are carried: ath12k is stock rpi-7.3.y apart from the WLAN Pi local `ath12k-wlanpi-*` patches below. If an ath-next fix has to be carried again, keep its upstream commit SHA in the `From` line (verify provenance against `https://git.kernel.org/pub/scm/linux/kernel/git/ath/ath.git`) and compile-check `M=drivers/net/wireless/ath/ath12k`, because a clean `patch` apply does not catch missing symbols
- `ath12k-wlanpi-disable-aspm-wcn7850.patch` — WLAN Pi local patch (not from ath-next): sets `supports_aspm = false` for `wcn7850 hw2.0` so ath12k never restores PCIe ASPM L0s/L1 after firmware boot. On the BCM2711 bridge the card stops delivering events once ASPM is re-enabled (WMI credit timeouts, country 00, no scan/capture). Re-derive on every kernel bump; the hunk lives in `wifi7/hw.c` next to the WCN7850 `hw_params`
- `ath12k-wlanpi-mgmt-rx-to-monitor-without-vdev.patch` — WLAN Pi local patch (not from ath-next): `ath12k_mgmt_rx_event()` in `wmi.c` sets `RX_FLAG_SKIP_MONITOR` only while the monitor vdev is started (`ar->monitor_started`). Without it a monitor vif with no channel (profiler's `<if>profiler` in hostapd mode, Core's `wlanpiN`) receives only our own TX, so the profiler never sees an association request. Re-check on every kernel bump that WMI mgmt RX still sets the flag unconditionally
- `iwlwifi-enable-320mhz.patch` — forces `slow_pcie = false` in the Intel iwlwifi driver to enable 320 MHz EHT channels regardless of PCIe link speed
- `mac80211-wlanpi-clear-chanreq-on-iftype-change.patch`: WLAN Pi local patch, not yet upstream. `ieee80211_setup_sdata()` in `net/mac80211/iface.c` keeps `vif.bss_conf.chanreq` on a type change, so an interface that was a station or AP keeps the old channel as a monitor. Without `NO_VIRTUAL_MONITOR` the monitor channel never overwrites it, and the upstream f92e0cf19ae0 (v6.13) filter in `ieee80211_rx_monitor()` drops every frame on any other channel (mt7921u, mt7921e, mt76x2u, iwlwifi). The patch clears the chanreq in `ieee80211_setup_sdata()`. Re-check on every kernel bump and drop the patch once upstream has the same fix
- `mt7921-wlanpi-sync-sniffer-state.patch`: WLAN Pi local patch, prepared for upstream `mt76`. MT7961 firmware clears `MT_WF_RFCR_DROP_OTHER_UC`, `MT_WF_RFCR_DROP_VERSION`, and `MT_WF_RFCR1` mask `0x7fc01800` after a hardware scan only on a 0-to-1 `MCU_UNI_CMD(SNIFFER)` transition. The patch tracks `phy->monitor` under `dev->mt76.mutex`, disables sniffer mode on monitor teardown when `IEEE80211_CONF_MONITOR` clears and before hardware scans, calls `mt7921_set_sniffer()` directly from `mt7921_config()`, and restores sniffer mode plus `phy->rxfilter` after scan completion, cancellation, or start failure. Re-check on every kernel bump and drop the patch once upstream carries the fix

Patches are applied in filename order with `patch -p1 --ignore-whitespace -N`, **once on the shared source tree after checkout and before any variant is built**, so the `v8`, `2712`, and `both` targets are all patched. A failed hunk fails the build: the script counts failures and exits non-zero. Re-verify every patch by hand after a kernel version bump. GNU `patch` also drops `<file>.orig` backups whenever a hunk applies with an offset; those are harmless to the build but must not be captured into new patch files.

### Package installation

The `postinst` script in each generated package:
1. Copies kernel image(s) to `/boot/firmware/` (supports both `/boot` and `/boot/firmware` layouts)
2. Copies DTBs and overlays to `/boot/firmware/`
3. Updates `/boot/firmware/config.txt` with the appropriate `kernel=` directive

### CI

GitHub Actions (`.github/workflows/build-and-archive-kernel-package.yml`) runs on `ubuntu-24.04-arm` and triggers on pushes to `7.3-trixie` that touch `patches/`, `wlanpi_*_defconfig`, or `build-kernel*.sh`. Artifacts are uploaded per variant. Slack notifications go to the WLAN-Pi org webhook on completion.

## Updating the kernel version

When bumping to a new kernel branch (e.g., `rpi-7.4.y`):
1. Update `KERNEL_BRANCH` in `build-kernel.sh`
2. Verify `bcm2711_defconfig` and `bcm2712_defconfig` still exist in that branch
3. Re-check every patch: drop the ones now upstream and re-adapt the local ones
4. Test boot on both Pi 4 and Pi 5
