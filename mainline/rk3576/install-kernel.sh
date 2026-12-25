#!/bin/sh
#
# Install (or roll back) a kernel-only update on a NanoPi R76S whose eMMC was
# flashed with this project's Alpine image (FriendlyELEC vendor U-Boot layout).
#
# Writes kernel.img -> "kernel" partition, resource.img (device tree) ->
# "resource" partition, and unpacks the new modules/firmware into /lib.
# U-Boot, the ramdisk in "boot", and the old /lib/modules are not touched.
#
# Usage (as root, from the unpacked package directory):
#   ./install-kernel.sh              install this package
#   ./install-kernel.sh --dry-run    show what would be done
#   ./install-kernel.sh --list       list the backups that can be restored
#   ./install-kernel.sh --rollback   restore the newest backup
#   ./install-kernel.sh --rollback --backup NAME
#                                    restore a specific backup from --list
#   ./install-kernel.sh --disk mmcblk0 ...   pick the disk if labels are ambiguous
#                                    (always needed when booted from a TF card)
#   ./install-kernel.sh --backup-dir DIR --rollback
#                                    restore from another backup folder, e.g. the
#                                    eMMC userdata partition mounted from a TF card:
#                                    <mnt>/root/root/kernel-backups
#   ./install-kernel.sh --force ...  skip the board check
#
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
BACKUP_ROOT=/root/kernel-backups
BACKUP=
WRITING=0
DISK=
DRY=0
FORCE=0
MODE=install

while [ $# -gt 0 ]; do
	case $1 in
	--dry-run) DRY=1 ;;
	--rollback) MODE=rollback ;;
	--list) MODE=list ;;
	--backup) BACKUP=${2%/}; shift ;;
	--force) FORCE=1 ;;
	--disk) DISK=${2#/dev/}; shift ;;
	--backup-dir) BACKUP_ROOT=${2%/}; shift ;;
	-h|--help) sed -n '2,27p' "$0"; exit 0 ;;
	*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
	shift
done

say() { echo "==> $*"; }
die() {
	echo "error: $*" >&2
	if [ "$WRITING" = 1 ]; then
		echo "The boot partitions may be half written. DO NOT REBOOT. Restore them with:" >&2
		echo "  $BACKUP_ROOT/install-kernel.sh --rollback --backup $(basename "$bdir")" >&2
	fi
	exit 1
}
run() { if [ "$DRY" = 1 ]; then echo "    [dry-run] $*"; else "$@"; fi; }

[ "$(id -u)" = 0 ] || die "run as root"

if [ "$MODE" = list ]; then
	for d in "$BACKUP_ROOT"/*/; do
		[ -f "$d/kernel.part" ] || continue
		echo "$(basename "$d")   (kernel $(cat "$d/KERNEL_RELEASE"))"
	done
	exit 0
fi

# --- board check ----------------------------------------------------------------
if [ "$FORCE" = 0 ]; then
	compat=$(tr '\0' ' ' < /proc/device-tree/compatible 2>/dev/null || true)
	case "$compat" in
	*rockchip,rk3576*) ;;
	*) die "this is not an RK3576 board (compatible: ${compat:-unknown}); use --force to override" ;;
	esac
	case "$compat" in
	*nanopi-r76s*) ;;
	*) echo "warning: board does not report nanopi-r76s (compatible: $compat)" >&2 ;;
	esac
fi

# --- partition lookup by GPT name, works without udev ----------------------------------
find_part() {
	name=$1
	matches=
	for u in /sys/class/block/*/uevent; do
		grep -qx "PARTNAME=$name" "$u" 2>/dev/null || continue
		dev=$(sed -n 's/^DEVNAME=//p' "$u")
		if [ -n "$DISK" ]; then
			case "$dev" in "$DISK"p[0-9]*|"$DISK"[0-9]*) ;; *) continue ;; esac
		fi
		matches="$matches $dev"
	done
	# shellcheck disable=SC2086 # split on purpose
	set -- $matches
	[ $# -eq 1 ] || die "partition '$name' found $# times (${matches:- none}); pass --disk mmcblkN (the eMMC)"
	echo "/dev/$1"
}
part_bytes() { echo $(( $(cat "/sys/class/block/$(basename "$1")/size") * 512 )); }

KPART=$(find_part kernel)
RPART=$(find_part resource)
say "kernel partition:   $KPART ($(( $(part_bytes "$KPART") / 1048576 )) MiB)"
say "resource partition: $RPART ($(( $(part_bytes "$RPART") / 1048576 )) MiB)"

write_part() { # image device
	img=$1; dev=$2
	size=$(stat -c %s "$img")
	[ "$size" -le "$(part_bytes "$dev")" ] || die "$(basename "$img") ($size bytes) is larger than $dev"
	say "writing $(basename "$img") -> $dev"
	run dd if="$img" of="$dev" bs=1M conv=fsync 2>/dev/null || die "writing $dev failed"
	run sync
	if [ "$DRY" = 0 ]; then
		head -c "$size" "$dev" | cmp -s - "$img" || die "read-back of $dev does not match $(basename "$img")"
		say "verified $dev"
	fi
}

# --- rollback -------------------------------------------------------------------
if [ "$MODE" = rollback ]; then
	if [ -n "$BACKUP" ]; then
		last=$BACKUP_ROOT/$BACKUP
		[ -d "$last" ] || die "no backup named $BACKUP in $BACKUP_ROOT (see --list)"
	else
		last=$(ls -1d "$BACKUP_ROOT"/*/ 2>/dev/null | sort | tail -1 || true)
		[ -n "$last" ] || die "no backups in $BACKUP_ROOT"
	fi
	last=${last%/}
	say "restoring backup $last"
	[ -f "$last/kernel.part" ] && [ -f "$last/resource.part" ] || die "backup is incomplete"
	(cd "$last" && sha256sum -c SHA256SUMS >/dev/null) || die "backup checksum mismatch"
	write_part "$last/kernel.part" "$KPART"
	write_part "$last/resource.part" "$RPART"
	say "done; reboot to start $(cat "$last/KERNEL_RELEASE" 2>/dev/null || echo 'the previous kernel')"
	exit 0
fi

# --- install --------------------------------------------------------------------
[ -f "$HERE/VERSION" ] || die "run this from the unpacked kernel package"
# Read the fields instead of sourcing the file: values may contain spaces.
KERNEL_RELEASE=$(sed -n 's/^KERNEL_RELEASE=//p' "$HERE/VERSION")
KERNEL_TAG=$(sed -n 's/^KERNEL_TAG=//p' "$HERE/VERSION")
[ -n "$KERNEL_RELEASE" ] || die "VERSION has no KERNEL_RELEASE"
say "package: $KERNEL_RELEASE ($KERNEL_TAG); running: $(uname -r)"
(cd "$HERE" && sha256sum -c SHA256SUMS >/dev/null) || die "package checksum mismatch, re-download it"

# Compare the drivers in use now with what the new kernel provides.
have=$( { tar -tzf "$HERE/modules.tar.gz"; tar -xzOf "$HERE/modules.tar.gz" "modules/$KERNEL_RELEASE/modules.builtin"; } \
	| sed -n 's|.*/\([^/]*\)\.ko$|\1|p' | tr - _ | sort -u)
absent=
for m in $(cut -d' ' -f1 /proc/modules | tr - _); do
	echo "$have" | grep -qx "$m" || absent="$absent $m"
done
if [ -n "$absent" ]; then
	say "loaded now, but not in the new kernel:$absent"
	echo "    (r8125 is expected: the built-in r8169 driver replaces it. Check the others.)"
fi

# modules (unpacked) + the two partition backups
need=$(( $(stat -c %s "$HERE/modules.tar.gz") * 4 / 1024 + ($(part_bytes "$KPART") + $(part_bytes "$RPART")) / 1024 ))
avail=$(df -Pk / | awk 'NR==2 {print $4}')
[ "$avail" -gt "$need" ] || die "not enough space on / (need ~${need} KiB, have ${avail} KiB)"

stamp=$(date +%Y%m%d-%H%M%S)
bdir=$BACKUP_ROOT/$stamp-$(uname -r)
say "backing up current kernel and resource partitions to $bdir"
run mkdir -p "$bdir"
run dd if="$KPART" of="$bdir/kernel.part" bs=1M 2>/dev/null
run dd if="$RPART" of="$bdir/resource.part" bs=1M 2>/dev/null
if [ "$DRY" = 0 ]; then
	uname -r > "$bdir/KERNEL_RELEASE"
	(cd "$bdir" && sha256sum kernel.part resource.part > SHA256SUMS)
	cp "$HERE/install-kernel.sh" "$BACKUP_ROOT/install-kernel.sh"
	sync
fi

say "installing modules and firmware for $KERNEL_RELEASE"
run tar -xzf "$HERE/modules.tar.gz" -C /lib/

# Mainline has no ttyFIQ0; give the serial console a getty on ttyS0 as well.
# The ttyFIQ0 line stays so a rollback to the vendor kernel keeps working.
if ! grep -q '^ttyS0:' /etc/inittab; then
	say "adding a ttyS0 getty to /etc/inittab"
	if [ "$DRY" = 0 ]; then
		echo "ttyS0::respawn:/sbin/agetty -L 1500000 ttyS0 vt100" >> /etc/inittab
		grep -qx ttyS0 /etc/securetty 2>/dev/null || echo ttyS0 >> /etc/securetty
	fi
fi

[ "$DRY" = 1 ] || WRITING=1
write_part "$HERE/kernel.img" "$KPART"
write_part "$HERE/resource.img" "$RPART"
WRITING=0

if [ "$DRY" = 1 ]; then
	say "dry run finished, nothing was changed"
	exit 0
fi

cat << EOF

Kernel $KERNEL_RELEASE is installed. Reboot to start it:  reboot
After boot, check with:  uname -r
To go back to $(uname -r) later:  $BACKUP_ROOT/install-kernel.sh --rollback --backup $(basename "$bdir")
EOF
