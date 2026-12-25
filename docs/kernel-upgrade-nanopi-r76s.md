# NanoPi R76S: updating Alpine and, optionally, the kernel

Two separate upgrades. You can do the first and never do the second.

| | Part A: Alpine 3.25.1 | Part B: kernel 7.3.11 |
|---|---|---|
| What changes | the Alpine packages | two eMMC partitions and `/lib/modules` |
| Kernel afterwards | still 6.1.141 | 7.3.11 |
| Router downtime | a reboot | a bench session; use another router meanwhile |
| Open the case? | no | yes, for the serial console |
| Risk | low | moderate: **not yet booted on a real R76S** |

**Suggested approach:** do Part A when convenient. Do Part B only once another
router carries your network, so nothing depends on how it goes.

Staying on 6.1.141 is a valid choice. Its one real drawback is that it is an old
patch level (upstream 6.1 is far past .141), so later kernel security fixes are
missing, and FriendlyELEC's branch had not moved on when this was written.

**How commands are marked:** *On the PC* means your laptop or desktop. *On the
R76S* means in an SSH or serial session, as `root`. `192.168.1.1` stands for your
R76S's address everywhere; replace it with your own.

---

# Part A: update Alpine to 3.25.1, keep the kernel

This image does not use Alpine's own kernel packages. U-Boot loads the kernel
from its own eMMC partition, which `apk` never touches.

**A1. See what you have** (on the R76S):

```sh
cat /etc/alpine-release; uname -r; cat /etc/apk/repositories
```

**A2. Save your configuration to the PC** (on the PC):

```sh
ssh root@192.168.1.1 "tar czf - /etc /root" > r76s-config.tar.gz
```

In Windows PowerShell, `>` corrupts binary files. Use these two lines instead:

```sh
ssh root@192.168.1.1 "tar czf /tmp/r76s-config.tar.gz /etc /root"
scp root@192.168.1.1:/tmp/r76s-config.tar.gz .
```

This archive contains password hashes and SSH/VPN keys. Keep it private.

**A3. Point the package sources at 3.25** (skip if A1 already shows `v3.25`):

```sh
cp /etc/apk/repositories /etc/apk/repositories.old
sed -i 's#/v3\.[0-9]*/#/v3.25/#' /etc/apk/repositories
cat /etc/apk/repositories
```

**A4. Preview, then upgrade:**

```sh
apk update
apk upgrade --available --simulate
```

Read the list. If something you rely on would be *purged*, stop there. Otherwise:

```sh
apk add --upgrade apk-tools
apk upgrade --available
```

**A5. Check for config files that need a look.** Alpine keeps your version and
saves its new one beside it:

```sh
find /etc -name '*.apk-new'
```

**A6. Reboot when a short outage is fine, then verify:**

```sh
reboot
```
```sh
cat /etc/alpine-release; uname -r; rc-status --crashed
```

Expect `3.25.1` and still `6.1.141`. You can stop here.

---

# Part B: move to kernel 7.3.11

## What has and hasn't been tested

- **Tested** on an emulated board with this image, FriendlyELEC's ramdisk and the
  same partition layout: 7.3.11 boots Alpine to a working SSH login; the
  copy, install, reboot and rollback steps below work; so does the recovery from a
  cloned card in B9.
- **Not tested:** real R76S hardware. That leaves three open questions: whether
  FriendlyELEC's U-Boot starts this kernel, whether both Ethernet ports come up,
  and whether MASK boots a TF card. B4 answers the last one *before* you change
  anything.

## B1. Move routing to the other router

1. Bring up the Tomato VM as the router and confirm that internet, DHCP and
   Wi-Fi work without the R76S.
2. Leave it for a few days. The R76S stays untouched, so you can swap back.

## B2. Gather what you need

- [ ] USB-serial adapter: 3.3 V, able to run at **1500000 baud**
- [ ] TF card **at least as large as the eMMC** (it will be erased)
- [ ] An Ethernet cable from the PC straight to the R76S
- [ ] On the PC, the package from the
      [`kernel-7.3.11-r76s` release](https://github.com/mrees64028/Actions-Alpine-Linux/releases/tag/kernel-7.3.11-r76s):
      **`kernel-7.3.11-nanopi-r76s.tar.gz`**. Leave it packed. Download it fresh: the
      first uploads of 7.3.9 and 7.3.11 had a broken installer.

While the R76S still has internet, install the one extra tool you need on it:

```sh
apk add sgdisk
```

Also record how it looks today, to compare with later:

```sh
mkdir -p /root/before
ip addr > /root/before/ip-addr.txt
ip route > /root/before/ip-route.txt
cat /proc/modules > /root/before/modules.txt
rc-status > /root/before/services.txt
cat /proc/cmdline > /root/before/cmdline.txt
```

## B3. Set up the bench

**Do not plug the R76S's LAN port into your live network.** It would hand out
addresses and claim the same router IP as Tomato.

1. Run `poweroff` on the R76S and unplug its power and network cables.
2. Open the case and find the 3-pin debug header. Connect three wires:

   | Adapter | R76S |
   |---|---|
   | GND | GND |
   | RX | TX |
   | TX | RX |
   | VCC / 3.3V / 5V | **nothing** |

3. Plug the adapter into the PC and open a terminal at **1500000** baud:
   - Windows: PuTTY → *Serial* → the COM port from Device Manager → speed `1500000`.
     Under *Connection → Serial*, set flow control to *None*.
   - Linux: `picocom -b 1500000 /dev/ttyUSB0`
4. Connect the PC's Ethernet port to the R76S's **LAN** port. Turn off the PC's
   Wi-Fi, otherwise the same address may reach Tomato instead.
5. Power on. Text should scroll past and end at an `alpine login:` prompt.
   - Nothing at all: swap TX and RX.
   - Garbage: wrong speed, or the adapter can't do 1500000.

**Continue only when you can log in as `root` over serial.** From here on you can
use the board even with no network.

## B4. Make a recovery card and prove that it boots

**1. Identify the devices** (on the R76S, card inserted):

```sh
for d in /sys/block/mmcblk?; do echo "${d##*/} $(cat $d/device/type) $(( $(cat $d/size) / 2097152 )) GiB"; done
```

`MMC` is the eMMC and `SD` is the card. Below, eMMC = `mmcblk0` and card =
`mmcblk1`. **If yours are the other way round, swap the names in every command.
Reversing them erases your router.**

**2. Copy the eMMC to the card.** Expect 20-40 minutes for 32 GB with no output
until it finishes:

```sh
sync
dd if=/dev/mmcblk0 of=/dev/mmcblk1 bs=4M conv=fsync
```

**3. Repair the partition table's end marker and reload it:**

```sh
sgdisk -e /dev/mmcblk1
blockdev --rereadpt /dev/mmcblk1
```

**4. Label the copy** so you can recognize it once it runs:

```sh
mkdir -p /mnt/tf
mount /dev/mmcblk1p9 /mnt/tf
ls /mnt/tf
```

`ls` must show `root` and `work`. If not, find the right number with
`grep -l PARTNAME=userdata /sys/class/block/mmcblk1p*/uevent`. Then:

```sh
echo "TF card clone" > /mnt/tf/root/etc/boot-device
umount /mnt/tf
poweroff
```

**5. Boot from the card:** hold **MASK**, apply power, and release after about
3 seconds. Log in and ask the system where it is running from:

```sh
cat /etc/boot-device
```

- `TF card clone`: your way back works. Run `poweroff`, **remove the card**, and
  start normally.
- `No such file or directory`: it started from the eMMC. Try again, holding MASK a
  little longer. **If you can't make this work, stop here** and stay on 6.1.141.

## B5. Copy the package to the R76S

The package is on the PC and has to get into `/root` on the R76S. `scp` does this
over the same connection as SSH. Windows 10/11, macOS and Linux all include it.

**1. On the PC**, open a terminal (Windows: *PowerShell*) and go to the folder with
the download:

```sh
cd Downloads
```

**2. On the PC**, copy the file. Note the `:/root/` at the end:

```sh
scp kernel-7.3.11-nanopi-r76s.tar.gz root@192.168.1.1:/root/
```

Enter the R76S's root password. If you ever see *host key verification failed*,
run `ssh-keygen -R 192.168.1.1` on the PC and repeat; that is normal when another
router has used that address.

**3. On the R76S**, check that it arrived:

```sh
ls -lh /root/kernel-7.3.11-nanopi-r76s.tar.gz
```

*Prefer a graphical tool?* WinSCP on Windows does the same: protocol **SCP**, host
`192.168.1.1`, user `root`, then drag the file into `/root`.

## B6. Install

On the R76S, with the TF card **removed**. (With both present, the installer stops
and says that it found the partition twice.)

**1. Unpack:**

```sh
cd /root
tar xzf kernel-7.3.11-nanopi-r76s.tar.gz
cd kernel-7.3.11-nanopi-r76s
```

**2. Rehearse.** This changes nothing:

```sh
./install-kernel.sh --dry-run
```

It should find a 40 MiB `kernel` and a 16 MiB `resource` partition and end with
`dry run finished, nothing was changed`.

It may also print `loaded now, but not in the new kernel:` and some driver names.
`r8125` is expected. If you recognize another as something you use (a VPN, Wi-Fi or
firewall module), stop: the kernel has to be rebuilt with it.

**3. Install:**

```sh
./install-kernel.sh
```

This takes about a minute. It backs up both partitions, adds the new drivers next to
the old ones, writes the kernel and reads it back. Success ends with
`Kernel 7.3.11 is installed`.

> If it prints an **error**, don't reboot. Nothing takes effect until you do. If it
> says the partitions may be half written, run the restore command it shows.

## B7. First boot

1. Keep the serial terminal open and run `reboot`.
2. Wait up to two minutes for a login prompt on serial.
3. Log in there and check:

   ```sh
   uname -r
   ip addr
   rc-status --crashed
   dmesg | grep -i r8169
   ```

| What you see | What to do |
|---|---|
| `7.3.11` and both Ethernet ports | continue with B8 |
| Login works, but no network | the ports may have swapped names: try the cable in the other port |
| Login works, something else is broken | roll back: B9, first case |
| No login prompt after two minutes | save the serial text, then B9, second case |

Two harmless differences: a warning that `r8125` can't be loaded, and repeated
messages about `ttyFIQ0`, the old kernel's name for the serial port.

## B8. Check it as a router before trusting it

1. Compare with the notes from B2: `cat /root/before/ip-addr.txt` against `ip addr`.
   Match the ports by their `link/ether` addresses.

   **If `eth0` and `eth1` are swapped, swap the two cables** and label the ports.
   Get this right before connecting to your modem: otherwise the R76S would offer
   LAN addresses to your provider and expose its LAN side.
2. Check that your firewall rules loaded: `nft list ruleset`, or `iptables-save` if
   you use iptables.
3. Put it back into service at a quiet time. Test internet, DHCP, DNS, VPN and
   port forwards, and one more reboot.
4. Keep the Tomato VM ready for at least a week.

## B9. Go back to the old kernel

**The board still starts, and you can log in** (SSH or serial):

```sh
/root/kernel-backups/install-kernel.sh --list
/root/kernel-backups/install-kernel.sh --rollback
reboot
```

`--rollback` restores the newest backup. For an older one, add `--backup` and a name
from the list.

**The board doesn't start:**

1. Remove power, insert the card from B4, hold **MASK**, apply power.
2. Confirm that you are on the card: `cat /etc/boot-device` prints `TF card clone`.
3. Identify the eMMC again with the first command in B4. It is the `MMC` one.
4. Restore the old kernel onto it (here `mmcblk0`):

   ```sh
   mkdir -p /mnt/emmc
   mount /dev/mmcblk0p9 /mnt/emmc
   B=/mnt/emmc/root/root/kernel-backups
   $B/install-kernel.sh --backup-dir $B --disk mmcblk0 --rollback
   umount /mnt/emmc
   poweroff
   ```

5. Remove the card and start normally. `uname -r` shows `6.1.141` again.

**Last resort:** the card is a full copy of your router as it was in B4. You can keep
running from it with MASK, or copy it back to the eMMC with the B4 `dd` command and
the two device names exchanged. This project's releases currently have **no**
`-eflasher-` image, because a file that build downloads from FriendlyELEC is gone.

---

# Reference

## Building another version

On GitHub: **Actions → Mainline kernel (rk3576 / NanoPi R76S) → Run workflow**.
`7.3` picks the newest 7.3 release and `7.3.11` that exact one. The package appears
under *Releases*. Then repeat B5 to B8 with the new file name; every install makes
its own backup.

To build on an x86_64 Ubuntu/Debian PC:

```sh
sudo apt-get install gcc-aarch64-linux-gnu build-essential bc bison flex libssl-dev libelf-dev device-tree-compiler kmod
./scripts/build-mainline-kernel.sh 7.3
```

| Series | R76S support |
|---|---|
| 7.3 | device tree included; same version as Alpine 3.25's `linux-lts` |
| 6.18 (kernel.org LTS) | device tree copied in from 6.19; only compile-tested |
| 6.17 and older | not supported |

## How it works

| Partition | Size | Contents | Changed by the installer |
|---|---|---|---|
| `uboot` | 4 MiB | FriendlyELEC U-Boot | no |
| `resource` | 16 MiB | device tree and boot logo | **yes** |
| `kernel` | 40 MiB | kernel | **yes** |
| `boot` | 32 MiB | FriendlyELEC ramdisk | no |
| `rootfs` | varies | Alpine as flashed (read-only) | no |
| `userdata` | rest | every change you've made since | gets new modules and backups |

- U-Boot picks the device tree by board revision, so the package stores the mainline
  one as `rk3576-nanopi5-rev02.dtb`, and as the fallback `rk-kernel.dtb`.
- The serial port is `ttyFIQ0` on 6.1 and `ttyS0` on mainline: same pins. The
  installer adds a login prompt for the second.
- The Ethernet driver `r8169` is built in, because the image blocks it as a module.
- Not built for mainline: `r8125`, `cryptodev`, `nft_fullcone`. The NPU and hardware
  video are missing or incomplete.
- Resetting `userdata` (`/.init_wipedata`) also deletes the new modules and the
  backups, while the new kernel stays. Reinstall the package afterwards.

| File | Purpose |
|---|---|
| `scripts/build-mainline-kernel.sh` | builds the package |
| `mainline/rk3576/kernel.config` | kernel options |
| `mainline/rk3576/install-kernel.sh` | installer and rollback, shipped in the package |
| `.github/workflows/kernel-mainline-rk3576.yml` | builds and publishes on GitHub |
