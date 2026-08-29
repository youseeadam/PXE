#!/usr/bin/env bash
#
# setup_ubuntu_netboot.sh
#
# Companion to setup_pxe_winpe_server.sh -- adds an "Install Ubuntu Server
# 24.04 LTS" entry to the iPXE boot menu, alongside the existing WinPE path.
# Run setup_pxe_winpe_server.sh FIRST (it writes the menu-based boot.ipxe
# that chains into this).
#
# ---------------------------------------------------------------------------
# WHY THIS DOESN'T JUST LOAD vmlinuz DIRECTLY FROM iPXE
# ---------------------------------------------------------------------------
# The same lesson from the WinPE saga applies here: iPXE asks UEFI FIRMWARE
# to verify/load any EFI image it hands to directly. Firmware's Secure Boot
# database universally trusts Microsoft's signing key (that's why our own
# ipxe-shim.efi and Windows' bootmgfw.efi both load fine directly) -- but it
# generally does NOT carry Canonical's kernel-signing key. Directly loading
# Ubuntu's vmlinuz from iPXE would very likely be rejected under Secure Boot
# on real hardware.
#
# Canonical's own officially documented netboot method avoids this by using
# ALREADY Microsoft-signed shim + grub binaries pulled straight from Ubuntu's
# own signed packages (shim-signed, grub-efi-amd64-signed). Firmware trusts
# the shim (Microsoft signature), the shim/grub trust the kernel via their
# own embedded Canonical certificate -- never asking firmware to validate
# anything Canonical-signed directly. This mirrors shim -> wimboot ->
# bootmgfw.efi exactly, just with grub in wimboot's role.
#
# Reference: https://ubuntu.com/server/docs/how-to/installation/how-to-netboot-the-server-installer-on-amd64/
# The grub.cfg written below is RECONSTRUCTED from that page's documented
# kernel parameters, not a byte-for-byte copy of Canonical's file -- diff
# against the official page if grub misbehaves.
#
# ---------------------------------------------------------------------------
# WHY grubx64.efi IS REBUILT WITH grub-mkimage (not just the stock signed one)
# ---------------------------------------------------------------------------
# Confirmed in production (2026-08-27): after the signed shim loads over
# TFTP, the shim's own second-stage lookup fetches grubx64.efi over HTTP
# from the nginx DOCUMENT ROOT (http://<server>/grubx64.efi) -- NOT from the
# TFTP path bootx64.efi itself was loaded from. That HTTP handoff does not
# give stock GRUB a usable network context (no PXE Base Code protocol /
# cached DHCP lease for GRUB's own efinet driver to use), so GRUB's
# compiled-in prefix ((tftp,<server>)/grub) never resolves and it drops to
# an interactive "grub>" prompt on every single boot -- 100% reproducible,
# not a timing race. FIX: rebuild grubx64.efi with grub-mkimage, embedding
# an early config (-c) that runs insmod efinet/http/tftp, then net_bootp,
# then configfile (http,<server>)/grub/grub.cfg automatically. The rebuilt
# image is written to ${HTTP_ROOT}/grubx64.efi -- the actual location the
# shim fetches from -- alongside a copy of grub.cfg at
# ${HTTP_ROOT}/grub/grub.cfg for that embedded configfile call to find.
#
# ---------------------------------------------------------------------------
# USAGE
# ---------------------------------------------------------------------------
#   1. Check https://releases.ubuntu.com/24.04/ for the CURRENT point-release
#      ISO filename (e.g. ubuntu-24.04.3-live-server-amd64.iso) and set
#      ISO_URL below -- it is deliberately not hardcoded since point
#      releases change and an old link will silently 404.
#   2. sudo ./setup_ubuntu_netboot.sh
#   3. Reboot a UEFI test client, choose "Install Ubuntu Server 24.04 LTS"
#      from the iPXE menu, confirm it reaches the Subiquity welcome screen.
#
set -euo pipefail

# ============================== CONFIG ======================================
SERVER_IP="192.0.2.10"
TFTP_ROOT="/srv/tftp"
HTTP_ROOT="/var/www/html"
UBUNTU_TFTP_DIR="${TFTP_ROOT}/ubuntu"
UBUNTU_HTTP_DIR="${HTTP_ROOT}/ubuntu/24.04"
# Update this to the current point release -- check https://releases.ubuntu.com/24.04/
ISO_URL="https://releases.ubuntu.com/24.04/ubuntu-24.04.3-live-server-amd64.iso"
ISO_FILENAME="$(basename "${ISO_URL}")"
# =============================================================================

if [[ $EUID -ne 0 ]]; then
  echo "Run as root (sudo)." >&2
  exit 1
fi

echo "==> Creating directories"
mkdir -p "${UBUNTU_TFTP_DIR}/grub" "${UBUNTU_HTTP_DIR}"

echo "==> Downloading signed shim + grub + grub-common packages (not installing them)"
TMP_DIR="$(mktemp -d)"
pushd "${TMP_DIR}" >/dev/null
apt-get download shim-signed grub-efi-amd64-signed grub-common
mkdir -p extract
for deb in *.deb; do
  dpkg-deb -x "${deb}" extract
done

echo "==> Extracting signed shim (bootx64.efi)"
SHIM_SRC="$(find extract -iname 'shimx64.efi.signed*' | head -n1 || true)"
if [[ -z "${SHIM_SRC}" ]]; then
  echo "ERROR: could not find shimx64.efi.signed* under extract/usr/lib/shim/ -- inspect ${TMP_DIR}/extract and copy the signed shim to ${UBUNTU_TFTP_DIR}/bootx64.efi manually (filename may have changed in this Ubuntu release)." >&2
else
  cp "${SHIM_SRC}" "${UBUNTU_TFTP_DIR}/bootx64.efi"
fi

echo "==> Extracting signed grub netboot binary (grubx64.efi) -- kept for the TFTP dir/reference only"
GRUB_SRC="$(find extract -iname 'grubnetx64.efi.signed*' | head -n1 || true)"
if [[ -z "${GRUB_SRC}" ]]; then
  echo "ERROR: could not find grubnetx64.efi.signed* under extract/usr/lib/grub/x86_64-efi-signed/ -- inspect ${TMP_DIR}/extract and copy it to ${UBUNTU_TFTP_DIR}/grubx64.efi manually (filename may have changed in this Ubuntu release)." >&2
else
  cp "${GRUB_SRC}" "${UBUNTU_TFTP_DIR}/grubx64.efi"
fi

echo "==> Extracting grub menu font"
FONT_SRC="$(find extract -iname 'unicode.pf2' | head -n1 || true)"
if [[ -z "${FONT_SRC}" ]]; then
  echo "WARNING: unicode.pf2 not found -- grub menu will still work, just without a graphical font."
else
  cp "${FONT_SRC}" "${UBUNTU_TFTP_DIR}/grub/unicode.pf2"
fi
popd >/dev/null
rm -rf "${TMP_DIR}"

echo "==> Downloading Ubuntu 24.04 live-server ISO (served over HTTP for casper's url= fetch)"
if [[ -f "${UBUNTU_HTTP_DIR}/${ISO_FILENAME}" ]]; then
  echo "    ${ISO_FILENAME} already present, skipping download."
else
  curl -fSL "${ISO_URL}" -o "${UBUNTU_HTTP_DIR}/${ISO_FILENAME}"
fi

echo "==> Extracting casper vmlinuz + initrd from the ISO"
# NOTE: these MUST go under HTTP_ROOT, not TFTP_ROOT. grubx64.efi's prefix
# (below) is (http,SERVER_IP)/grub, so $root inside grub.cfg is the HTTP
# root -- the bare "/vmlinuz" and "/initrd" paths in grub.cfg resolve there,
# not against TFTP. Putting them in the TFTP dir instead produces
# "error: premature end of file /vmlinuz" (GRUB fetches a 404 over HTTP and
# then chokes trying to parse it as a kernel).
MOUNT_DIR="$(mktemp -d)"
mount -o loop,ro "${UBUNTU_HTTP_DIR}/${ISO_FILENAME}" "${MOUNT_DIR}"
cp "${MOUNT_DIR}/casper/vmlinuz" "${HTTP_ROOT}/ubuntu/vmlinuz"
cp "${MOUNT_DIR}/casper/initrd" "${HTTP_ROOT}/ubuntu/initrd"
umount "${MOUNT_DIR}"
rmdir "${MOUNT_DIR}"

echo "==> Writing grub.cfg"
cat > "${UBUNTU_TFTP_DIR}/grub/grub.cfg" <<EOF
set timeout=5

menuentry "Install Ubuntu Server 24.04 LTS" {
  linux /ubuntu/vmlinuz quiet splash root=/dev/ram0 ramdisk_size=1500000 cloud-config-url=/dev/null ip=dhcp url=http://${SERVER_IP}/ubuntu/24.04/${ISO_FILENAME}
  initrd /ubuntu/initrd
}
EOF

echo "==> Copying grub.cfg to the HTTP root too (the rebuilt grubx64.efi below loads it via HTTP)"
mkdir -p "${HTTP_ROOT}/grub"
cp "${UBUNTU_TFTP_DIR}/grub/grub.cfg" "${HTTP_ROOT}/grub/grub.cfg"

echo "==> Rebuilding grubx64.efi with grub-mkimage (embeds automatic net_bootp + configfile -- see header comment)"
apt-get install -y grub-efi-amd64-bin >/dev/null
EARLY_CFG="$(mktemp)"
cat > "${EARLY_CFG}" <<EOF
insmod efinet
insmod http
insmod tftp
insmod net
net_bootp
configfile (http,${SERVER_IP})/grub/grub.cfg
EOF
grub-mkimage -O x86_64-efi -o "${HTTP_ROOT}/grubx64.efi" -c "${EARLY_CFG}" \
  -p "(http,${SERVER_IP})/grub" \
  part_gpt part_msdos fat ext2 normal linux configfile efinet http tftp net \
  search search_fs_uuid search_fs_file gfxterm all_video test true minicmd
rm -f "${EARLY_CFG}"

echo "==> Setting permissions"
chown -R nobody:nogroup "${UBUNTU_TFTP_DIR}" "${HTTP_ROOT}/ubuntu" "${HTTP_ROOT}/grub" "${HTTP_ROOT}/grubx64.efi"
find "${UBUNTU_TFTP_DIR}" "${HTTP_ROOT}/ubuntu" "${HTTP_ROOT}/grub" -type d -exec chmod 755 {} \;
find "${UBUNTU_TFTP_DIR}" "${HTTP_ROOT}/ubuntu" "${HTTP_ROOT}/grub" -type f -exec chmod 644 {} \;
chmod 644 "${HTTP_ROOT}/grubx64.efi"

cat <<EOF

==============================================================================
Ubuntu netboot assets ready:
  ${UBUNTU_TFTP_DIR}/bootx64.efi      (Ubuntu's signed shim, fetched via TFTP)
  ${HTTP_ROOT}/grubx64.efi            (REBUILT via grub-mkimage -- this is the
                                        file the shim actually fetches, over
                                        HTTP from the server root)
  ${HTTP_ROOT}/grub/grub.cfg          (loaded by the rebuilt grubx64.efi's
                                        embedded configfile call)
  ${UBUNTU_TFTP_DIR}/grubx64.efi      (stock signed grub binary -- kept for
                                        reference only, not the live one)
  ${UBUNTU_TFTP_DIR}/grub/grub.cfg    (duplicate copy, TFTP side)
  ${UBUNTU_TFTP_DIR}/grub/unicode.pf2
  ${HTTP_ROOT}/ubuntu/vmlinuz         (HTTP, not TFTP -- must match grub's
  ${HTTP_ROOT}/ubuntu/initrd           \$root, which is (http,${SERVER_IP}))
  ${UBUNTU_HTTP_DIR}/${ISO_FILENAME}

Re-run setup_pxe_winpe_server.sh (or hand-verify) that boot.ipxe contains the
menu with an "ubuntu" entry chaining to tftp://${SERVER_IP}/ubuntu/bootx64.efi

Test: PXE-boot a UEFI client, choose "Install Ubuntu Server 24.04 LTS" from
the iPXE menu, confirm it goes straight to the Subiquity welcome screen with
Secure Boot enabled -- NOT an interactive "grub>" prompt (see header comment
above if it does).
==============================================================================
EOF
