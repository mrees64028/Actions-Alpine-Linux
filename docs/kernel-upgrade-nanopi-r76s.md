# Upgrading the NanoPi R76S to a mainline kernel (no eMMC reflash)

This guide moves a NanoPi R76S running this project's Alpine image from
FriendlyELEC's vendor kernel (6.1.x) to a kernel.org stable kernel (for example
7.3.x or 6.18.x). Only two small eMMC partitions and `/lib/modules` change. Your
Alpine system, its settings and the bootloader stay as they are.

## How it works

The eMMC uses FriendlyELEC's Rockchip partition layout:

| Partition  | Size   | Contents                                     | Upgrade changes it?                 |
|------------|--------|----------------------------------------------|-------------------------------------|
| `uboot`    | 4 MiB  | vendor U-Boot                                | no                                  |
| `resource` | 16 MiB | device tree + boot logo (`resource.img`)     | **yes**                             |
| `kernel`   | 40 MiB | kernel `Image` in Rockchip format (`kernel.img`) | **yes**                         |
| `boot`     | 32 MiB | FriendlyELEC ramdisk (sets up the overlay root) | no                               |
| `rootfs`   | –      | Alpine (read-only lower layer)               | no                                  |
| `userdata` | rest   | overlay upper layer: your changes            | gets `/lib/modules/<new>` + backups |

The vendor U-Boot loads whatever is in `kernel`. From `resource` it loads the
device tree named `rk3576-nanopi5-rev02.dtb` (the R76S board ID). The package
stores the mainline R76S device tree under that name and under `rk-kernel.dtb`.
The device tree's `/chosen` node sets the console to `ttyS0`.

## 1. Get a kernel package

### Option A: GitHub Actions (recommended)

1. On GitHub, open **Actions → "Mainline kernel (rk3576 / NanoPi R76S)" → Run workflow**.
   GitHub only shows *Run workflow* for workflows on the default branch.
2. Enter a version:
   - `7.3` or `6.18` picks the newest stable release of that series.
   - `7.3.9` or `6.18.68` builds that exact tag.
3. When it finishes, download `kernel-<version>-nanopi-r76s.tar.gz` from the new
   release (`kernel-<version>-r76s`) or from the run's artifacts.

### Option B: build locally (x86_64 Ubuntu/Debian)

```bash
sudo apt-get install gcc-aarch64-linux-gnu build-essential bc bison flex libssl-dev libelf-dev device-tree-compiler kmod
```
```bash
./scripts/build-mainline-kernel.sh 7.3
```

The package is written to `out-kernel/kernel-<version>-nanopi-r76s.tar.gz`.

### Which version?

| Series | R76S support | Notes |
|--------|--------------|-------|
| **7.3.x** | device tree in-tree | newest; best RK3576 support |
| **6.18.x** (LTS) | device tree **backported** from 6.19 automatically | long-term support; less RK3576 work than 7.x |
| ≤ 6.17 | not supported | RK3576 support too incomplete |

The R76S device tree first appeared in Linux **6.19**. For 6.18 the build
script copies it in. It compiles cleanly against 6.18's `rk3576.dtsi`.

## 2. Before you start

- **Have a way back.** Keep a TF card with this project's `-sd-` image. A TF
  card boots ahead of the eMMC. A USB-serial adapter on the debug UART
  (1500000 8N1) helps a lot the first time.
- **Network ports may swap.** Both 2.5 GbE ports are RTL8125 chips on PCIe.
  Mainline drives them with the in-tree `r8169` driver, and `eth0` and `eth1`
  can come up in the other order than on the vendor kernel. If SSH doesn't
  answer after the reboot, try the other port.
- **What mainline RK3576 doesn't do (yet):** the NPU and video encode/decode
  are missing or partial. HDMI output is newer and less tested. Networking,
  eMMC, TF, USB, PCIe, LEDs, the reset button and the RTC work.
- **Out-of-tree drivers stay on 6.1.** The vendor `r8125`, `cryptodev` and
  `nft_fullcone` modules are not built for mainline. `r8169` replaces `r8125`.
  Use plain nftables `masquerade` instead of fullcone NAT.

## 3. Install

Copy the package to the board, then run as root:

```bash
tar xzf kernel-7.3.9-nanopi-r76s.tar.gz
```
```bash
cd kernel-7.3.9-nanopi-r76s
```
```bash
./install-kernel.sh --dry-run
```
```bash
./install-kernel.sh
```
```bash
reboot
```

The installer:

1. checks that the board is an RK3576 and that the package checksums match;
2. finds the `kernel` and `resource` partitions by their GPT names;
3. **backs both up** to `/root/kernel-backups/<date>-<old version>/`, with checksums;
4. unpacks `/lib/modules/<new version>` and the RTL8125 / RTL8822CS firmware.
   The 6.1 modules stay, so the old kernel still works after a rollback;
5. adds a `ttyS0` serial getty next to the existing `ttyFIQ0` one;
6. writes `kernel.img` and `resource.img`, then reads them back to verify;
7. copies itself to `/root/kernel-backups/install-kernel.sh` for rollbacks.

After the reboot:

```bash
uname -r
```
```bash
dmesg | grep -iE 'r8169|mmc0|error' | head
```

## 4. Roll back

**If the new kernel boots** (or you can SSH in):

```bash
/root/kernel-backups/install-kernel.sh --rollback
```
```bash
reboot
```

**If it doesn't boot:** start from the TF card, then mount the eMMC `userdata`
partition. Your `/root` is in the overlay upper directory, so the backups are at
`<mount>/root/root/kernel-backups`. Restore them with `--disk` pointing at the eMMC
(check with `lsblk`; the eMMC is usually `mmcblk0` when booted from TF):

```bash
mkdir -p /mnt/ud
```
```bash
mount /dev/mmcblk0p9 /mnt/ud
```
```bash
/mnt/ud/root/root/kernel-backups/install-kernel.sh --disk mmcblk0 --backup-dir /mnt/ud/root/root/kernel-backups --rollback
```

Run `cat /sys/class/block/mmcblk0p*/uevent | grep PARTNAME` to find which
partition number is `userdata`. Power off, remove the TF card, and boot.

**Last resort:** flash only the backed-up `kernel.part` and `resource.part`
over USB (MaskROM mode, `rkdeveloptool`), or reflash the eMMC with the
`-eflasher-` image.

## 5. Later upgrades

Run the workflow again with a newer version and repeat step 3. Every install
makes a new backup. To free space, delete old `/lib/modules/<version>` folders
and old backup folders.

> **Factory reset warning:** FriendlyELEC's userdata reset (a `/.init_wipedata`
> file, or `wipedata=yes` on the kernel command line) reformats `userdata`. That deletes the new modules and the backups,
> but the new kernel stays in its partition. Without its modules the system boots
> with no Wi-Fi and no netfilter modules. Reinstall the package afterwards.

## Files

| Path | Purpose |
|------|---------|
| `.github/workflows/kernel-mainline-rk3576.yml` | builds and publishes the package |
| `scripts/build-mainline-kernel.sh` | fetches, configures, builds and packages the kernel |
| `mainline/rk3576/kernel.config` | config fragment merged on top of arm64 `defconfig` |
| `mainline/rk3576/install-kernel.sh` | installer/rollback, shipped inside the package |

Package contents: `kernel.img`, `resource.img`, `modules.tar.gz`,
`rk3576-nanopi-r76s.dtb`, `config-<version>`, `install-kernel.sh`, `VERSION`,
`SHA256SUMS`.
