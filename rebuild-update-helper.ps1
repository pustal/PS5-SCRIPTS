#Requires -Version 5.1
<#
  Amith M's rebuilding a PS5 fake-package update for a different base helper for Windows (Poweshell)
  Steps 1-5 of NOOBS.md (see https://github.com/amithm3/ps5-fpkg-update-rebuild/blob/main/NOOBS.md), automated.
  Requires Python 3
  @author: pustal @ https://github.com/pustal/PS5-SCRIPTS/
  
  Usage:
    - Download 'ps5-fpkg-update-rebuild' repo (https://github.com/amithm3/ps5-fpkg-update-rebuild) to a folder (example: C:\tools\);
    - Download (https://github.com/knutwurst/ps5-ultrapack/releases/) to another folder (example: C:\tools\);
    - place in a folder (example: D:\ps5\) the base game PKG installer and the source update PKG files;
    - Open Powershell and run the command:
        powershell -ExecutionPolicy Bypass -File .\rebuild-update.ps1 -Base "D:\ps5\GTAVI-Base-EUR.pkg" -Update "D:\ps5\GTAVI-AU-01.002.002.pkg" -Repo "C:\tools\ps5-fpkg-update-rebuild" -Tool "C:\tools\ps5-ultrapack\backend\native\ffpfsc-pkg-tool.exe"
      (adapt the paths where necessary)

  Produces work\patch.zip for Onix Hub (https://github.com/abasow/onix-hub/releases/). Does NOT touch your console.
  Use Onix Hub version 18 or above, as it requires the patched build_sparse.py (opens r+b when the image is pre-sized).
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$Base,
  [Parameter(Mandatory)][string]$Update,
  [Parameter(Mandatory)][string]$Tool,
  [string]$Repo = ".\ps5-fpkg-update-rebuild",
  [string]$Work = ".\work",
  [switch]$Clean,
  [switch]$SkipSpaceCheck
)

$ErrorActionPreference = 'Stop'
function Fail($m) { Write-Host "`nERROR: $m" -ForegroundColor Red; exit 1 }
function Step($m) { Write-Host "`n=== $m" -ForegroundColor Cyan }

# ---------- resolve + preflight ----------
foreach ($p in @($Base, $Update, $Tool, $Repo)) {
  if (-not (Test-Path -LiteralPath $p)) { Fail "not found: $p" }
}
$Base   = (Resolve-Path -LiteralPath $Base).Path
$Update = (Resolve-Path -LiteralPath $Update).Path
$Tool   = (Resolve-Path -LiteralPath $Tool).Path
$Repo   = (Resolve-Path -LiteralPath $Repo).Path

if ($Base -eq $Update) { Fail "base and update are the same file" }
if ((Split-Path $Base -Leaf) -eq 'app.pkg') {
  Fail "base looks like the installed app.pkg. Use the original base .pkg from USB (Onix Hub needs its playgo-chunk.crc)."
}
foreach ($s in 'extract_pkg.py','build_sparse.py','changed_files.py','rebuild_changed_files.py') {
  if (-not (Test-Path -LiteralPath (Join-Path $Repo "scripts\$s"))) { Fail "missing script: $Repo\scripts\$s" }
}
if (-not ((Get-Content -LiteralPath (Join-Path $Repo 'scripts\build_sparse.py') -Raw) -match 'r\+b')) {
  Write-Host "WARNING: build_sparse.py looks unpatched (no r+b branch); sparse will not work." -ForegroundColor Yellow
}

# update must be an LIH update package
$fs = [IO.File]::OpenRead($Update)
try {
  $hdr = New-Object byte[] 0x50
  [void]$fs.Read($hdr, 0, 0x50)
} finally { $fs.Close() }
if ([Text.Encoding]::ASCII.GetString($hdr, 0, 4) -ne ([char]0x7F + 'LIH')) {
  Fail "not an update package (no \x7FLIH header). A full game .pkg installs normally, no rebuild needed."
}
$carried = [BitConverter]::ToUInt32($hdr, 0x14)
Write-Host ("update carries {0:N0} data blocks ({1:N0} MB of payload)" -f $carried, ($carried * 0x10000 / 1MB))

# python 3
$pyExe = $null; $pyArgs = @()
if (Get-Command py -ErrorAction SilentlyContinue) {
  if ((& py -3 -I -c "print(1)" 2>$null) -eq '1') { $pyExe = 'py'; $pyArgs = @('-3','-I') }
}
if (-not $pyExe -and (Get-Command python -ErrorAction SilentlyContinue)) {
  if ((& python -I -c "print(1)" 2>$null) -eq '1') { $pyExe = 'python'; $pyArgs = @('-I') }
}
if (-not $pyExe) { Fail "Python 3 not found on PATH (py -3 or python)." }

New-Item -ItemType Directory -Force -Path $Work | Out-Null
$Work = (Resolve-Path -LiteralPath $Work).Path
$workDrive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($Work))

if ($Clean) { Remove-Item -Recurse -Force -ErrorAction SilentlyContinue (Join-Path $Work 'patch'), (Join-Path $Work 'virtual.pkg') }
$patchDir = Join-Path $Work 'patch'
New-Item -ItemType Directory -Force -Path $patchDir, (Join-Path $Work 'basefiles') | Out-Null

# ---------- 1. unpack the update's small parts ----------
Step "1/5 unpacking update metadata"
& $pyExe @pyArgs (Join-Path $Repo 'scripts\extract_pkg.py') $Update $Work
if ($LASTEXITCODE -ne 0) { Fail "extract_pkg.py failed ($LASTEXITCODE)" }
$reloc = Join-Path $Work 'game\common\update-relocinfo.dat'
if (-not (Test-Path -LiteralPath $reloc)) { Fail "no update-relocinfo.dat produced" }

# target image size lives in the relocinfo block count, not the LIH header
$rbytes = [IO.File]::ReadAllBytes($reloc)
if ([Text.Encoding]::ASCII.GetString($rbytes, 0, 4) -ne ([char]0x7F + 'RLC')) {
  Fail "update-relocinfo.dat has no \x7FRLC header"
}
$nBlocks   = [BitConverter]::ToUInt32($rbytes, 0x14)
$imageSize = [uint64]$nBlocks * 0x10000
if ($rbytes.Length -lt (0x1000 + [uint64]$nBlocks * 4)) {
  Fail "relocinfo is shorter than its own block count says ($nBlocks blocks)"
}
Write-Host ("target image: {0:N0} blocks = {1:N1} GB logical" -f $nBlocks, ($imageSize / 1GB))

# sparse only exists on NTFS
if ($workDrive.DriveFormat -ne 'NTFS') {
  Fail ("work dir is on {0}, which has no sparse support. Point -Work at a local NTFS drive." -f $workDrive.DriveFormat)
}
if (-not $SkipSpaceCheck) {
  $need = $imageSize + 2GB
  if ($workDrive.AvailableFreeSpace -lt $need) {
    Fail ("need ~{0:N1} GB free on {1} for the sparse image; {2:N1} GB available. Free space or pass -SkipSpaceCheck." -f ($need/1GB), $workDrive.Name, ($workDrive.AvailableFreeSpace/1GB))
  }
}

# ---------- 2. sparse virtual image ----------
Step "2/5 building sparse virtual image"
$virtual = Join-Path $Work 'virtual.pkg'

# a stale image at the wrong size would send the patched script down the w+b path
if (Test-Path -LiteralPath $virtual) {
  if ((Get-Item -LiteralPath $virtual).Length -ne $imageSize) {
    Write-Host "removing stale virtual.pkg (wrong size)"
    Remove-Item -LiteralPath $virtual -Force
  }
}

if (-not (Test-Path -LiteralPath $virtual)) {
  New-Item -ItemType File -Force -Path $virtual | Out-Null
  & fsutil sparse setflag "$virtual"
  if ($LASTEXITCODE -ne 0) { Fail "fsutil sparse setflag failed - rerun elevated" }
  & fsutil file seteof "$virtual" $imageSize
  if ($LASTEXITCODE -ne 0) { Fail "fsutil file seteof failed - rerun elevated" }
}

$flag = (& fsutil sparse queryflag "$virtual") -join ' '
Write-Host "flag check: $flag"
if ($flag -notmatch 'set as sparse' -or $flag -match 'NOT set as sparse') {
  Fail "image is not sparse - refusing to write $([math]::Round($imageSize/1GB,1)) GB"
}
$lenNow = (Get-Item -LiteralPath $virtual).Length
if ($lenNow -ne $imageSize) { Fail "image is $lenNow bytes, expected $imageSize" }

$freeBefore = $workDrive.AvailableFreeSpace
& $pyExe @pyArgs (Join-Path $Repo 'scripts\build_sparse.py') $Update $reloc $virtual
if ($LASTEXITCODE -ne 0) { Fail "build_sparse.py failed ($LASTEXITCODE)" }
$used = ($freeBefore - $workDrive.AvailableFreeSpace) / 1MB
Write-Host ("on disk: {0:N0} MB" -f $used)
if ($used -gt 2048) {
  Write-Host "  WARNING: sparse did not hold - image is really $([math]::Round($imageSize/1GB,1)) GB." -ForegroundColor Yellow
}

# ---------- 3. work out what changed ----------
Step "3/5 diffing file trees"
$baseTree = Join-Path $Work 'base_tree.json'
$updTree  = Join-Path $Work 'update_tree.json'
$prefix   = Join-Path $Work 'members'
foreach ($pair in @(@($Base, $baseTree), @($virtual, $updTree))) {
  $p = Start-Process -FilePath $Tool -ArgumentList @('list-inner', "`"$($pair[0])`"") `
       -RedirectStandardOutput $pair[1] -NoNewWindow -Wait -PassThru
  if ($p.ExitCode -ne 0) { Fail "list-inner failed on $($pair[0]) ($($p.ExitCode))" }
}
& $pyExe @pyArgs (Join-Path $Repo 'scripts\changed_files.py') $baseTree $updTree $prefix
if ($LASTEXITCODE -ne 0) { Fail "changed_files.py failed ($LASTEXITCODE)" }

function Read-List($path) {
  if (-not (Test-Path -LiteralPath $path)) { return @() }
  return @(Get-Content -LiteralPath $path | Where-Object { $_.Trim() })
}
$all = Read-List "$prefix-all.txt"
$chg = Read-List "$prefix-changed.txt"
Write-Host ("new: {0}   may have changed: {1}" -f (Read-List "$prefix-new.txt").Count, $chg.Count)

if ($all.Count -eq 0) { Fail "update adds and changes nothing - nothing to patch" }

# ---------- 4. extract + complete the changed files ----------
Step "4/5 extracting changed files"
& $Tool extract-inner $virtual $patchDir --members "$prefix-all.txt"
if ($LASTEXITCODE -ne 0) { Fail "extract-inner (update) failed ($LASTEXITCODE)" }

if ($chg.Count -eq 0) {
  Write-Host "members-changed.txt is empty - skipping base fill and rebuild"
} else {
  & $Tool extract-inner $Base (Join-Path $Work 'basefiles') --members "$prefix-changed.txt"
  if ($LASTEXITCODE -ne 0) { Fail "extract-inner (base) failed ($LASTEXITCODE)" }
  & $pyExe @pyArgs (Join-Path $Repo 'scripts\rebuild_changed_files.py') `
      $patchDir (Join-Path $Work 'basefiles') $patchDir @chg
  if ($LASTEXITCODE -ne 0) { Fail "rebuild_changed_files.py failed ($LASTEXITCODE)" }
}

# ---------- 5. zip, flat, forward slashes, no param.json ----------
Step "5/5 zipping"
$zipPy = Join-Path $Work 'zip_patch.py'
@'
import os, sys, zipfile
src, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for root, _, files in os.walk(src):
        for f in files:
            if f == ".DS_Store":
                continue
            full = os.path.join(root, f)
            rel = os.path.relpath(full, src).replace(os.sep, "/")
            if rel == "sce_sys/param.json":
                continue
            z.write(full, rel)
'@ | Set-Content -LiteralPath $zipPy -Encoding ASCII

$zip = Join-Path $Work 'patch.zip'
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
& $pyExe @pyArgs $zipPy $patchDir $zip
if ($LASTEXITCODE -ne 0) { Fail "zipping failed ($LASTEXITCODE)" }

$count = (Get-ChildItem -LiteralPath $patchDir -Recurse -File).Count
Write-Host ""
Write-Host ("DONE. {0} file(s), {1:N0} MB -> {2}" -f $count, ((Get-Item $zip).Length/1MB), $zip) -ForegroundColor Green
Write-Host @"

ON THE CONSOLE - field names are v18's, read them carefully.

0. On the USB, make a folder named $UsbFolder (no spaces, no brackets).
   Put patch.zip inside it. Copy the base to the USB root:
     $baseLeaf
   The update .pkg is NOT opened in Onix Hub. Its contents are already in patch.zip.

1. Send onix-hub.elf to your ELF loader on port 9021.
2. Open http://<PS5-IP>:1111 and enter the 6-digit code from the notification.

3. Patch / Update screen:
     Image file  -> Choose file -> /mnt/usb0/$baseLeaf
                    (the BASE. Not app.pkg, not the update .pkg.)
     Patch       -> /mnt/usb0/$UsbFolder/patch.zip
     Path to write inside the image -> leave /
     Update to   -> Manual, then type 002   (prefix resolves to 01.002.)
     Previous update PKG -> leave empty
     "Open the BASE PKG and write the patch into it" -> leave UNTICKED

4. Check first (no writing).
   Expect $count files as replaced/added, 0 issues, 0 missing.
     - "only changed blocks are stored, there is no standalone game image"
       -> you put the update .pkg in Image file. Swap it for the base.
     - "no stored playgo-chunk.crc" -> you put app.pkg in Image file.
     - files listed as missing -> the ZIP has a wrapping folder level.
     - "folder name ... is not valid for a PS5 package path"
       -> the folder holding patch.zip has spaces/brackets. Rename it.

5. Write patch. Output lands as *_onix_patched_2.pkg.

6. Install it: Settings > System > Debug Settings > Game > Package Installer.
7. Verify: Options on the tile > Information shows 01.002.002.
"@ -ForegroundColor Gray
