# make-token.ps1 - generate a fresh 32-byte random bearer token.
#
# NEVER reuse a token from another machine, a chat log, or a screenshot.
# This writes the token to disk and prints ONLY its length, never its value.
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File make-token.ps1 -OutFile C:\path\token.txt

param(
    [string]$OutFile = (Join-Path $PSScriptRoot 'token.txt')
)

$ErrorActionPreference = 'Stop'

if (Test-Path $OutFile) {
    $existing = (Get-Content $OutFile -Raw).Trim()
    if ($existing.Length -ge 16) {
        Write-Host "A token already exists at $OutFile (length $($existing.Length))." -ForegroundColor Yellow
        Write-Host 'Refusing to overwrite. Delete it first if you really want to rotate.' -ForegroundColor Yellow
        Write-Host 'NOTE: rotating invalidates the connector config in Notion.' -ForegroundColor Yellow
        exit 1
    }
}

$bytes = New-Object byte[] 32
[System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$token = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+','-').Replace('/','_')

$dir = Split-Path -Parent $OutFile
if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

Set-Content -Path $OutFile -Value $token -NoNewline -Encoding ascii

# Lock the file down to the current user only.
try {
    $acl = Get-Acl $OutFile
    $acl.SetAccessRuleProtection($true, $false)
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        "$env:USERDOMAIN\$env:USERNAME", 'FullControl', 'Allow')
    $acl.SetAccessRule($rule)
    Set-Acl -Path $OutFile -AclObject $acl
    Write-Host 'ACL restricted to current user.' -ForegroundColor DarkGray
} catch {
    Write-Host "Could not tighten ACL: $($_.Exception.Message)" -ForegroundColor Yellow
}

Write-Host ''
Write-Host "Token written to: $OutFile" -ForegroundColor Green
Write-Host "Length: $($token.Length) characters" -ForegroundColor Green
Write-Host ''
Write-Host 'To read it for pasting into Notion (do this yourself, in your own terminal):' -ForegroundColor Cyan
Write-Host "  Get-Content '$OutFile'" -ForegroundColor Cyan
Write-Host ''
Write-Host 'Add this file to .gitignore. Never commit it, never paste it in chat.' -ForegroundColor Yellow
