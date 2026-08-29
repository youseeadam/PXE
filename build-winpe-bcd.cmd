@echo off
REM build-winpe-bcd.cmd <path-to-BCD>
REM
REM Patches a copype-generated default BCD for wimboot ramdisk boot.
REM MUST be run from an ELEVATED cmd.exe -- NOT PowerShell (PowerShell
REM mangles the {identifier} curly braces bcdedit needs).

setlocal

if "%~1"=="" (
    echo Usage: %~n0 ^<path-to-BCD^>
    exit /b 1
)
set BCD_FILE=%~1

echo Creating {ramdiskoptions} entry ...
bcdedit /store "%BCD_FILE%" /create {ramdiskoptions} /d "Ramdisk options"
bcdedit /store "%BCD_FILE%" /set {ramdiskoptions} ramdisksdidevice boot
bcdedit /store "%BCD_FILE%" /set {ramdiskoptions} ramdisksdipath \boot.sdi

echo Repointing {bootmgr} device to the ramdisk ...
bcdedit /store "%BCD_FILE%" /set {bootmgr} device ramdisk=[boot]\sources\boot.wim,{ramdiskoptions}

echo Repointing {default} device/osdevice to the ramdisk ...
bcdedit /store "%BCD_FILE%" /set {default} device   ramdisk=[boot]\sources\boot.wim,{ramdiskoptions}
bcdedit /store "%BCD_FILE%" /set {default} osdevice ramdisk=[boot]\sources\boot.wim,{ramdiskoptions}

echo Setting {default} path to the UEFI loader ...
bcdedit /store "%BCD_FILE%" /set {default} path \windows\system32\winload.efi

endlocal
