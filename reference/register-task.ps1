# register-task.ps1 - schedule keepalive.ps1 so the bridge survives reboots,
# sleep, crashes and terminated connectors.
#
# MUST be run from an ELEVATED PowerShell (Run as Administrator).
#
# Creates ONE task with TWO triggers: every 10 minutes, and at user logon.
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File register-task.ps1

$ErrorActionPreference = 'Stop'

# ============================ CONFIG - EDIT ME ============================
$TaskName     = 'MCP Bridge Keepalive'
$KeepalivePs1 = 'C:\Users\YOU\mcp-bridge\keepalive.ps1'
$RunAsUser    = "$env:USERDOMAIN\$env:USERNAME"
# ==========================================================================

# Refuse to proceed if not elevated - a task registered without rights fails
# silently later, which is the exact failure mode this whole kit warns about.
$isAdmin = ([Security.Principal.WindowsPrincipal] `
    [Security.Principal.WindowsIdentity]::GetCurrent()
).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host 'FAIL: run this from an elevated PowerShell (Run as Administrator).' -ForegroundColor Red
    exit 1
}

if (-not (Test-Path $KeepalivePs1)) {
    Write-Host "FAIL: keepalive script not found at $KeepalivePs1" -ForegroundColor Red
    exit 1
}

$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $KeepalivePs1 + '"')

$triggerBoot = New-ScheduledTaskTrigger -AtLogOn -User $RunAsUser

$triggerEvery = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
    -RepetitionInterval (New-TimeSpan -Minutes 10) `
    -RepetitionDuration ([TimeSpan]::MaxValue)

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 10)

if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Write-Host "Removing existing task '$TaskName'..." -ForegroundColor Yellow
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}

Register-ScheduledTask -TaskName $TaskName `
    -Action $action `
    -Trigger @($triggerBoot, $triggerEvery) `
    -Settings $settings `
    -RunLevel Highest `
    -User $RunAsUser `
    -Description 'Keeps the MCP bridge and its Cloudflare tunnel connector alive.' | Out-Null

Write-Host "Registered '$TaskName'." -ForegroundColor Green
Write-Host ''

# ---- VERIFY IT ACTUALLY FIRES. Registration is not proof of execution. ----
Write-Host 'Running the task once now to prove it executes...' -ForegroundColor Cyan
Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 20

$info = Get-ScheduledTaskInfo -TaskName $TaskName
Write-Host ''
Write-Host ('  LastRunTime   : ' + $info.LastRunTime)
Write-Host ('  LastTaskResult: ' + $info.LastTaskResult + '  (0 = success)')
Write-Host ('  NextRunTime   : ' + $info.NextRunTime)
Write-Host ''

if ($info.LastTaskResult -eq 0) {
    Write-Host 'Task executed successfully.' -ForegroundColor Green
} else {
    Write-Host 'Task did NOT report success. Investigate before trusting it.' -ForegroundColor Red
}

Write-Host ''
Write-Host 'IMPORTANT: come back in ~15 minutes and run:' -ForegroundColor Yellow
Write-Host "  Get-ScheduledTaskInfo -TaskName '$TaskName'" -ForegroundColor Yellow
Write-Host 'Confirm LastRunTime has advanced. A trigger that silently stops firing' -ForegroundColor Yellow
Write-Host 'is the single most common way this entire system dies.' -ForegroundColor Yellow
