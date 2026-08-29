#!/usr/bin/env bash
#
# cleanup_ubuntu_netboot.sh
#
# Recovery script for setup_ubuntu_netboot.sh after an interrupted run
# (e.g. the server crashed/restarted mid-script) left permission errors
# or other odd state behind. Safe to re-run; only takes corrective action
# where a real problem is actually detected, otherwise just reports.
#
# Run this BEFORE re-running setup_ubuntu_netboot.sh.
#
set -uo pipefail   # deliberately not -e -- one failed check shouldn't abort the rest

# ============================== CONFIG ======================================
TFTP_ROOT="/srv/tftp"
HTTP_ROOT="/var/www/html"
UBUNTU_TFTP_DIR="${TFTP_ROOT}/ubuntu"
UBUNTU_HTTP_DIR="${HTTP_ROOT}/ubuntu/24.04"
# Keep this in sync with ISO_URL in setup_ubuntu_netboot.sh
ISO_URL="https://releases.ubuntu.com/24.04/ubuntu-24.04.3-live-server-amd64.iso"
ISO_FILENAME="$(basename "${ISO_URL}")"
# =============================================================================

if [[ $EUID -ne 0 ]]; then
  echo "Run as root (sudo)." >&2
  exit 1
fi

echo "==> [1/5] Checking for interrupted dpkg/apt state"
dpkg --configure -a
apt-get -f install -y

echo "==> [2/5] Checking for stale loop mounts from a previous ISO mount"
STALE_LOOPS="$(losetup -a | grep -i "${ISO_FILENAME}" || true)"
if [[ -n "${STALE_LOOPS}" ]]; then
  echo "    Found stale loop device(s) tied to the ISO:"
  echo "${STALE_LOOPS}"
  echo "${STALE_LOOPS}" | cut -d: -f1 | while read -r dev; do
    MNT="$(lsblk -no MOUNTPOINT "${dev}" 2>/dev/null || true)"
    if [[ -n "${MNT}" ]]; then
      echo "    Unmounting ${MNT}"
      umount "${MNT}" || true
    fi
    echo "    Detaching ${dev}"
    losetup -d "${dev}" || true
  done
else
  echo "    None found."
fi

echo "==> [3/5] Checking for a stray mounted tmp mountpoint"
if mount | grep -E "on /tmp/tmp\.[A-Za-z0-9]+ type" ; then
  echo "    ^ found above -- unmount manually with: sudo umount <path>"
else
  echo "    None found."
fi

echo "==> [4/5] Checking the downloaded ISO size against the server"
if [[ -f "${UBUNTU_HTTP_DIR}/${ISO_FILENAME}" ]]; then
  LOCAL_SIZE="$(stat -c%s "${UBUNTU_HTTP_DIR}/${ISO_FILENAME}")"
  REMOTE_SIZE="$(curl -sI "${ISO_URL}" | grep -i '^content-length' | tr -d '\r' | awk '{print $2}')"
  echo "    Local:  ${LOCAL_SIZE} bytes"
  echo "    Remote: ${REMOTE_SIZE:-unknown} bytes"
  if [[ -n "${REMOTE_SIZE}" && "${LOCAL_SIZE}" != "${REMOTE_SIZE}" ]]; then
    echo "    MISMATCH -- ISO is likely a partial/corrupt download from the interrupted run."
    echo "    Deleting it so setup_ubuntu_netboot.sh re-downloads a clean copy."
    rm -f "${UBUNTU_HTTP_DIR}/${ISO_FILENAME}"
  else
    echo "    Sizes match (or remote size unknown) -- leaving the ISO in place."
  fi
else
  echo "    No ISO present yet -- nothing to check."
fi

echo "==> [5/5] Ownership check on the netboot trees"
for p in "${UBUNTU_TFTP_DIR}" "${HTTP_ROOT}/ubuntu" "${HTTP_ROOT}/grub" "${HTTP_ROOT}/grubx64.efi"; do
  if [[ -e "${p}" ]]; then
    echo "    ${p}:"
    ls -la "${p}" 2>/dev/null | sed 's/^/      /'
  fi
done
echo "    If any of the above are NOT owned by nobody:nogroup, re-running"
echo "    setup_ubuntu_netboot.sh as root will fix it (its final chown -R"
echo "    step covers all of these paths)."

echo
echo "=============================================================================="
echo "Cleanup checks complete. Re-run: sudo ./setup_ubuntu_netboot.sh"
echo "=============================================================================="
