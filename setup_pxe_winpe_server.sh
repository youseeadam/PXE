#!/usr/bin/env bash
#
# setup_pxe_winpe_server.sh
#
# Rebuilds the Ubuntu-side of a UEFI Secure-Boot PXE chain that boots
# Windows clients into a custom WinPE ("FS Boot") image, WITHOUT touching
# the existing Windows DHCP/DNS server (Ubuntu runs ProxyDHCP only).
#
# Boot chain:
#   1. UEFI client PXE-boots -> Windows DHCP assigns the IP as normal.
#   2. dnsmasq (this box) answers in parallel as ProxyDHCP, tags UEFI x86_64
#      clients (client-arch 7/9), hands out a SIGNED shim over TFTP.
#   3. shim loads ipxe.efi (must sit next to it in the same TFTP dir).
#   4. iPXE re-DHCPs; dnsmasq recognizes the "iPXE" user-class and redirects
#      it to fetch boot.ipxe over HTTP (nginx) instead of TFTP.
#   5. boot.ipxe runs wimboot, which pulls a hand-built ramdisk BCD, boot.sdi,
#      fonts, and boot.wim over HTTP.
#   6. wimboot auto-extracts bootmgfw.efi FROM INSIDE boot.wim (do NOT supply
#      it manually -- see "HARD-WON GOTCHAS" below) and hands off to it.
#      Windows Boot Manager reads boot.wim as a ramdisk per the BCD.
#
# ---------------------------------------------------------------------------
# HARD-WON GOTCHAS (read before re-diagnosing a failure from scratch)
# ---------------------------------------------------------------------------
# - Root cause of a long Secure-Boot hang/error saga: manually serving
#   bootmgfw.efi as an initrd line. shim does its OWN signature verification
#   (unlike iPXE, which just asks firmware) and a manually-supplied
#   bootmgfw.efi conflicts with that, producing either a silent hang
#   (Secure Boot on) or EFI_UNSUPPORTED 0x8000000000000003 + iPXE's generic
#   "could not start image" 0x7f048281 (Secure Boot off). FIX: never pass
#   bootmgfw.efi as an initrd -- let wimboot auto-extract it from boot.wim.
# - This particular boot.wim's OWN embedded BCD is not usable for ramdisk
#   boot as-is (proved by testing wimboot's fully-minimal script with no
#   BCD supplied at all -> real Windows Boot Manager screen, but
#   0xc000000f "BCD missing or contains errors"). FIX: still manually
#   supply a hand-built ramdisk-syntax BCD (see build-winpe-bcd.cmd) with
#   the `rawbcd` kernel flag so wimboot passes it through UNPATCHED instead
#   of trying to auto-patch it.
# - `rawsdi` is NOT a real/documented wimboot flag. Only `rawbcd` (skip BCD
#   auto-patch) and `rawwim` (skip injecting extra files into
#   X:\Windows\System32) are documented at https://ipxe.org/wimboot.
# - The `pause` kernel-line flag is a DEBUG aid, not a hang: it prints
#   "Press any key to continue booting..." and freezes after wimboot's own
#   setup but before handoff to Windows Boot Manager. Add it temporarily
#   when diagnosing, remove it for normal use.
# - wimboot is not in apt. Download it (or the bundled ipxeboot.tar.gz) from
#   the GitHub release assets below.
# - Use the PAIRED ipxe-shim.efi + ipxe.efi from the x86_64-sb/ folder
#   inside ipxe/ipxe's ipxeboot.tar.gz release asset -- not a generic
#   shimx64.efi alone. dhcp-boot must reference ipxe-shim.efi.
# - Raw (unsigned) ipxe.efi chainloaded directly gets rejected by Secure
#   Boot -- that's expected, it's why the shim exists.
# - systemd-resolved binds port 53 on 127.0.0.1 and fights dnsmasq even
#   with port=0 set. Full stop/disable/mask + manual /etc/resolv.conf +
#   NetworkManager dns=none is what actually worked (handled below).
# - Do NOT combine interface= with listen-address=+bind-dynamic in
#   dnsmasq.conf -- causes "Address already in use". Use interface= +
#   bind-interfaces + except-interface=lo only.
# - Confirm the real NIC name with `ip a` before trusting this script's
#   default (it assumes ens33 -- eth0 was wrong on the reference box).
# - wimboot only recognizes these fixed local initrd filenames: BCD,
#   boot.sdi, boot.wim (and bootmgfw.efi if you ever DO supply it manually --
#   don't). Anything else "transfers" fine but Windows can't find it.
# - WinPE font files are not cosmetic here -- missing them caused a full
#   hang (not just ugly text mode) on the reference hardware.
# - Linux is case-sensitive; a 404 on a file that "exists" is almost always
#   a case mismatch between boot.ipxe and the actual filename on disk.
# - If Windows DHCP scope still has options 060/066/067 set (even leftover
#   from old testing), iPXE's autoboot fallback silently ignores the
#   ProxyDHCP HTTP redirect and re-requests a plain TFTP bootx64.efi
#   instead. This is a WINDOWS-side fix (clear those options in the DHCP
#   scope) -- cannot be scripted from here.
# - bcdedit MUST run from an elevated cmd.exe, not PowerShell (PowerShell
#   mangles the {identifier} curly braces). See build-winpe-bcd.cmd.
#
# ---------------------------------------------------------------------------
# FILES YOU MUST SUPPLY FROM WINDOWS / THE ADK (cannot be scripted here)
# ---------------------------------------------------------------------------
#   sources/boot.wim
#       Your custom "FS Boot image" WinPE .wim (built with the ADK's
#       copype/DISM workflow and your own customizations already baked in).
#
#   boot.sdi
#       From the Windows ADK WinPE add-on install, typically:
#       C:\Program Files (x86)\Windows Kits\10\Assessment and Deployment Kit\
#         Windows Preinstallation Environment\amd64\en-us\boot.sdi
#       (or copy it off any WinPE/WinRE boot media's \boot\boot.sdi).
#
#   segmono_boot.ttf, segoe_slboot.ttf, segoen_slboot.ttf, wgl4_boot.ttf
#       Extract from INSIDE your boot.wim (they must match the image you're
#       booting), e.g. from an elevated Windows prompt with the ADK's DISM:
#         mkdir C:\wimmount
#         Dism /Mount-Image /ImageFile:C:\path\to\boot.wim /Index:1 /MountDir:C:\wimmount /ReadOnly
#         copy C:\wimmount\Windows\Boot\Fonts\segmono_boot.ttf  C:\pxefiles\
#         copy C:\wimmount\Windows\Boot\Fonts\segoe_slboot.ttf  C:\pxefiles\
#         copy C:\wimmount\Windows\Boot\Fonts\segoen_slboot.ttf C:\pxefiles\
#         copy C:\wimmount\Windows\Boot\Fonts\wgl4_boot.ttf     C:\pxefiles\
#         Dism /Unmount-Image /MountDir:C:\wimmount /Discard
#
#   BCD
#       Hand-built with ramdisk device syntax via bcdedit on an elevated
#       cmd.exe -- see the companion script build-winpe-bcd.cmd. A BCD
#       copied from a real disk-based Windows install causes 0xc00000bb.
#       This is the file `rawbcd` tells wimboot to pass through unpatched.
#
#   Manual Windows DHCP step (on the Windows DHCP server, not this box):
#       Clear/verify scope options 060 (Class ID), 066 (Boot Server Host
#       Name), and 067 (Bootfile Name) are NOT set -- leftover values break
#       the ProxyDHCP handoff (see gotcha above).
#
# ---------------------------------------------------------------------------
# USAGE
# ---------------------------------------------------------------------------
#   1. Edit the CONFIG section below (IP, NIC, domain) to match your box.
#   2. Review this script before running -- it disables systemd-resolved
#      and rewrites /etc/resolv.conf, NetworkManager.conf, and dnsmasq.conf.
#      Safe to re-run (idempotent) once already configured this way.
#   3. sudo ./setup_pxe_winpe_server.sh
#   4. Copy the ADK-sourced files above into /var/www/html per the layout
#      printed at the end of this script, then set permissions (also done
#      automatically for anything already present at run time).
#
set -euo pipefail

# ============================== CONFIG ======================================
SERVER_IP="192.0.2.10"             # this Ubuntu box's IP
NAME_SERVER_IP="192.0.2.53"        # actual DNS server (Windows) -- NOT this box; dnsmasq here runs with port=0 (no DNS)
NIC="ens33"                        # verify with `ip a` -- do not assume eth0
DNS_SEARCH_DOMAIN="example.com"
TFTP_ROOT="/srv/tftp"
HTTP_ROOT="/var/www/html"
IPXE_RELEASE_URL="https://github.com/ipxe/ipxe/releases/latest/download/ipxeboot.tar.gz"
WIMBOOT_URL="https://github.com/ipxe/wimboot/releases/latest/download/wimboot"
# =============================================================================

if [[ $EUID -ne 0 ]]; then
  echo "Run as root (sudo)." >&2
  exit 1
fi

echo "==> Verifying NIC '$NIC' exists"
if ! ip a show "$NIC" >/dev/null 2>&1; then
  echo "ERROR: interface '$NIC' not found. Run 'ip a' and fix the NIC var at the top of this script." >&2
  exit 1
fi

echo "==> Installing packages (dnsmasq, nginx)"
apt-get update -qq
apt-get install -y dnsmasq nginx curl tar >/dev/null

echo "==> Disabling systemd-resolved (conflicts with dnsmasq on port 53)"
systemctl stop systemd-resolved 2>/dev/null || true
systemctl disable systemd-resolved 2>/dev/null || true
systemctl mask systemd-resolved 2>/dev/null || true

echo "==> Writing static /etc/resolv.conf (includes search domain for short hostnames)"
chattr -i /etc/resolv.conf 2>/dev/null || true   # clear immutable flag from a prior run before rm/rewrite
rm -f /etc/resolv.conf
cat > /etc/resolv.conf <<EOF
search ${DNS_SEARCH_DOMAIN}
nameserver ${NAME_SERVER_IP}
EOF
chattr +i /etc/resolv.conf 2>/dev/null || true   # optional: prevent NetworkManager from rewriting it

echo "==> Telling NetworkManager to stop managing DNS"
mkdir -p /etc/NetworkManager/conf.d
cat > /etc/NetworkManager/conf.d/no-dns.conf <<'EOF'
[main]
dns=none
EOF
systemctl restart NetworkManager 2>/dev/null || true

echo "==> Writing /etc/dnsmasq.conf (ProxyDHCP only -- Windows keeps DHCP/DNS)"
cp -n /etc/dnsmasq.conf /etc/dnsmasq.conf.bak.orig 2>/dev/null || true
cat > /etc/dnsmasq.conf <<EOF
# Managed by setup_pxe_winpe_server.sh -- do not edit dhcp-range/interface
# lines by hand without re-reading the header comments in that script.
port=0
log-dhcp

interface=${NIC}
bind-interfaces
except-interface=lo

# ProxyDHCP: layer PXE info on top of Windows DHCP's leases, do not hand out IPs.
dhcp-range=${SERVER_IP%.*}.0,proxy

enable-tftp
tftp-root=${TFTP_ROOT}

# Tag UEFI x86_64 clients (option 93 client-arch: 7 = EFI x86-64, 9 = EFI x86-64 w/ HTTP)
dhcp-match=set:efi-x86_64,option:client-arch,7
dhcp-match=set:efi-x86_64,option:client-arch,9
# Fallback: some virtual NICs (e.g. VMware's PXE-e1000 vNIC) never send option 93 at
# all, only the option 60 vendor-class string with the arch embedded as text -- match
# on that too so those VMs still get tagged.
dhcp-match=set:efi-x86_64,60,"PXEClient:Arch:00007"
dhcp-match=set:efi-x86_64,60,"PXEClient:Arch:00009"

# First stage: hand the signed shim over TFTP to UEFI clients
dhcp-boot=tag:efi-x86_64,ipxe-shim.efi

# dnsmasq 2.90+ needs an explicit pxe-service to actually reply to some
# clients (e.g. VMware's PXE-e1000 vNIC) -- dhcp-boot alone is silently
# dropped for them. Scoped to tag:!ipxe so it doesn't also fire on iPXE's
# second-stage re-DHCP (that caused an infinite shim<->ipxe re-DHCP loop).
pxe-service=tag:!ipxe,7,"Network Boot",ipxe-shim.efi
pxe-service=tag:!ipxe,9,"Network Boot",ipxe-shim.efi

# Second stage: once the client identifies as iPXE (after shim->ipxe.efi
# re-DHCPs), redirect it to the HTTP boot script instead of TFTP.
dhcp-userclass=set:ipxe,iPXE
dhcp-boot=tag:ipxe,http://${SERVER_IP}/boot.ipxe
EOF

echo "==> Fetching signed shim + snponly.efi (paired, from x86_64-sb/)"
# NOTE: we deliberately serve the "snponly" build variant here (as
# TFTP_ROOT/ipxe.efi), not the full "ipxe.efi" from the same archive. The
# full build bundles native USB drivers so it can drive USB NICs directly;
# loading those hands USB host-controller ownership away from firmware --
# which also kills USB keyboard input under EFI on some hardware (confirmed
# on ASUS NUC 15 Pro: keyboard worked fine in BIOS, went dead the instant
# iPXE loaded). This is a known upstream iPXE behavior on AMI/Insyde-derived
# UEFI firmware, not specific to this environment. snponly has no native NIC
# drivers at all -- it does all networking through the UEFI firmware's own
# Simple Network Protocol -- so it never touches USB and keyboard input
# keeps working. It is signed identically to ipxe.efi (ipxe-shim.efi and
# snponly-shim.efi are both just symlinks to the same shimx64.efi), so this
# is a drop-in swap with no Secure Boot impact. Only revisit this if a
# client PXE-boots via a USB-attached NIC/dock, which snponly cannot drive.
mkdir -p "${TFTP_ROOT}"
TMP_DIR="$(mktemp -d)"
curl -fsSL "${IPXE_RELEASE_URL}" -o "${TMP_DIR}/ipxeboot.tar.gz"
tar -xzf "${TMP_DIR}/ipxeboot.tar.gz" -C "${TMP_DIR}"
cp "${TMP_DIR}/ipxeboot/x86_64-sb/snponly.efi" "${TFTP_ROOT}/ipxe.efi"
cp "${TMP_DIR}/ipxeboot/x86_64-sb/ipxe-shim.efi" "${TFTP_ROOT}/ipxe-shim.efi" 2>/dev/null || \
  echo "WARNING: expected file x86_64-sb/ipxe-shim.efi not found in this release -- inspect ${TMP_DIR}/ipxeboot/x86_64-sb/ and copy the shim to ${TFTP_ROOT}/ipxe-shim.efi manually (ipxe-shim.efi and snponly-shim.efi are identical symlinks to shimx64.efi, so either works)."
rm -rf "${TMP_DIR}"

echo "==> Fetching wimboot"
mkdir -p "${HTTP_ROOT}/sources"
curl -fsSL "${WIMBOOT_URL}" -o "${HTTP_ROOT}/wimboot"

echo "==> Writing boot.ipxe (menu: WinPE / Ubuntu Server install / shell)"
# The "ubuntu" entry chains to Ubuntu's OWN signed shim+grub (set up by the
# companion setup_ubuntu_netboot.sh script), not a directly-loaded vmlinuz --
# same reasoning as never manually supplying bootmgfw.efi above: let the
# vendor's own signed chain do its own Secure Boot verification.
cat > "${HTTP_ROOT}/boot.ipxe" <<EOF
#!ipxe
:menu
menu iPXE Boot Menu
item winpe   Boot WinPE (FS Boot image)
item ubuntu  Install Ubuntu Server 24.04 LTS (interactive)
item shell   Drop to iPXE shell
choose --timeout 30000 --default winpe selected || goto menu
goto \${selected}

:winpe
kernel http://${SERVER_IP}/wimboot rawbcd
initrd http://${SERVER_IP}/segmono_boot.ttf   segmono_boot.ttf
initrd http://${SERVER_IP}/segoe_slboot.ttf   segoe_slboot.ttf
initrd http://${SERVER_IP}/segoen_slboot.ttf  segoen_slboot.ttf
initrd http://${SERVER_IP}/wgl4_boot.ttf      wgl4_boot.ttf
initrd http://${SERVER_IP}/BCD                BCD
initrd http://${SERVER_IP}/boot.sdi           boot.sdi
initrd http://${SERVER_IP}/sources/boot.wim   boot.wim
boot

:ubuntu
chain tftp://${SERVER_IP}/ubuntu/bootx64.efi
boot

:shell
shell
EOF

echo "==> Setting permissions (TFTP/HTTP serve as an unprivileged user)"
chown -R nobody:nogroup "${TFTP_ROOT}" "${HTTP_ROOT}"
find "${TFTP_ROOT}" "${HTTP_ROOT}" -type d -exec chmod 755 {} \;
find "${TFTP_ROOT}" "${HTTP_ROOT}" -type f -exec chmod 644 {} \;

echo "==> Enabling services"
systemctl enable --now dnsmasq
systemctl enable --now nginx
systemctl restart dnsmasq
systemctl restart nginx

cat <<EOF

==============================================================================
Ubuntu-side setup complete. STILL NEEDED before this will boot a client:

  Copy these ADK/Windows-sourced files into ${HTTP_ROOT}/ (see header
  comments in this script for exactly where each one comes from):
    ${HTTP_ROOT}/BCD                      (built via build-winpe-bcd.cmd)
    ${HTTP_ROOT}/boot.sdi                 (from Windows ADK WinPE add-on)
    ${HTTP_ROOT}/segmono_boot.ttf         (extracted from your boot.wim)
    ${HTTP_ROOT}/segoe_slboot.ttf         (extracted from your boot.wim)
    ${HTTP_ROOT}/segoen_slboot.ttf        (extracted from your boot.wim)
    ${HTTP_ROOT}/wgl4_boot.ttf            (extracted from your boot.wim)
    ${HTTP_ROOT}/sources/boot.wim         (your custom FS Boot WinPE image)

  NOTE: ${HTTP_ROOT} is chown'd to nobody:nogroup / chmod 755 above, so a
  plain 'scp' from another machine straight into ${HTTP_ROOT} will fail with
  "Permission denied" -- stage files elsewhere (e.g. your home dir) and
  move them in with sudo instead (see README.md for a
  PowerShell scp + sudo mv example).

  After copying, re-run permissions:
    sudo chown nobody:nogroup ${HTTP_ROOT}/BCD ${HTTP_ROOT}/boot.sdi ${HTTP_ROOT}/*.ttf ${HTTP_ROOT}/sources/boot.wim
    sudo chmod 644 ${HTTP_ROOT}/BCD ${HTTP_ROOT}/boot.sdi ${HTTP_ROOT}/*.ttf ${HTTP_ROOT}/sources/boot.wim

  On the WINDOWS DHCP server (manual, cannot be scripted from here):
    Verify scope options 060/066/067 are NOT set.

  On a Windows box (elevated cmd.exe, NOT PowerShell):
    Run build-winpe-bcd.cmd to produce the BCD file above.
==============================================================================
EOF
