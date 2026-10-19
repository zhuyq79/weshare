# Install WeShare as a Windows Scheduled Task that starts at system boot.
# No third-party tools required. Run from an elevated (Administrator) PowerShell,
# or use "Install autostart" in the admin app, which calls this script.
#
# Default: runs weshare.exe --serve from the folder that contains this script's
# parent (or the given -InstallDir). Developers can point -Exe at a Python
# interpreter with -ExeArgs '-m server'.
param(
    [int]$Port = 8443,
    [string]$InstallDir = "",
    [string]$Exe = "",
    [string]$ExeArgs = "--serve"
)

$ErrorActionPreference = "Stop"
$taskName = "HomeFileshare"

if (-not $InstallDir) {
    $InstallDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
}
if (-not $Exe) {
    $candidate = Join-Path $InstallDir "weshare.exe"
    if (Test-Path $candidate) {
        $Exe = $candidate
    } else {
        Write-Error "weshare.exe not found in $InstallDir. Pass -Exe <path>."
        exit 1
    }
}

$arguments = "$ExeArgs --home `"$InstallDir`" --port $Port"

$action = New-ScheduledTaskAction -Execute $Exe -Argument $arguments -WorkingDirectory $InstallDir
$trigger = New-ScheduledTaskTrigger -AtStartup
# Run as SYSTEM with highest privileges so it starts at boot without a logged-in user.
$principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -RestartCount 3 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit (New-TimeSpan -Seconds 0)

# Replace any existing task with the same name.
if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
}

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings `
    -Description "WeShare LAN photo/video file server" | Out-Null

Start-ScheduledTask -TaskName $taskName

Write-Host "Scheduled task '$taskName' installed and started. It runs at every system boot."
Write-Host "Command: $Exe $arguments"
Write-Host "Make sure the firewall is open for TCP $Port and UDP 5353 (scripts/open_firewall.ps1)."
