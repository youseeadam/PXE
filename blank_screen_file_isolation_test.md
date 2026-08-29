# Blank-screen file isolation test (.19 vs working .14)

Already confirmed IDENTICAL on both boxes -- do not re-test these:
- ipxe-shim.efi
- ipxe.efi
- wimboot

Remaining suspects -- the manually-supplied, per-box files (not produced by
setup_pxe_winpe_server.sh, so they can legitimately drift between boxes):
- BCD
- boot.sdi
- boot.wim
- segmono_boot.ttf
- segoe_slboot.ttf
- segoen_slboot.ttf
- wgl4_boot.ttf

## Method

Swap ONE file at a time from `.14` onto `.19`, PXE-boot the SAME physical
test client, record pass/fail, then RESTORE the original `.19` file before
testing the next one. Only ever change one variable at a time.

Backup a file before overwriting it:
```bash
sudo cp /var/www/html/<file> /var/www/html/<file>.19-orig.bak
```

Restore it after the test:
```bash
sudo cp /var/www/html/<file>.19-orig.bak /var/www/html/<file>
sudo chown nobody:nogroup /var/www/html/<file>
sudo chmod 644 /var/www/html/<file>
```

(boot.wim lives at `/var/www/html/sources/boot.wim` -- same idea.)

After copying `.14`'s version in, re-apply ownership/perms before testing:
```bash
sudo chown nobody:nogroup /var/www/html/<file>
sudo chmod 644 /var/www/html/<file>
```

## Suggested test order

Test the 4 fonts together first as a group (they're matched to one boot.wim
build) -- if that group fixes it, bisect within the four individually
afterward. Otherwise test in this order:

| # | File tested (from .14) | Result (screen displays / still blank) | Notes |
|---|-------------------------|------------------------------------------|-------|
| 1 | BCD                     |                                          |       |
| 2 | boot.sdi                |                                          |       |
| 3 | boot.wim                |                                          |       |
| 4 | all 4 fonts (as a set)  |                                          |       |
| 4a| segmono_boot.ttf only   |                                          |       |
| 4b| segoe_slboot.ttf only   |                                          |       |
| 4c| segoen_slboot.ttf only  |                                          |       |
| 4d| wgl4_boot.ttf only      |                                          |       |

## Once you find the culprit

Once one file flips the result, don't just leave `.14`'s copy in place --
figure out *why* they differ, since `.19`'s copy was presumably built the
same way (per the header comments in setup_pxe_winpe_server.sh):
- BCD: rebuild via build-winpe-bcd.cmd against `.19`'s actual boot.wim,
  don't just borrow `.14`'s (a BCD built against a different boot.wim index
  is a plausible cause).
- boot.sdi: should come from the same ADK/WinPE-addon version used to build
  the boot.wim -- check ADK version installed when each was built.
- fonts: must be extracted from the SAME boot.wim they'll be paired with --
  if `.19`'s boot.wim is a newer/rebuilt image, fonts extracted from the old
  one (or from `.14`'s older image) can mismatch.
- boot.wim itself: if this is the culprit, the issue is inside the WinPE
  image (e.g. missing/wrong GOP or chipset driver for the new hardware),
  not in the PXE chain at all.
