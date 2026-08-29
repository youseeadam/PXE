# Deploy Windows or Linux via a PXE/iPXE on an Ubuntu server.

Microsoft has made some changes to WDS (basically end of life).  But I could never get WDS to deploy Linux that easily, nor could I get Linus to deploy Windows easily.  I've been trying to figure it out for a very long time.  So finally, work asked me to do more with AI, so Claude to the rescue.  This was a conversation over a couple of days I had with Claude.  It got some things right, and some things completely wrong based off bad information.  So this was truly a collaboration between Claude and I.  And this is the result. 

I know this is long, but this has all the details.  Really you just need to get through step 7, the rest of it is documenation and troubleshooting. 

*Ubuntu ProxyDHCP + iPXE + wimboot chainload of a custom WinPE image, alongside an existing Windows DHCP/DNS server. Written 2026-08-26. Updated 2026-08-27 with the Ubuntu/GRUB netboot fix. Updated 2026-08-28 with second-host dnsmasq fixes: the `pxe-service`/`tag:!ipxe` requirement on dnsmasq 2.90+, and an option-60 vendor-class fallback match for virtual NICs that never send option 93. Updated 2026-08-29 with the blank-screen-on-new-hardware BCD fix (§10f).*

> **Note:** IPs, hostnames, and the AD domain below are placeholders (`192.0.2.0/24` is the reserved TEST-NET-1 documentation range). Substitute your own values throughout.

## Contents

1. [Overview & Goal](#1-overview--goal)
2. [Environment](#2-environment)
3. [Boot Chain Architecture](#3-boot-chain-architecture)
4. [Running the Setup Scripts](#4-running-the-setup-scripts)
5. [Building the WinPE Image (boot.wim)](#5-building-the-winpe-image-bootwim)
6. [Files You Must Provide (Windows ADK / WinPE)](#6-files-you-must-provide-windows-adk--winpe)
7. [Finalizing and Deploying the WinPE Image](#7-finalizing-and-deploying-the-winpe-image)
8. [Final Working Configuration](#8-final-working-configuration)
9. [Ubuntu File & Permission Layout](#9-ubuntu-file--permission-layout)
10. [Troubleshooting Journey (chronological)](#10-troubleshooting-journey-chronological)
11. [Gotchas Reference Table](#11-gotchas-reference-table)
12. [Companion Scripts](#12-companion-scripts)
13. [Log Files & Diagnostic Tools](#13-log-files--diagnostic-tools)

## 1. Overview & Goal

Goal: PXE-boot UEFI Windows clients with Secure Boot **enabled** into a custom WinPE "FS Boot image" for imaging/deployment, without disturbing the existing Windows server's DHCP/DNS role. The Ubuntu box only supplies PXE boot-file information via **ProxyDHCP** — it never hands out IP leases.

## 2. Environment

| Item | Value |
|---|---|
| Ubuntu PXE server | `pxe-host1` |
| Ubuntu IP | `192.0.2.10` |
| NIC name | `ens33` (verify with `ip a` — never assume `eth0`) |
| Subnet | `192.0.2.0/24` |
| AD/DNS domain | `example.com` |
| DHCP/DNS authority | Existing Windows server on the same VLAN — untouched, stays authoritative |
| Ubuntu's role | `dnsmasq` in ProxyDHCP mode only (`dhcp-range=192.0.2.0,proxy`) |
| Second Ubuntu PXE box (confirmed working) | `pxe-host2` / `192.0.2.11` — same scripts/architecture, but this dnsmasq version (2.90) needed an extra `pxe-service` fix not required on the reference box above; see §10e. |

## 3. Boot Chain Architecture

```
UEFI client powers on, PXE boot
        │
        ▼
Windows DHCP server ─── assigns IP lease (unchanged, authoritative)
        │
        ▼ (in parallel)
Ubuntu dnsmasq (ProxyDHCP) ─── tags client as UEFI x86_64 (option 93 = 7 or 9)
        │  hands out ipxe-shim.efi over TFTP
        ▼
Signed shim (ipxe-shim.efi) ─── verifies + loads ipxe.efi (same TFTP dir)
        │
        ▼
iPXE ─── re-DHCPs; dnsmasq sees "iPXE" user-class, redirects via HTTP
        │  (NOT TFTP — TFTP is too slow for random-access reads)
        ▼
HTTP fetch of boot.ipxe (nginx) ─── iPXE menu: WinPE / Ubuntu Server / shell
        │
        ├── "winpe" ──────────────────────────────────────────────────────┐
        │                                                                 ▼
        │                                                            invokes wimboot
        │                                                                 │
        │                                                                 ▼
        │                                          wimboot ─── pulls over HTTP: fonts,
        │                                          hand-built ramdisk BCD (rawbcd =
        │                                          unpatched), boot.sdi, sources/boot.wim
        │                                          auto-EXTRACTS bootmgfw.efi from inside
        │                                          boot.wim (never supply it manually!)
        │                                                                 │
        │                                                                 ▼
        │                                          Windows Boot Manager (bootmgfw.efi)
        │                                          reads BCD, mounts boot.wim as ramdisk
        │                                                                 │
        │                                                                 ▼
        │                                          Custom WinPE "FS Boot image" boots
        │
        └── "ubuntu" ─── chain tftp://…/ubuntu/bootx64.efi
                                │
                                ▼
                    Ubuntu's OWN signed shim (bootx64.efi, from shim-signed
                    package — Microsoft-signed, same trust chain as our
                    own ipxe-shim.efi), loaded over TFTP
                                │
                                ▼
                    shim's own second-stage lookup fetches grubx64.efi over
                    HTTP from the nginx document root (not TFTP, not the
                    /ubuntu/ subdir) — this is a CUSTOM-REBUILT grubx64.efi
                    (grub-mkimage, see §10c) with an embedded net_bootp +
                    configfile call, since stock GRUB gets no usable network
                    context from this HTTP handoff
                                │
                                ▼
                    grub runs net_bootp, then loads grub.cfg over HTTP,
                    boots casper's vmlinuz + initrd
                                │
                                ▼
                    casper's initrd fetches the full install ISO over
                    HTTP (ip=dhcp url=http://…/ubuntu-24.04...iso),
                    loop-mounts it
                                ▼
                    Subiquity interactive installer boots
```

The "ubuntu" branch deliberately never asks iPXE to hand a Canonical-signed `vmlinuz` straight to firmware — see the callout in §10a for why that mirrors the WinPE `bootmgfw.efi` lesson.

## 4. Running the Setup Scripts

Both scripts live in this repo and are meant to be copied to the Ubuntu PXE server and run there as root. See §12 for what each one does in detail.

1. **Copy both scripts to the Ubuntu server and make them executable:**
   ```
   scp setup_pxe_winpe_server.sh setup_ubuntu_netboot.sh <user>@<server-ip>:~/
   chmod +x setup_pxe_winpe_server.sh setup_ubuntu_netboot.sh
   ```
2. **Edit `setup_pxe_winpe_server.sh`'s `CONFIG` section to match your environment** before running it — at minimum `SERVER_IP` (this Ubuntu box's IP), `NAME_SERVER_IP` (the real DNS server, not this box), `NIC` (verify with `ip a` — don't assume `eth0`), and `DNS_SEARCH_DOMAIN`.
3. **Run the base PXE/WinPE setup script — always required:**
   ```
   sudo ./setup_pxe_winpe_server.sh
   ```
   Writes `dnsmasq.conf`, downloads the signed shim/iPXE/wimboot, and writes the menu-based `boot.ipxe` in §8.
4. **If you also need to PXE-install Ubuntu Server, run the companion script:**
   ```
   sudo ./setup_ubuntu_netboot.sh
   ```
   Adds the "Install Ubuntu Server 24.04 LTS" entry to the iPXE menu (see §3 and §12).
5. **If you do NOT need the Ubuntu install option, skip `setup_ubuntu_netboot.sh` entirely** and remove the "ubuntu" entry from the iPXE menu so it isn't offered: edit `/var/www/html/boot.ipxe` and delete the `item ubuntu  Install Ubuntu Server 24.04 LTS (interactive)` line and the `:ubuntu` block below it (see §8 for the full file). Leave the `winpe`/`shell` entries untouched.

## 5. Building the WinPE Image (boot.wim)

Produces the `sources/boot.wim` referenced in §6 below. Done once per image build, on a Windows machine with the ADK installed — not on the Ubuntu PXE server.

1. **Install the Windows ADK, then the separate Windows PE add-on.** WinPE is no longer bundled inside the main ADK installer — install the ADK first, then the add-on package, matching versions.
2. **Open "Deployment and Imaging Tools Environment"** from the Start menu as Administrator. All commands below run from this environment.
3. **Create a working copy of the base image with `copype`:**
   ```
   copype amd64 C:\WinPE_amd64
   ```
   This lays down `C:\WinPE_amd64\media\sources\boot.wim` along with the rest of the bootable-media folder layout. Only `boot.wim` itself is needed for PXE — no ISO/USB is built from `media\`.
4. **Mount the image for servicing:**
   ```
   Dism /Mount-Image /ImageFile:C:\WinPE_amd64\media\sources\boot.wim /Index:1 /MountDir:C:\WinPE_amd64\mount
   ```
5. **Add any optional components** your imaging tools need, from the ADK's `WinPE_OCs` folder: I have included here the add-winpe-powershell.cmd that will add what I most commonly use in WinPE.
   ```
   Dism /Image:C:\WinPE_amd64\mount /Add-Package /PackagePath:"...\WinPE_OCs\WinPE-WMI.cab"
   Dism /Image:C:\WinPE_amd64\mount /Add-Package /PackagePath:"...\WinPE_OCs\WinPE-Scripting.cab"
   Dism /Image:C:\WinPE_amd64\mount /Add-Package /PackagePath:"...\WinPE_OCs\WinPE-NetFx.cab"
   ```
   Each optional component has a matching `en-us` language-pack `.cab` that must be added immediately after it, in the same order. `add-winpe-powershell.cmd` (§12) has the fuller command set needed to add PowerShell support specifically.
6. **Inject any drivers** the target hardware needs that aren't already in the base image — network/storage drivers matter most for a PXE-booted imaging environment:
   ```
   Dism /Image:C:\WinPE_amd64\mount /Add-Driver /Driver:C:\Drivers /Recurse
   ```
7. **Add your imaging tools and customizations** — copy scripts/binaries into the mounted image and edit `Windows\System32\startnet.cmd` to launch your deployment tool instead of dropping to a bare command prompt.

> **Architecture must match the boot chain (§2, §3): amd64 / UEFI x86_64 throughout.** Building with `copype x86` or `copype arm64` produces a `boot.wim` that silently won't boot these clients, even though nothing else in the PXE chain changes.

## 6. Files You Must Provide (Windows ADK / WinPE)

| File | Source |
|---|---|
| `sources/boot.wim` | Your custom "FS Boot image" WinPE .wim, built via the ADK's `copype`/DISM workflow with your customizations already applied. |
| `boot.sdi` | From the Windows ADK WinPE add-on install: `C:\Program Files (x86)\Windows Kits\10\Assessment and Deployment Kit\Windows Preinstallation Environment\amd64\en-us\boot.sdi` (or copied from any WinPE/WinRE media's `\boot\boot.sdi`) |
| `segmono_boot.ttf`, `segoe_slboot.ttf`, `segoen_slboot.ttf`, `wgl4_boot.ttf` | Extracted from **inside your specific boot.wim** (must match the booted image) via DISM mount:<br>`Dism /Mount-Image /ImageFile:boot.wim /Index:1 /MountDir:C:\wimmount /ReadOnly`<br>`copy C:\wimmount\Windows\Boot\Fonts\*.ttf  C:\pxefiles\`<br>`Dism /Unmount-Image /MountDir:C:\wimmount /Discard` |
| `BCD` | Copy the BCD file from: `C:\Program Files (x86)\Windows Kits\10\Assessment and Deployment Kit\Windows Preinstallation Environment\amd64\Media\Boot` — **Important**: you will need to run the script build-winpe-bcd.cmd against a copy of this BCD file.  Without doing so, your PE will not boot up. |
| Ubuntu 24.04 live-server ISO (`ubuntu-24.04.x-live-server-amd64.iso`) | Not from the ADK — download from [releases.ubuntu.com/24.04/](https://releases.ubuntu.com/24.04/). The exact point-release filename changes over time; `setup_ubuntu_netboot.sh` takes it as a configurable `ISO_URL` variable rather than hardcoding one that would go stale. |

> **Copying these files from Windows to the Ubuntu server (PowerShell):** Windows 10/11 ships an OpenSSH client, so `scp` works directly from PowerShell — no extra tools needed as long as SSH is reachable on the Ubuntu box.
>
> **Gotcha:** `setup_pxe_winpe_server.sh` locks `$HttpRoot` down to `chown nobody:nogroup` / `chmod 755` so nginx can serve it. That means an `scp` straight into `$HttpRoot` as a regular SSH user fails with `dest open "...": Permission denied` — your account has no write access to a directory owned by `nobody`. Stage the files in your home directory instead, then `sudo mv` them into place over SSH.
>
> ```powershell
> $UbuntuHost = "user@192.0.2.10"
> $HttpRoot   = "/var/www/html"
>
> # Adjust local paths to wherever you staged the ADK/DISM-extracted files
> scp C:\pxefiles\BCD               "${UbuntuHost}:~/BCD"
> scp C:\pxefiles\boot.sdi          "${UbuntuHost}:~/boot.sdi"
> scp C:\pxefiles\segmono_boot.ttf  "${UbuntuHost}:~/segmono_boot.ttf"
> scp C:\pxefiles\segoe_slboot.ttf  "${UbuntuHost}:~/segoe_slboot.ttf"
> scp C:\pxefiles\segoen_slboot.ttf "${UbuntuHost}:~/segoen_slboot.ttf"
> scp C:\pxefiles\wgl4_boot.ttf     "${UbuntuHost}:~/wgl4_boot.ttf"
> scp C:\path\to\boot.wim           "${UbuntuHost}:~/boot.wim"
> ```
>
> Then move the staged files into `$HttpRoot` with `sudo` and re-apply ownership/permissions in one SSH call (same fix-up printed at the end of `setup_pxe_winpe_server.sh`):
>
> ```powershell
> ssh $UbuntuHost "sudo mv ~/BCD ~/boot.sdi ~/segmono_boot.ttf ~/segoe_slboot.ttf ~/segoen_slboot.ttf ~/wgl4_boot.ttf ${HttpRoot}/ && sudo mv ~/boot.wim ${HttpRoot}/sources/boot.wim && sudo chown nobody:nogroup ${HttpRoot}/BCD ${HttpRoot}/boot.sdi ${HttpRoot}/*.ttf ${HttpRoot}/sources/boot.wim && sudo chmod 644 ${HttpRoot}/BCD ${HttpRoot}/boot.sdi ${HttpRoot}/*.ttf ${HttpRoot}/sources/boot.wim"
> ```
>
> If `scp`/`ssh` aren't recognized, install the OpenSSH client feature first (elevated PowerShell): `Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0`. WinSCP or `pscp.exe` are drop-in alternatives if SSH access to the Ubuntu box isn't available from PowerShell directly.

> **Manual Windows DHCP step (cannot be scripted from Ubuntu — do this on the Windows DHCP server):** remove options 060 (Class ID), 066 (Boot Server Host Name), and 067 (Bootfile Name) if they are set. Leftover values silently break the ProxyDHCP → HTTP handoff (see §10, step 2). Check both **server options** and **scope options** — either level can set these.
>
> **GUI method** (DHCP console, `dhcpmgmt.msc`):
> 1. Expand the server → **IPv4**.
> 2. Check **Server Options** first, then each relevant **Scope → Scope Options**.
> 3. Right-click **Server Options** (or **Scope Options**) → **Configure Options**.
> 4. Uncheck **060 Class ID**, **066 Boot Server Host Name**, and **067 Bootfile Name** if present, then click **OK**.
>
> **PowerShell method** (run on the DHCP server, elevated):
> ```powershell
> # List current option values so you can confirm before/after
> Get-DhcpServerv4OptionValue -OptionId 60,66,67
> Get-DhcpServerv4OptionValue -ScopeId 192.0.2.0 -OptionId 60,66,67
>
> # Remove at the server level (if set there)
> Remove-DhcpServerv4OptionValue -OptionId 60 -ErrorAction SilentlyContinue
> Remove-DhcpServerv4OptionValue -OptionId 66 -ErrorAction SilentlyContinue
> Remove-DhcpServerv4OptionValue -OptionId 67 -ErrorAction SilentlyContinue
>
> # Remove at the scope level (adjust ScopeId to match your subnet)
> Remove-DhcpServerv4OptionValue -ScopeId 192.0.2.0 -OptionId 60 -ErrorAction SilentlyContinue
> Remove-DhcpServerv4OptionValue -ScopeId 192.0.2.0 -OptionId 66 -ErrorAction SilentlyContinue
> Remove-DhcpServerv4OptionValue -ScopeId 192.0.2.0 -OptionId 67 -ErrorAction SilentlyContinue
> ```
> This is safe to run even if the options were never set — `Remove-DhcpServerv4OptionValue` on a non-existent option just returns nothing (the `-ErrorAction SilentlyContinue` suppresses the "not found" error). No client leases or other scope settings are affected.

## 7. Finalizing and Deploying the WinPE Image

1. **Commit and unmount:**
   ```
   Dism /Unmount-Image /MountDir:C:\WinPE_amd64\mount /Commit
   ```
   Use `/Discard` instead of `/Commit` to throw away a bad mount and start over. A crashed session can leave the mount stuck — recover with `Dism /Cleanup-Mountpoints`.
2. **Export the committed image to the final `boot.wim`:**
   ```
   Export-WindowsImage -DestinationImagePath E:\winpe_64\boot.wim -SourceImagePath E:\winpe_64\media\sources\boot.wim
   ```
   Then **extract the four WinPE font files from this exact `boot.wim`** using the DISM mount/copy commands in §6. Fonts must come from the same build being booted — fonts left over from a previous build or a different ADK version silently mismatch.
3. **Copy the finished `boot.wim` and its matching fonts to the Ubuntu PXE server** using the `scp` steps in §6. Repeat this rebuild → extract fonts → copy sequence for every further customization of the image — the `BCD` from §6 does not need to be regenerated unless the WIM's own boot configuration changes.

## 8. Final Working Configuration

> Examples below show `192.0.2.10` (the reference box). If configuring a second box instead, substitute its IP throughout — every script parameterizes this as `SERVER_IP` in its CONFIG section, so the same files/commands apply to any box unmodified aside from that one value.

### boot.ipxe (nginx root: `/var/www/html/boot.ipxe`) — now a menu

```
#!ipxe
:menu
menu iPXE Boot Menu
item winpe   Boot WinPE (FS Boot image)
item ubuntu  Install Ubuntu Server 24.04 LTS (interactive)
item shell   Drop to iPXE shell
choose --timeout 30000 --default winpe selected || goto menu
goto ${selected}

:winpe
kernel http://192.0.2.10/wimboot rawbcd
initrd http://192.0.2.10/segmono_boot.ttf   segmono_boot.ttf
initrd http://192.0.2.10/segoe_slboot.ttf   segoe_slboot.ttf
initrd http://192.0.2.10/segoen_slboot.ttf  segoen_slboot.ttf
initrd http://192.0.2.10/wgl4_boot.ttf      wgl4_boot.ttf
initrd http://192.0.2.10/BCD                BCD
initrd http://192.0.2.10/boot.sdi           boot.sdi
initrd http://192.0.2.10/sources/boot.wim   boot.wim
boot

:ubuntu
chain tftp://192.0.2.10/ubuntu/bootx64.efi
boot

:shell
shell
```

**Note the absence of a `bootmgfw.efi` initrd line** in the WinPE branch — this is the single most important detail in that half of the setup (see §10). Defaults to WinPE after a 30s timeout if nothing is pressed, so unattended re-imaging behavior is unchanged.

### grub.cfg (served at both `/srv/tftp/ubuntu/grub/grub.cfg` and `/var/www/html/grub/grub.cfg`)

```
set timeout=5

menuentry "Install Ubuntu Server 24.04 LTS" {
  linux /ubuntu/vmlinuz quiet splash root=/dev/ram0 ramdisk_size=1500000 cloud-config-url=/dev/null ip=dhcp url=http://192.0.2.10/ubuntu/24.04/ubuntu-24.04.x-live-server-amd64.iso
  initrd /ubuntu/initrd
}
```

> **vmlinuz/initrd must live under the HTTP root, not TFTP.** `grubx64.efi`'s prefix is `(http,192.0.2.10)/grub`, so `$root` inside this config is the HTTP root — the bare `/ubuntu/vmlinuz` path resolves to `http://192.0.2.10/ubuntu/vmlinuz`. Putting these files in `/srv/tftp/ubuntu/` instead (an earlier version of this doc/script did) produces `error: premature end of file /vmlinuz` — GRUB fetches a 404 over HTTP and then tries to parse the response as a kernel.

Reconstructed from Canonical's [official netboot documentation](https://ubuntu.com/server/docs/how-to/installation/how-to-netboot-the-server-installer-on-amd64/), not copied byte-for-byte — diff against that page if grub misbehaves. The copy at `/var/www/html/grub/grub.cfg` is the one actually loaded at boot time — see §10c.

### grubx64.efi rebuild (`grub-mkimage`) — served at `/var/www/html/grubx64.efi`

Ubuntu's stock signed `grubx64.efi` (from `grub-efi-amd64-signed`) drops to an interactive `grub>` prompt every boot in this environment — see §10c for the full diagnosis. Fix: rebuild it with an embedded early-boot script so it configures its own network and loads `grub.cfg` automatically, with no manual intervention:

```
# /tmp/earlynet.cfg (the embedded early config, via -c)
insmod efinet
insmod http
insmod tftp
insmod net
net_bootp
configfile (http,192.0.2.10)/grub/grub.cfg
```

```
grub-mkimage -O x86_64-efi -o /var/www/html/grubx64.efi -c /tmp/earlynet.cfg \
  -p '(http,192.0.2.10)/grub' \
  part_gpt part_msdos fat ext2 normal linux configfile efinet http tftp net \
  search search_fs_uuid search_fs_file gfxterm all_video test true minicmd
```

> **Back up the existing file first** (`cp grubx64.efi grubx64.efi.bak`) — this overwrites the file the shim fetches live. Requires `grub-efi-amd64-bin` installed (provides `grub-mkimage` and its x86_64-efi module directory). Automated in `setup_ubuntu_netboot.sh`.

### dnsmasq.conf (key lines)

```
port=0
interface=ens33
bind-interfaces
except-interface=lo
dhcp-range=192.0.2.0,proxy

enable-tftp
tftp-root=/srv/tftp

dhcp-match=set:efi-x86_64,option:client-arch,7
dhcp-match=set:efi-x86_64,option:client-arch,9
# Fallback for virtual NICs (e.g. VMware's PXE-e1000 vNIC) that never send
# option 93 at all, only the option 60 vendor-class string with the arch
# embedded as text -- match on that too so those VMs still get tagged.
dhcp-match=set:efi-x86_64,60,"PXEClient:Arch:00007"
dhcp-match=set:efi-x86_64,60,"PXEClient:Arch:00009"
dhcp-boot=tag:efi-x86_64,ipxe-shim.efi

pxe-service=tag:!ipxe,7,"Network Boot",ipxe-shim.efi
pxe-service=tag:!ipxe,9,"Network Boot",ipxe-shim.efi

dhcp-userclass=set:ipxe,iPXE
dhcp-boot=tag:ipxe,http://192.0.2.10/boot.ipxe
```

> **Why pxe-service is needed:** on dnsmasq 2.90+, some clients (e.g. VMware's PXE-e1000 vNIC) never get a reply from `dhcp-boot` alone — dnsmasq silently drops the packet unless a matching `pxe-service` directive is also present. It must be scoped to `tag:!ipxe`, or it also fires on iPXE's second-stage re-DHCP and causes an infinite shim↔ipxe re-DHCP loop.

## 9. Ubuntu File & Permission Layout

| Path | Contents | Owner | Perms |
|---|---|---|---|
| `/srv/tftp/` | `ipxe-shim.efi`, `ipxe.efi` | `nobody:nogroup` | dirs 755, files 644 |
| `/var/www/html/` | `boot.ipxe`, `wimboot`, `BCD`, `boot.sdi`, 4× font files | `nobody:nogroup` | dirs 755, files 644 |
| `/var/www/html/sources/` | `boot.wim` | `nobody:nogroup` | dir 755, file 644 |
| `/srv/tftp/ubuntu/` | `bootx64.efi`, `grubx64.efi` (stock, reference only), `grub/grub.cfg`, `grub/unicode.pf2` | `nobody:nogroup` | dirs 755, files 644 |
| `/var/www/html/ubuntu/` | `vmlinuz`, `initrd` (must be HTTP, not TFTP — see §10d) | `nobody:nogroup` | dir 755, files 644 |
| `/var/www/html/grubx64.efi` | REBUILT via `grub-mkimage` — the file the shim actually fetches live (see §10c) | `nobody:nogroup` | file 644 |
| `/var/www/html/grub/` | `grub.cfg` — loaded by the rebuilt `grubx64.efi`'s embedded `configfile` call | `nobody:nogroup` | dir 755, file 644 |
| `/var/www/html/ubuntu/24.04/` | `ubuntu-24.04.x-live-server-amd64.iso` | `nobody:nogroup` | dir 755, file 644 |

**Explicitly NOT present:** a manually-served `bootmgfw.efi` anywhere in `/var/www/html/` — it's auto-extracted by wimboot from inside `boot.wim`.

```
chown -R nobody:nogroup /srv/tftp /var/www/html
find /srv/tftp /var/www/html -type d -exec chmod 755 {} \;
find /srv/tftp /var/www/html -type f -exec chmod 644 {} \;
```

## 10. Troubleshooting Journey (chronological)

### 1. Networking foundation

`systemd-resolved` held port 53 and fought `dnsmasq` even with `port=0` set. Fixed by fully stopping/disabling/masking it, hand-writing `/etc/resolv.conf`, and setting `dns=none` in NetworkManager. Also found `interface=` combined with `listen-address=`+`bind-dynamic` caused dnsmasq to fail with "Address already in use" — fixed by using `interface=`+`bind-interfaces`+`except-interface=lo` only.

### 2. Windows DHCP red herring

> **Symptom:** dnsmasq logs showed `user class: iPXE` detected correctly, but the client still pulled a plain TFTP `bootx64.efi` instead of following the HTTP redirect.

> **Fix:** leftover Windows DHCP scope options 060/066/067 were overriding iPXE's boot-file choice. Cleared on the Windows DHCP server (not scriptable from Ubuntu).

### 3. Secure Boot chainload

Chainloading raw `ipxe.efi` directly was correctly rejected by Secure Boot. Fixed by using the **paired** `ipxe-shim.efi` + `ipxe.efi` from the `x86_64-sb/` folder of the `ipxeboot.tar.gz` release asset — not a generic standalone `shimx64.efi`.

### 4. BCD device syntax

> **Symptom:** `0xc00000bb` — "boot configuration data is missing".

> **Fix:** the BCD had been copied from a real disk-based Windows install. Rebuilt from scratch via `bcdedit` (elevated cmd.exe — PowerShell mangles the `{identifier}` braces) using **ramdisk device syntax**: `device`/`osdevice` = `ramdisk=[boot]\sources\boot.wim,{ramdiskoptions}`.

### 5. Font files

Missing WinPE font files caused a full hang (not just a text-mode fallback) after "loaded bootmgfw.efi as BootX64.efi" on this hardware. Extracted the 4 required fonts from inside the target `boot.wim` itself and served them as additional `initrd` lines.

### 6. The long Secure-Boot hang saga

> **Symptom:** boot silently hung right after "Loaded bootmgfw.efi as BootX64.efi" with Secure Boot enabled — no error, no further network requests. With Secure Boot briefly disabled to isolate the layer, got a real error: `Could not load bootmgfw.efi: 0x8000000000000003` (decoded as **EFI_UNSUPPORTED**) plus iPXE's generic `0x7f048281` "could not start image".

Tried `rawbcd`/`rawsdi` flag combinations and a wimboot version bump — none of it was the actual cause. (`rawsdi` turned out not to be a real documented wimboot flag at all — only `rawbcd` and `rawwim` are.)

> **Actual root cause:** `boot.ipxe` was manually supplying `bootmgfw.efi` as an `initrd`. shim performs its *own independent* signature verification (unlike iPXE, which just asks firmware to do it) — a manually-supplied `bootmgfw.efi` conflicts with that verification path. **Fix: remove the manual `bootmgfw.efi` initrd line entirely and let wimboot auto-extract it from inside `boot.wim`.** This single change turned the silent hang into real, visible progress.

### 7. New BCD error after going fully minimal

> **Symptom:** testing wimboot's fully-minimal official script (no BCD, no fonts, no `bootmgfw.efi` at all — just `kernel wimboot` + `initrd boot.wim`) produced a genuine Windows Boot Manager text screen: `0xc000000f`, "The Boot Configuration Data for your PC is missing or contains errors" at `\EFI\Microsoft\Boot\BCD`.

This was actually confirmation of progress, not a regression: it proved `bootmgfw.efi` now launched successfully under Secure Boot via auto-extraction. The remaining problem was narrower — this specific `boot.wim`'s own embedded BCD isn't valid for ramdisk boot as wimboot auto-extracts/patches it.

> **Fix:** reintroduce the hand-built ramdisk-syntax `BCD` as a manual `initrd`, combined with the `rawbcd` flag so wimboot passes it through *unpatched* — while continuing to omit the manual `bootmgfw.efi` line.

### 8. False alarm: the "pause" flag

Testing the fix above showed the trace stopping right after `Loaded bootmgfw.efi as BOOTX64.EFI` with the text `Press any key to continue booting...` — this looked like another hang, but it was actually the `pause` debug flag on the `kernel` line doing exactly what it's designed to do: freeze after wimboot's setup, before the real handoff, so the trace can be inspected. Pressing a key completed the boot successfully into WinPE.

> **Result: full success.** Removed `pause` for normal unattended use — final config is the one in §8.

### 10a. Adding a second OS choice: same Secure Boot lesson, different vendor

When adding an "Install Ubuntu Server" menu entry alongside WinPE, the same root cause from step 6 applies in reverse. Directly loading Ubuntu's `vmlinuz` from iPXE would ask **UEFI firmware** to validate a Canonical-signed kernel — but firmware's Secure Boot database universally trusts Microsoft's key (why `ipxe-shim.efi` and `bootmgfw.efi` both load fine directly), not Canonical's kernel-signing key. That would very likely fail exactly like raw `ipxe.efi` failed in step 3.

> **Fix, following Canonical's own documented method:** extract **already Microsoft-signed** shim + grub binaries straight from Ubuntu's own `shim-signed` and `grub-efi-amd64-signed` packages (not custom binaries, not raw kernel boot). iPXE chains to Ubuntu's shim (firmware trusts it via Microsoft's signature, same as our own shim) → shim loads Ubuntu's grub (trusted via grub's own embedded Canonical certificate, not firmware's db) → grub boots the kernel the same trusted way. This is structurally identical to shim → wimboot → bootmgfw.efi, just with grub playing wimboot's role.

### 10b. USB keyboard dead the instant iPXE loads

> **Symptom:** keyboard worked fine in BIOS/UEFI setup, but arrow keys/tab/enter did nothing once the iPXE menu appeared — reproduced on every affected machine (confirmed on ASUS NUC 15 Pro), all using onboard Ethernet, no USB NICs/docks involved.

Root cause: the full `ipxe.efi` build (the initial shim→ipxe.efi stage, loaded before any OS menu choice is even made) includes native USB drivers so it can drive USB NICs directly. Loading those drivers makes iPXE take ownership of the USB host controller away from firmware — which is also what supplies keyboard input via USB HID under EFI. Firmware's own keyboard support never comes back once iPXE has the controller. This is documented upstream iPXE behavior on AMI/Insyde-derived UEFI firmware (which Intel NUC firmware is built on), not a bug specific to this environment.

> **Fix:** serve the `snponly.efi` build variant from the same `x86_64-sb/` folder of the same signed release archive, in place of `ipxe.efi` (same destination filename on the server, so no `boot.ipxe`/dnsmasq changes needed). `snponly` has zero native NIC drivers — all networking goes through the UEFI firmware's own Simple Network Protocol — so it never touches USB and keyboard input keeps working. It's signed identically to `ipxe.efi` (`ipxe-shim.efi` and `snponly-shim.efi` are both just symlinks to the same `shimx64.efi`), so Secure Boot is unaffected. Only tradeoff: won't work if a client PXE-boots via a USB-attached NIC/dock instead of onboard Ethernet.

### 10c. Ubuntu path always drops to interactive `grub>` prompt

> **Symptom:** the "ubuntu" menu entry got through the signed shim fine (`tftp://…/ubuntu/bootx64.efi … ok`, then `Fetching Netboot Image http://192.0.2.10/grubx64.efi`), but instead of a menu or the Subiquity installer, it landed on an interactive `grub>` prompt — every single boot, confirmed across multiple reboots (not a one-off DHCP/ProxyDHCP timing race).

**Diagnosis, at the `grub>` prompt:**
```
grub> echo $prefix
(tftp,192.0.2.10)/grub
grub> ls
(memdisk) (hd0) (cd0)                    # no (tftp)/(pxe)/(http) net device at all
grub> insmod efinet
grub> net_bootp
error: timeout: could not resolve hardware address    # GRUB's own net stack was never initialized
grub> net_bootp                          # retried after insmod — succeeded, GRUB got its own IP
grub> cat (http,192.0.2.10)/grub/grub.cfg
...                                       # confirmed reachable/valid once networked
grub> configfile (http,192.0.2.10)/grub/grub.cfg
                                          # booted successfully
```

**Root cause (two compounding issues):**
1. GRUB's compiled-in `$prefix` is `(tftp,192.0.2.10)/grub`, but shim's HTTP fetch of `grubx64.efi` hands GRUB no usable network context (no PXE Base Code protocol / cached DHCP lease for GRUB's own `efinet` driver) — unlike a pure TFTP-only netboot chain, where this is normally automatic.
2. The on-disk `grub.cfg` was one directory level off from that prefix anyway: it lived at `/srv/tftp/ubuntu/grub/grub.cfg`, not the top-level `/srv/tftp/grub/grub.cfg` the prefix expects. A matching copy did already exist at `/var/www/html/grub/grub.cfg` on the HTTP side.

> **Fix:** rebuild `grubx64.efi` with `grub-mkimage`, embedding an early config that runs `net_bootp` and `configfile (http,192.0.2.10)/grub/grub.cfg` automatically — see §8 for the exact command. This removes the dependency on GRUB's default prefix-based auto-load, which never worked in this shim-over-HTTP chain regardless of file placement. Confirmed working after rebuilding and reflashing `/var/www/html/grubx64.efi`.

If a different netboot image (different distro/version) hits the same `grub>` prompt: re-run the `echo $prefix` → `ls` → `net_bootp` → `cat`/`configfile` sequence above first to confirm the same root cause before reusing this exact `grub-mkimage` command — the module list/paths may need to change.

### 10d. `error: premature end of file /vmlinuz`

> **Symptom:** after fixing §10c, the GRUB menu now appears and the "Install Ubuntu Server" entry is selectable, but choosing it produces `error: premature end of file /vmlinuz` followed by `error: you need to load the kernel first.` and a "Press any key to continue..." prompt — GRUB never boots the kernel.

**Root cause:** the rebuilt `grubx64.efi`'s prefix is `(http,<server>)/grub` (see §10c), so `$root` inside `grub.cfg` is the HTTP root — the bare `/vmlinuz`/`/initrd` paths resolve to `http://<server>/vmlinuz` and `http://<server>/initrd`. But `setup_ubuntu_netboot.sh` only ever copied those two files into the **TFTP** directory (`/srv/tftp/ubuntu/`) — matching where the shim/grub binaries live, but not where GRUB's own `$root` actually points once it's networked over HTTP. GRUB fetches nginx's 404 response and chokes trying to parse it as a kernel image instead of cleanly reporting "file not found."

> **Fix:** serve `vmlinuz`/`initrd` over HTTP instead of TFTP — copy them to `/var/www/html/ubuntu/` and reference them in `grub.cfg` as `/ubuntu/vmlinuz` / `/ubuntu/initrd` (see §8). This also sidesteps plain TFTP's poor throughput/reliability for a file this size, matching why the multi-GB install ISO was already served over HTTP.

**How to apply generally:** any path referenced bare (no explicit `(proto,server)` prefix) inside a `grub.cfg` loaded this way resolves against `$root`, which equals whatever device is in the `grub-mkimage -p` prefix — currently HTTP, not TFTP. Don't assume files just need to exist "somewhere on the server"; they need to exist under the same protocol/root GRUB is actually using.

### 10e. Second host hit a dnsmasq-2.90-specific ProxyDHCP issue

> **Symptom:** standing up the identical scripts/config on a second box (dnsmasq 2.90, vs. the reference box's older version) produced **zero** DHCP reply to a real `PXEClient:Arch:00007:UNDI:...` request. dnsmasq logged `available DHCP subnet` + `vendor class: PXEClient...` and then nothing — confirmed via `strace` that dnsmasq built the packet path but never called `sendto()`. Reproduced even with an unconditional (untagged) `dhcp-boot` line, ruling out a tag-matching bug.

**Root cause:** this dnsmasq version requires an explicit `pxe-service` directive before it will reply to a client whose vendor-class literally identifies as `PXEClient` — `dhcp-boot` alone sets the bootfile field but doesn't trigger dnsmasq's PXE-BINL reply path by itself on this version.

> **Fix:** add `pxe-service=<client-arch-num>,"<menu text>",<bootfile>` using the numeric client-arch (`7`/`9`) — see §8's `dnsmasq.conf`. **Critical follow-on:** `pxe-service` is handled by a different dnsmasq code path than `dhcp-boot` and bypasses normal tag-priority logic — an *untagged* `pxe-service` also matches iPXE's second-stage re-DHCP, re-offering the shim forever and creating an infinite shim↔ipxe loop even with a correct `dhcp-boot=tag:ipxe,...` line present. Scoping it to `tag:!ipxe` fixed this immediately.

The same troubleshooting pass also surfaced that some virtual NICs (e.g. VMware's PXE-e1000 vNIC) never send option 93 at all, only an option 60 vendor-class string with the arch embedded as text — an additional `dhcp-match` pair on option 60 (see §8) catches those clients too. Both fixes are baked into `setup_pxe_winpe_server.sh`; this confirms the overall architecture/scripts are portable across hosts, with only this dnsmasq-version-specific quirk to watch for.

### 10f. Blank screen on new hardware, same PXE server

> **Symptom:** a specific new client PXE-booted through the second box went to a blank screen partway through the wimboot → `bootmgfw.efi` handoff, while the exact same client booted fine via the reference box. Both boxes ran the identical scripts. `graphicsmodedisabled yes` on `{bootmgr}`/`{default}` was tried first as a GOP-driver workaround — did not help.

**Isolation method:** confirmed via `sha256sum` that `ipxe-shim.efi`, `ipxe.efi`, and `wimboot` were byte-identical on both boxes, and that `dnsmasq.conf` differences were non-causal. That left the manually-supplied per-box files (`BCD`, `boot.sdi`, `boot.wim`, fonts) as suspects — swapped one at a time from the working box onto the broken one, restoring between tests. This isolated the **`BCD`** as the culprit file. Diffing `bcdedit /store <BCD> /enum all` output between the two boxes then pinpointed the specific elements.

**Root cause (two elements):**
1. The broken box's `{default}` `path` was `\windows\system32\boot\winload.exe` — the legacy BIOS-mode loader, in the wrong subfolder — instead of `\windows\system32\winload.efi`, the UEFI loader this Secure-Boot chain requires. `bootmgfw.efi` handing off to a non-UEFI loader image fails without a clear on-screen error.
2. The broken box's `{default}` was also missing `bootuxdisabled`/`bootux`/`quietboot`, which the working BCD had set.

> **Fix:**
> ```
> bcdedit /store <BCD> /set {default} path \windows\system32\winload.efi
> bcdedit /store <BCD> /set {default} bootuxdisabled yes
> bcdedit /store <BCD> /set {default} bootux disabled
> bcdedit /store <BCD> /set {default} quietboot no
> ```
> Baked into `build-winpe-bcd.cmd` (see §12), which now patches a copype-default BCD with these plus the standard ramdisk-syntax elements (`{ramdiskoptions}`, `{bootmgr}`/`{default}` device/osdevice repointing) in one pass.

## 11. Gotchas Reference Table

| Symptom | Cause | Fix |
|---|---|---|
| dnsmasq fails to start, "Address already in use" | `systemd-resolved` on port 53, or conflicting `interface=`/`listen-address=` directives | Mask `systemd-resolved`; use `interface=`+`bind-interfaces`+`except-interface=lo` only |
| Client pulls TFTP `bootx64.efi` instead of HTTP script | Leftover Windows DHCP options 060/066/067 | Clear those scope options on the Windows DHCP server |
| Secure Boot rejects the chainload | Loading raw/unsigned `ipxe.efi` directly | Use paired `ipxe-shim.efi` + `ipxe.efi` from `x86_64-sb/` |
| `0xc00000bb` BCD missing | BCD copied from a disk-based Windows install | Rebuild with ramdisk device syntax via `bcdedit` (elevated cmd.exe) |
| Hang after "loaded bootmgfw.efi" — no text mode at all | Missing WinPE font files | Extract 4 fonts from the target `boot.wim` and serve as `initrd` |
| Silent hang (SB on) / `0x8000000000000003` + `0x7f048281` (SB off) | Manually supplying `bootmgfw.efi` conflicts with shim's own verification | Never supply `bootmgfw.efi` manually — let wimboot auto-extract it |
| `0xc000000f` BCD missing/errors, real Windows Boot Manager screen | This WIM's embedded BCD isn't valid for ramdisk boot when auto-extracted | Manually supply the hand-built ramdisk BCD + `rawbcd` flag |
| "Press any key to continue booting..." and nothing happens | The `pause` debug flag on the kernel line — not a hang | Press a key, or remove `pause` from `boot.ipxe` |
| File "transfers" but Windows can't find it | wimboot only recognizes fixed local filenames: `BCD`, `boot.sdi`, `boot.wim` (and `bootmgfw.efi` if ever manually used) | Always name `initrd` local targets exactly these |
| nginx 404 on a file that "exists" | Linux is case-sensitive; filename case mismatch | Verify with `ls` / `curl -I`, don't assume |
| `error: premature end of file /vmlinuz` | `vmlinuz`/`initrd` served from TFTP but grub's `$root` is `(http,...)` — bare paths in `grub.cfg` resolve there, so GRUB fetched a 404 instead | Serve `vmlinuz`/`initrd` from `/var/www/html/ubuntu/` (HTTP) and reference as `/ubuntu/vmlinuz`/`/ubuntu/initrd` in `grub.cfg` |
| Ubuntu install path risks Secure Boot rejection | Directly loading a Canonical-signed `vmlinuz` from iPXE asks firmware to validate a signature it doesn't trust | Chain to Ubuntu's own Microsoft-signed shim + grub (from `shim-signed`/`grub-efi-amd64-signed`) instead of booting the kernel directly |
| Keyboard dead once iPXE loads (worked fine in BIOS) | Full `ipxe.efi` build's native USB drivers take USB host-controller ownership away from firmware | Serve `snponly.efi` from the same release archive instead (same shim, no other config changes) — unless the client PXE-boots via a USB NIC/dock |
| Ubuntu path always drops to interactive `grub>` prompt, every boot | Stock `grubx64.efi`, fetched via HTTP by shim, gets no network context and its compiled-in `$prefix`/on-disk `grub.cfg` path don't line up (see §10c) | Rebuild `grubx64.efi` with `grub-mkimage`, embedding `net_bootp` + `configfile` to auto-load `grub.cfg` over HTTP |
| dnsmasq logs `vendor class: PXEClient...` but never sends a DHCP reply (dnsmasq 2.90+) | `dhcp-boot` alone doesn't trigger this dnsmasq version's PXE-BINL reply path for real `PXEClient` requests | Add `pxe-service=tag:!ipxe,<arch>,"...",<bootfile>` — see §10e |
| Infinite shim↔ipxe re-DHCP loop after adding `pxe-service` | Untagged `pxe-service` bypasses tag-priority logic and also matches iPXE's second-stage re-DHCP | Scope it to `tag:!ipxe` |
| Some VM vNICs (e.g. VMware PXE-e1000) never get tagged as UEFI x86_64 | They don't send option 93 (client-arch), only an option 60 vendor-class string with the arch embedded as text | Add `dhcp-match` pairs matching option 60 strings `"PXEClient:Arch:00007"`/`"...00009"` in addition to the option 93 matches |
| Blank screen on a specific new client, same PXE server other clients boot fine on | BCD `{default}` `path` pointed at `\windows\system32\boot\winload.exe` (BIOS loader) instead of `\windows\system32\winload.efi` (UEFI loader); also missing `bootuxdisabled`/`bootux`/`quietboot` | Set `path` to `\windows\system32\winload.efi` and set `bootuxdisabled yes`/`bootux disabled`/`quietboot no` — see §10f, baked into `build-winpe-bcd.cmd` |

## 12. Companion Scripts

- `setup_pxe_winpe_server.sh` — automates the entire Ubuntu side (packages, DNS/NetworkManager, dnsmasq.conf, shim/ipxe.efi/wimboot download, boot.ipxe, permissions).
- `build-winpe-bcd.cmd <path-to-BCD>` — elevated cmd.exe script that patches a copype-default BCD in place for wimboot ramdisk boot: creates `{ramdiskoptions}`, repoints `{bootmgr}`/`{default}` device/osdevice at the ramdisk, and sets `{default}`'s `path`/boot-UX elements per the §10f fix. Diff against your known-good BCD before overwriting it.
- `setup_ubuntu_netboot.sh` — companion script adding the "Install Ubuntu Server 24.04 LTS" menu option: extracts Ubuntu's signed shim/grub, downloads the live-server ISO, extracts casper's `vmlinuz`/`initrd`, writes `grub.cfg` to both the TFTP and HTTP sides, rebuilds `grubx64.efi` with `grub-mkimage` (see §10c), sets permissions. Run `setup_pxe_winpe_server.sh` first.
- `cleanup_ubuntu_netboot.sh` — recovery script for `setup_ubuntu_netboot.sh` after an interrupted run (crash/restart mid-script) left permission errors, stale loop mounts, or a partial ISO download behind. Safe to re-run; only takes corrective action where a real problem is detected. Run before re-running `setup_ubuntu_netboot.sh`.
- `add-winpe-powershell.cmd` — DISM commands for adding the full WinPE-PowerShell optional-component chain (WMI, NetFX, Scripting, PowerShell, StorageWMI, DismCmdlets, EnhancedStorage + matching `en-us` language packs) to a mounted image, referenced from §5. Adjust the `/Image:` mount path to match your `copype` output directory before running.

## 13. Log Files & Diagnostic Tools

The log files and command-line tools actually used to diagnose the issues in §10 and §11.

### Log Files

| Log | Purpose |
|---|---|
| `journalctl -u dnsmasq -f` | Live DHCP/ProxyDHCP/PXE request tracing — vendor-class strings, tag matches, `pxe-service` dispatch. Primary log for the systemd-resolved port conflict (§10, step 1) and the dnsmasq 2.90 `pxe-service`/silent-drop issue (§10e). |
| `/var/log/nginx/access.log` | Confirms exactly which boot file a client requested over HTTP and whether it got a 200 or a 404 — used to catch the case-sensitivity gotcha in §11. |
| `/var/log/nginx/error.log` | Surfaces permission or config errors on the HTTP side when a file exists on disk but nginx refuses to serve it. |
| `journalctl -u systemd-resolved` | Confirms whether `systemd-resolved` is still holding port 53 before/after masking it (§10, step 1). |
| `journalctl -u NetworkManager` | Confirms `dns=none` took effect and NetworkManager isn't rewriting `/etc/resolv.conf` out from under dnsmasq. |

### Command-Line Tools

| Tool | Purpose |
|---|---|
| `tcpdump -i ens33 -n port 67 or port 68 or port 69` | Network packet capture — confirms DHCP/ProxyDHCP requests and replies are actually on the wire (option 60/93 contents, whether dnsmasq's reply is sent at all), independent of what the log claims. |
| `strace -p <dnsmasq-pid> -f -e trace=network` | Traces a running process's syscalls. Used in §10e to confirm dnsmasq built the reply packet but never called `sendto()`. |
| `ip a` | Verifies the real NIC name before editing `setup_pxe_winpe_server.sh`'s `CONFIG` section (§3) — never assume `eth0`. |
| `curl -I http://<server>/<path>` | Checks whether a file is reachable over HTTP and confirms exact case, without downloading the whole file — see the nginx 404 gotcha in §11. |
| `ss -lunp` | Lists which process is bound to a given UDP/TCP port — used to confirm what was holding port 53 before masking `systemd-resolved` (§10, step 1). |

---

*Generated from a live troubleshooting session, with a second-host verification pass (§10e, §10f). Keep this file alongside the companion scripts in this repo for future reference.*
