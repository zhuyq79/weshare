# Build dist\weshare.exe (admin GUI + embedded server) with PyInstaller.
# Run from any PowerShell on the Windows PC that has Python 3.10+ installed:
#     powershell -ExecutionPolicy Bypass -File scripts\build_exe.ps1
param(
    [switch]$Clean
)

$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
Set-Location $root

if ($Clean) {
    Remove-Item -Recurse -Force build, dist -ErrorAction SilentlyContinue
}

if (-not (Test-Path "venv\Scripts\python.exe")) {
    Write-Host "Creating virtual environment..."
    python -m venv venv
}
$py = Join-Path $root "venv\Scripts\python.exe"

& $py -m pip install --upgrade pip -q
& $py -m pip install -r requirements.txt -r admin_app\requirements-admin.txt -q

& $py -m PyInstaller --noconfirm build.spec

$exe = Join-Path $root "dist\weshare.exe"
if (Test-Path $exe) {
    $mb = [math]::Round((Get-Item $exe).Length / 1MB, 1)
    Write-Host ""
    Write-Host "Built: $exe ($mb MB)"
    Write-Host "Copy weshare.exe into any folder and double-click it. Config, data and"
    Write-Host "certificates are created next to the exe on first start."
} else {
    Write-Error "Build failed: $exe not found"
}
