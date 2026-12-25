#!/bin/bash
#
# Build a mainline (kernel.org stable) kernel for the FriendlyELEC NanoPi R76S
# (RK3576) and package it as a kernel-only update for an eMMC that was flashed
# with this project's image (FriendlyELEC vendor U-Boot partition layout).
#
# The output is meant to be written to the "kernel" and "resource" partitions
# by plat/rk3576/mainline/install-kernel.sh. U-Boot, the ramdisk in "boot" and
# the root filesystem are left alone, so no reflash is needed.
#
# Usage:
#   scripts/build-mainline-kernel.sh <version> [output-dir]
#
#   <version>   a stable tag (v7.3.9, v6.18.68) or a series (7.3, 6.18), which
#               picks the newest tag of that series.
#   output-dir  defaults to ./out-kernel
#
# Environment:
#   KERNEL_REPO   git URL with the stable tags (default: GitHub stable mirror)
#   SDFUSE_DIR    existing checkout of friendlyarm/sd-fuse_rk3576 (cloned if unset)
#   WORK_DIR      where sources are cloned/built (default: <output-dir>/work)
#   JOBS          make -j value (default: nproc)
#   CONFIG_ONLY   1 = stop after configuring (checks kernel.config quickly)
#   CROSS_COMPILE default aarch64-linux-gnu- on non-arm64 hosts
#
set -euo pipefail

TOP=$(cd "$(dirname "$0")/.." && pwd)
PLAT_DIR=${TOP}/mainline/rk3576

KERNEL_REPO=${KERNEL_REPO:-https://github.com/gregkh/linux}
SDFUSE_REPO=https://github.com/friendlyarm/sd-fuse_rk3576
SDFUSE_BRANCH=kernel-6.1.y
# First release with the board's device tree; used to backport it to older series.
DTS_SOURCE_REF=v6.19
DTS_SOURCE_URL=https://raw.githubusercontent.com/torvalds/linux/${DTS_SOURCE_REF}/arch/arm64/boot/dts/rockchip/rk3576-nanopi-r76s.dts
# Tried in order. FIRMWARE_DIR may name a local linux-firmware tree to use first.
FIRMWARE_URLS=(
	https://gitlab.com/kernel-firmware/linux-firmware/-/raw/main
	https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain
)
FIRMWARE_FILES=(
	rtl_nic/rtl8125a-3.fw
	rtl_nic/rtl8125b-2.fw
	rtl_nic/rtl8125d-1.fw
	rtw88/rtw8822c_fw.bin
	rtw88/rtw8822c_wow_fw.bin
	rtl_bt/rtl8822cs_fw.bin
	rtl_bt/rtl8822cs_config.bin
)

# Partition sizes from sd-fuse_rk3576 prebuilt/parameter.template (512-byte sectors).
KERNEL_PART_BYTES=$((0x14000 * 512))    # 40 MiB
RESOURCE_PART_BYTES=$((0x8000 * 512))   # 16 MiB

# The vendor U-Boot looks a DTB up in resource.img by board revision; the R76S
# is "rev02". rk-kernel.dtb is Rockchip U-Boot's fallback name.
VENDOR_DTB_NAMES=(rk3576-nanopi5-rev02.dtb rk-kernel.dtb)
DTB=rk3576-nanopi-r76s.dtb

# Command line passed through /chosen. The vendor U-Boot appends root=, storage
# and partition arguments to "bootargs" and uses "bootargs_ext" the same way
# the FriendlyELEC device trees do.
BOOTARGS="earlycon=uart8250,mmio32,0x2ad40000 console=ttyS0,1500000n8 coherent_pool=1m rcupdate.rcu_expedited=1 rcu_nocbs=all"
BOOTARGS_EXT="root=/dev/sda8 rw rootfstype=ext4 rootflags=discard consoleblank=0"

log() { echo "==> $*"; }
die() { echo "error: $*" >&2; exit 1; }

[ $# -ge 1 ] || die "usage: $0 <version|series> [output-dir]"
REQ=$1
OUT=$(mkdir -p "${2:-${TOP}/out-kernel}" && cd "${2:-${TOP}/out-kernel}" && pwd)
WORK_DIR=${WORK_DIR:-${OUT}/work}
JOBS=${JOBS:-$(nproc)}
mkdir -p "${WORK_DIR}"

case "$(uname -m)" in
aarch64) CROSS_COMPILE=${CROSS_COMPILE:-} ;;
*)       CROSS_COMPILE=${CROSS_COMPILE:-aarch64-linux-gnu-} ;;
esac
MAKE=(make -C "${WORK_DIR}/linux" ARCH=arm64 CROSS_COMPILE="${CROSS_COMPILE}" -j"${JOBS}")

for t in git curl fdtput fdtget depmod tar sha256sum "${CROSS_COMPILE}gcc"; do
	command -v "$t" >/dev/null || die "missing tool: $t"
done

# --- resolve version ----------------------------------------------------------
REQ=${REQ#v}
if [[ ${REQ} =~ ^[0-9]+\.[0-9]+$ ]]; then
	log "Looking up newest stable tag of ${REQ}"
	TAG=$(git ls-remote --tags --refs "${KERNEL_REPO}" "v${REQ}" "v${REQ}.*" \
		| awk -F/ '{print $3}' | sort -V | tail -1)
	[ -n "${TAG}" ] || die "no tag found for series ${REQ} in ${KERNEL_REPO}"
elif [[ ${REQ} =~ ^[0-9]+\.[0-9]+(\.[0-9]+|-rc[0-9]+)$ ]]; then
	TAG=v${REQ}
else
	die "version must look like 7.3, 7.3.9, 6.18 or 6.18.68 (got '$1')"
fi
log "Kernel tag: ${TAG}"

# --- sources --------------------------------------------------------------------
if [ ! -d "${WORK_DIR}/linux/.git" ] || [ "$(git -C "${WORK_DIR}/linux" describe --tags 2>/dev/null)" != "${TAG}" ]; then
	rm -rf "${WORK_DIR}/linux"
	log "Cloning ${KERNEL_REPO} at ${TAG}"
	git clone -q --depth 1 -b "${TAG}" "${KERNEL_REPO}" "${WORK_DIR}/linux"
fi

if [ -z "${SDFUSE_DIR:-}" ]; then
	SDFUSE_DIR=${WORK_DIR}/sd-fuse
	[ -d "${SDFUSE_DIR}" ] || git clone -q --depth 1 -b "${SDFUSE_BRANCH}" "${SDFUSE_REPO}" "${SDFUSE_DIR}"
fi
case "$(uname -m)" in
aarch64) SDFUSE_BIN=${SDFUSE_DIR}/tools/aarch64 ;;
*)       SDFUSE_BIN=${SDFUSE_DIR}/tools ;;
esac
MKKRNLIMG=${SDFUSE_BIN}/mkkrnlimg
RESOURCE_TOOL=${SDFUSE_BIN}/resource_tool
[ -x "${MKKRNLIMG}" ] && [ -x "${RESOURCE_TOOL}" ] || die "mkkrnlimg/resource_tool not found in ${SDFUSE_BIN}"

# --- device tree (backport to series that predate it, e.g. 6.18) ------------------
DTS_DIR=${WORK_DIR}/linux/arch/arm64/boot/dts/rockchip
if [ ! -f "${DTS_DIR}/rk3576-nanopi-r76s.dts" ]; then
	log "${TAG} has no NanoPi R76S device tree; backporting it from ${DTS_SOURCE_REF}"
	curl -fsSL "${DTS_SOURCE_URL}" -o "${DTS_DIR}/rk3576-nanopi-r76s.dts"
	# shellcheck disable=SC2016 # literal make syntax
	echo 'dtb-$(CONFIG_ARCH_ROCKCHIP) += rk3576-nanopi-r76s.dtb' >> "${DTS_DIR}/Makefile"
	DTS_NOTE="backported from ${DTS_SOURCE_REF}"
else
	DTS_NOTE="in-tree"
fi

# --- configure ------------------------------------------------------------------
log "Configuring"
"${MAKE[@]}" -s defconfig
# Switch off every other platform: this is what keeps Image under 40 MiB.
for sym in $(grep -oP '^config \KARCH_\w+' "${WORK_DIR}/linux/arch/arm64/Kconfig.platforms"); do
	[ "${sym}" = ARCH_ROCKCHIP ] || "${WORK_DIR}/linux/scripts/config" --file "${WORK_DIR}/linux/.config" -d "${sym}"
done
(cd "${WORK_DIR}/linux" && ARCH=arm64 CROSS_COMPILE="${CROSS_COMPILE}" \
	scripts/kconfig/merge_config.sh -m .config "${PLAT_DIR}/kernel.config" >/dev/null)
"${MAKE[@]}" -s olddefconfig

# Kconfig silently drops options whose dependencies are not met. Report every one
# (built in or module), and refuse to build a kernel that can't boot or can't NAT.
missing=()
while IFS='=' read -r sym want; do
	got=$(sed -n "s/^${sym}=//p" "${WORK_DIR}/linux/.config")
	if [ -z "${got}" ] || { [ "${want}" = y ] && [ "${got}" != y ]; }; then
		missing+=("${sym} (wanted ${want}, got ${got:-n})")
	fi
done < <(grep -E '^CONFIG_[A-Za-z0-9_]+=[ym]$' "${PLAT_DIR}/kernel.config")
if [ ${#missing[@]} -gt 0 ]; then
	echo "warning: options from kernel.config that ${TAG} did not accept:" >&2
	printf '  %s\n' "${missing[@]}" >&2
	for crit in MMC_SDHCI_OF_DWCMSHC EXT4_FS OVERLAY_FS BLK_DEV_INITRD SERIAL_8250_DW CLK_RK3576 \
		R8169 PCIE_ROCKCHIP_DW_HOST NF_NAT NFT_MASQ NFT_COMPAT IP_NF_NAT NETFILTER_XT_TARGET_MASQUERADE \
		BRIDGE VLAN_8021Q PPPOE WIREGUARD; do
		for m in "${missing[@]}"; do
			[ "${m%% *}" != "CONFIG_${crit}" ] || die "CONFIG_${crit} is required"
		done
	done
fi
[ "${CONFIG_ONLY:-0}" = 0 ] || { log "CONFIG_ONLY set, stopping"; exit 0; }

# --- build ----------------------------------------------------------------------
log "Building Image, modules and ${DTB} with ${JOBS} jobs"
"${MAKE[@]}" Image modules "rockchip/${DTB}"
KVER=$("${MAKE[@]}" -s kernelrelease)
log "Kernel release: ${KVER}"

PKG=kernel-${KVER}-nanopi-r76s
STAGE=${OUT}/${PKG}
rm -rf "${STAGE}" "${OUT}/${PKG}.tar.gz"
mkdir -p "${STAGE}"

# --- kernel.img -------------------------------------------------------------------
IMAGE=${WORK_DIR}/linux/arch/arm64/boot/Image
"${MKKRNLIMG}" "${IMAGE}" "${STAGE}/kernel.img" >/dev/null
KSIZE=$(stat -c %s "${STAGE}/kernel.img")
log "kernel.img: $((KSIZE / 1024 / 1024)) MiB of $((KERNEL_PART_BYTES / 1024 / 1024)) MiB"
[ "${KSIZE}" -le "${KERNEL_PART_BYTES}" ] || die "kernel.img (${KSIZE} bytes) does not fit the kernel partition (${KERNEL_PART_BYTES} bytes); trim the config"

# --- resource.img -----------------------------------------------------------------
RES=${WORK_DIR}/resource
rm -rf "${RES}" && mkdir -p "${RES}"
cp "${DTS_DIR}/${DTB}" "${RES}/${DTB}"
fdtput -t s "${RES}/${DTB}" /chosen bootargs "${BOOTARGS}"
fdtput -t s "${RES}/${DTB}" /chosen bootargs_ext "${BOOTARGS_EXT}"
for n in "${VENDOR_DTB_NAMES[@]}"; do cp "${RES}/${DTB}" "${RES}/${n}"; done
cp "${SDFUSE_DIR}/prebuilt/boot/logo.bmp" "${SDFUSE_DIR}/prebuilt/boot/logo_kernel.bmp" "${RES}/"
(cd "${RES}" && "${RESOURCE_TOOL}" --dtbname "${VENDOR_DTB_NAMES[@]}" logo.bmp logo_kernel.bmp >/dev/null)
mv "${RES}/resource.img" "${STAGE}/resource.img"
RSIZE=$(stat -c %s "${STAGE}/resource.img")
[ "${RSIZE}" -le "${RESOURCE_PART_BYTES}" ] || die "resource.img does not fit the resource partition"
cp "${RES}/${DTB}" "${STAGE}/${DTB}"

# --- modules + firmware -----------------------------------------------------------
MODROOT=${WORK_DIR}/modroot
rm -rf "${MODROOT}" && mkdir -p "${MODROOT}"
"${MAKE[@]}" -s INSTALL_MOD_PATH="${MODROOT}" INSTALL_MOD_STRIP=1 modules_install
rm -f "${MODROOT}/lib/modules/${KVER}/build" "${MODROOT}/lib/modules/${KVER}/source"
depmod -a -b "${MODROOT}" "${KVER}"
# No "curl --retry": it obeys Retry-After, and GitLab's rate limit asks for an hour.
fetch_firmware() { # <file> <destination>
	local try url vendor=${SDFUSE_DIR}/prebuilt/firmware/files/usr/lib/firmware
	if [ -n "${FIRMWARE_DIR:-}" ] && [ -s "${FIRMWARE_DIR}/$1" ]; then
		cp "${FIRMWARE_DIR}/$1" "$2"
		return
	fi
	for try in 1 2 3; do
		for url in "${FIRMWARE_URLS[@]}"; do
			if curl -fsSL --connect-timeout 15 --max-time 60 "${url}/$1" -o "$2" && [ -s "$2" ]; then return 0; fi
		done
		[ "${try}" = 3 ] || sleep 10
	done
	[ -s "${vendor}/$1" ] || return 1
	echo "warning: using FriendlyELEC's copy of firmware $1" >&2
	cp "${vendor}/$1" "$2"
}
for f in "${FIRMWARE_FILES[@]}"; do
	mkdir -p "${MODROOT}/lib/firmware/$(dirname "${f}")"
	if ! fetch_firmware "${f}" "${MODROOT}/lib/firmware/${f}"; then
		rm -f "${MODROOT}/lib/firmware/${f}"
		case ${f} in
		rtl_nic/*) die "could not fetch Ethernet firmware ${f}" ;;
		*) echo "warning: could not fetch firmware ${f}" >&2 ;;
		esac
	fi
done
# Relative to /lib, so unpacking also works where /lib is a symlink (merged /usr).
tar -C "${MODROOT}/lib" --owner=0 --group=0 -czf "${STAGE}/modules.tar.gz" modules firmware

# --- metadata ---------------------------------------------------------------------
cp "${WORK_DIR}/linux/.config" "${STAGE}/config-${KVER}"
cp "${PLAT_DIR}/install-kernel.sh" "${STAGE}/install-kernel.sh"
chmod 755 "${STAGE}/install-kernel.sh"
cat > "${STAGE}/VERSION" << EOF
KERNEL_RELEASE=${KVER}
KERNEL_TAG=${TAG}
BOARD='FriendlyElec NanoPi R76S (rk3576)'
DTS='${DTS_NOTE}'
BUILD_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
(cd "${STAGE}" && sha256sum kernel.img resource.img modules.tar.gz "${DTB}" "config-${KVER}" install-kernel.sh VERSION > SHA256SUMS)
tar -C "${OUT}" --owner=0 --group=0 -czf "${OUT}/${PKG}.tar.gz" "${PKG}"

log "Done: ${OUT}/${PKG}.tar.gz"
echo "${OUT}/${PKG}.tar.gz" > "${OUT}/PACKAGE"
