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

- **The eMMC boots first, not the TF card.** The RK3576 looks for a
  bootloader on the eMMC before the TF card. The upgrade never touches U-Boot,
  so a broken kernel does **not** make the board fall back to a TF card. To start
  from TF you have to hold the **MASK** button at power-on. Set up and test your
  way back (step 3) before installing.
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

## 3. Prepare a way back

Do all three parts before installing a new kernel. An HDMI monitor won't help
here: the image sends its console to the serial port and has no login prompt on
HDMI, and HDMI on mainline RK3576 is still immature.

### 3a. Serial console (strongly recommended)

The board has a 3-pin debug header: **GND, TX, RX**. With a USB-serial adapter
you see every boot message from U-Boot onward, whichever device boots and
whichever kernel runs. You also get a login prompt when the network is down.

- **Adapter:** 3.3 V logic, able to run at **1500000 baud**. CP2102N and FTDI
  FT232 adapters can; many CH340 ones can't.
- **Wiring:** power the board off first. TX and RX cross over. **Leave the
  adapter's VCC / 3.3V / 5V pin unconnected**, because the board has its own
  power supply.

  | Adapter | R76S header |
  |---|---|
  | GND | GND |
  | RX | TX |
  | TX | RX |

- **On the PC:** open the port at 1500000 baud, *then* power on the board.
  PuTTY on Windows works too (Serial, COM port, speed 1500000).
  ```bash
  picocom -b 1500000 /dev/ttyUSB0
  ```
  If nothing appears, swap TX and RX, which is harmless. Garbled text means the
  speed is wrong or the adapter can't reach 1500000.
- The vendor 6.1 kernel calls this port `ttyFIQ0`; mainline calls the same pins
  `ttyS0`. The installer adds a `ttyS0` login prompt so both kernels work.

### 3b. Clone the eMMC to a TF card

You need a TF card **at least as large as the eMMC**. It will be overwritten.
Everything runs on the R76S, as root, with the TF card inserted.

1. Find the devices. `MMC` is the eMMC, `SD` is the TF card:
   ```bash
   for d in /sys/block/mmcblk?; do echo "$(basename $d) $(cat $d/device/type) $(( $(cat $d/size) / 2097152 )) GiB"; done
   ```
   The commands below use eMMC = `mmcblk0`, TF = `mmcblk1`. **Swap them if your
   output differs, because reversing them overwrites the eMMC.**
2. Install the tools:
   ```bash
   apk add pv sgdisk
   ```
3. Quiet the system so the copy is as consistent as possible:
   ```bash
   rc-service crond stop; rc-service syslog stop; sync; echo 3 > /proc/sys/vm/drop_caches
   ```
4. Copy the whole eMMC. For 32 GB this takes roughly 20–40 minutes:
   ```bash
   pv /dev/mmcblk0 | dd of=/dev/mmcblk1 bs=4M conv=fsync
   ```
5. If the card is larger than the eMMC, move the backup GPT header to the card's end:
   ```bash
   sgdisk -e /dev/mmcblk1
   ```
6. Restart the services:
   ```bash
   rc-service syslog start; rc-service crond start
   ```

The system is running during the copy, so the result is like a power cut at
that moment. The ext4 journal recovers it on first boot. The clone keeps the
eMMC's partition names, which is why `install-kernel.sh` asks for `--disk` when
both are present. The clone also holds the original 6.1 kernel, so it is a
second, independent copy of your current system.

### 3c. Test that MASK really boots the TF card

1. Mark the clone so you can tell it apart over SSH. Find its `userdata`
   partition:
   ```bash
   grep -H PARTNAME=userdata /sys/class/block/mmcblk1p*/uevent
   ```
   Mount it, using the number from that output (`p9` below):
   ```bash
   mkdir -p /mnt/tf && mount /dev/mmcblk1p9 /mnt/tf
   ```
   `userdata/root/` is the overlay upper layer, so this file appears as
   `/etc/boot-device` when the clone is running:
   ```bash
   echo "TF card clone" > /mnt/tf/root/etc/boot-device && umount /mnt/tf
   ```
2. Power off. Hold **MASK**, power on, and keep holding for a few seconds. With
   the serial console attached you can watch U-Boot report the boot device.
3. SSH in and check:
   ```bash
   cat /etc/boot-device 2>/dev/null || echo "eMMC"; grep -o 'storagemedia=[a-z]*' /proc/cmdline
   ```
   - `TF card clone`: MASK works and you have a way back.
   - `eMMC`: MASK did not take effect. **Don't install a new kernel yet.**
     Retry the button timing, or rely on the serial console (section 5), or set
     up USB MaskROM recovery first.
4. Power off, remove the card, and boot normally to confirm the eMMC is untouched.

## 4. Install

Copy the package to the board, then run as root (ideally with the serial
console attached for the first boot):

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

## 5. Roll back

**If the new kernel boots** (over SSH, or by logging in on the serial console
when the network doesn't come up):

```bash
/root/kernel-backups/install-kernel.sh --rollback
```
```bash
reboot
```

**If it doesn't boot:** the serial console shows where it stops. Hold **MASK**
and power on to start the TF clone from step 3b. Then find the eMMC (the `MMC`
entry; usually `mmcblk0`):

```bash
for d in /sys/block/mmcblk?; do echo "$(basename $d) $(cat $d/device/type)"; done
```

Find the eMMC's `userdata` partition:

```bash
grep -H PARTNAME=userdata /sys/class/block/mmcblk0p*/uevent
```

Mount it, using that partition number (`p9` below). The backups made by the
installer are inside its overlay upper layer:

```bash
mkdir -p /mnt/ud && mount /dev/mmcblk0p9 /mnt/ud
```
```bash
/mnt/ud/root/root/kernel-backups/install-kernel.sh --disk mmcblk0 --backup-dir /mnt/ud/root/root/kernel-backups --rollback
```

Unmount, power off, remove the TF card, and boot from the eMMC.

**Last resort:** flash only the backed-up `kernel.part` and `resource.part`
over USB (MaskROM mode, `rkdeveloptool`), or reflash the eMMC with the
`-eflasher-` image.

## 6. Later upgrades

Run the workflow again with a newer version and repeat step 4. Every install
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
