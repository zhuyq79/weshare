# Package dist\weshare.exe plus a quick-start note into a zip for distribution.
# Run scripts\build_exe.ps1 first.
param(
    [string]$OutZip = (Join-Path (Split-Path $PSScriptRoot -Parent) "weshare-windows.zip")
)

$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
$exe = Join-Path $root "dist\weshare.exe"
if (-not (Test-Path $exe)) {
    Write-Error "dist\weshare.exe not found. Run scripts\build_exe.ps1 first."
    exit 1
}

$temp = Join-Path $env:TEMP ("weshare-deploy-" + [guid]::NewGuid().ToString("n"))
New-Item -ItemType Directory -Path $temp | Out-Null
Copy-Item $exe $temp

@"
WeShare - LAN photo & video server
==================================

1. Put weshare.exe in a folder of its own (for example C:\WeShare).
2. Double-click weshare.exe. The admin window opens and, on the first start,
   shows the admin username and a generated password. Save it.
3. Press "Start server". Allow access through Windows Firewall when asked
   (or use the "Open firewall" button).
4. On your phone or Mac, open the address shown in the Connection tab, or
   install the WeShare app and let it find the server automatically.

Everything the server creates (config.yaml, data\, certs\) lives next to
weshare.exe. Back up that folder to keep users, settings and files.
"@ | Set-Content -Path (Join-Path $temp "README-quickstart.txt") -Encoding UTF8

if (Test-Path $OutZip) { Remove-Item $OutZip -Force }
Compress-Archive -Path (Join-Path $temp "*") -DestinationPath $OutZip -Force
Remove-Item $temp -Recurse -Force

Write-Host "Created: $OutZip"
