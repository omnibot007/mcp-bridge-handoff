# verify.ps1 - the five mandatory proofs. Do not declare victory without these.
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File verify.ps1
#
# Every step prints the ACTUAL response, not a summary. Paste the output.

$ErrorActionPreference = 'Continue'

# ============================ CONFIG - EDIT ME ============================
$BridgePort  = 8766
$PublicHost  = 'https://mcp.example.com'
$BuildMarker = 'mcp-bridge-v1'
$TokenFile   = 'C:\Users\YOU\mcp-bridge\token.txt'
# ==========================================================================

$Loop = "http://127.0.0.1:$BridgePort"
$pass = 0
$fail = 0

function Check {
    param([string]$Name, [bool]$Ok, [string]$Detail)
    if ($Ok) { Write-Host "  [PASS] $Name" -ForegroundColor Green; $script:pass++ }
    else     { Write-Host "  [FAIL] $Name" -ForegroundColor Red;   $script:fail++ }
    if ($Detail) { Write-Host "         $Detail" -ForegroundColor DarkGray }
}

Write-Host ''
Write-Host '=== MCP BRIDGE VERIFICATION ===' -ForegroundColor Cyan
Write-Host ''

# --- 1. Loopback health, asserting on the BUILD MARKER not the status code ---
Write-Host '1. Loopback /healthz' -ForegroundColor Yellow
$h = ''
try { $h = ((& curl.exe -s --max-time 5 ($Loop + '/healthz')) | Out-String).Trim() } catch { }
Write-Host "   $h"
Check 'bridge answers on loopback with correct build marker' ($h -and $h.Contains($BuildMarker)) `
      "expected marker: $BuildMarker"
Write-Host ''

# --- 2. Public edge, unauthenticated, must be 401 (NOT 530 / 502) ---
Write-Host '2. Public /mcp unauthenticated (expect 401)' -ForegroundColor Yellow
$code = ''
try { $code = ((& curl.exe -s -o NUL -w '%{http_code}' --max-time 20 ($PublicHost + '/mcp')) | Out-String).Trim() } catch { }
Write-Host "   HTTP $code"
$hint = ''
if ($code -eq '530') { $hint = '530 = connector down. Cloudflare cannot reach your machine.' }
elseif ($code -eq '502') { $hint = '502 = connector up but nothing listening on the origin port.' }
elseif ($code -eq '404') { $hint = '404 = reached the bridge but the path is wrong.' }
Check 'edge is reachable and auth gate is active' ($code -eq '401') $hint
Write-Host ''

# --- 3. Public edge, authenticated initialize, must be 200 with serverInfo ---
Write-Host '3. Public /mcp authenticated initialize (expect 200)' -ForegroundColor Yellow
if (-not (Test-Path $TokenFile)) {
    Check 'token file present' $false "missing: $TokenFile"
} else {
    $tok = (Get-Content $TokenFile -Raw).Trim()

    # Write the JSON body to a FILE. Passing JSON inline through a shell mangles
    # the quoting and produces a misleading -32700 Parse error.
    $initBody = Join-Path $env:TEMP 'mcpverify-init.json'
    $initOut  = Join-Path $env:TEMP 'mcpverify-init-out.json'
    Set-Content -Path $initBody -NoNewline -Encoding ascii -Value `
      '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"verify","version":"1"}}}'

    $c3 = ((& curl.exe -s -o $initOut -w '%{http_code}' --max-time 40 -X POST ($PublicHost + '/mcp') `
        -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' `
        -H ("Authorization: Bearer " + $tok) --data-binary ('@' + $initBody)) | Out-String).Trim()
    $b3 = ''
    if (Test-Path $initOut) { $b3 = (Get-Content $initOut -Raw).Trim() }
    Write-Host "   HTTP $c3"
    Write-Host "   $b3"
    Check 'authenticated MCP initialize succeeds through the tunnel' `
          ($c3 -eq '200' -and $b3 -match 'serverInfo')

    # --- 4. tools/list ---
    Write-Host ''
    Write-Host '4. Public /mcp tools/list' -ForegroundColor Yellow
    $listBody = Join-Path $env:TEMP 'mcpverify-list.json'
    $listOut  = Join-Path $env:TEMP 'mcpverify-list-out.json'
    Set-Content -Path $listBody -NoNewline -Encoding ascii -Value `
      '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
    $c4 = ((& curl.exe -s -o $listOut -w '%{http_code}' --max-time 40 -X POST ($PublicHost + '/mcp') `
        -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' `
        -H ("Authorization: Bearer " + $tok) --data-binary ('@' + $listBody)) | Out-String).Trim()
    $names = @()
    if (Test-Path $listOut) {
        try {
            $obj = (Get-Content $listOut -Raw) | ConvertFrom-Json
            foreach ($t in @($obj.result.tools)) { $names += $t.name }
        } catch { }
    }
    Write-Host "   HTTP $c4 - $($names.Count) tools: $($names -join ', ')"
    Check 'tools/list returns at least one tool' ($c4 -eq '200' -and $names.Count -gt 0)

    Remove-Item $initBody, $initOut, $listBody, $listOut -ErrorAction SilentlyContinue
}
Write-Host ''

# --- 5. GET /mcp must be 405 ---
Write-Host '5. Public GET /mcp (expect 405 when authorised, 401 when not)' -ForegroundColor Yellow
$c5 = ''
try { $c5 = ((& curl.exe -s -o NUL -w '%{http_code}' --max-time 20 ($PublicHost + '/mcp')) | Out-String).Trim() } catch { }
Write-Host "   HTTP $c5"
Check 'GET /mcp is rejected' ($c5 -eq '405' -or $c5 -eq '401')

Write-Host ''
Write-Host "=== $pass passed, $fail failed ===" -ForegroundColor Cyan
Write-Host ''
if ($fail -gt 0) {
    Write-Host 'Not done. See TROUBLESHOOTING.md and decode the status codes above.' -ForegroundColor Yellow
    exit 1
}
Write-Host 'All checks passed. Now kill the bridge process, run keepalive.ps1,' -ForegroundColor Green
Write-Host 'and confirm it comes back - that is the sixth, untestable-here proof.' -ForegroundColor Green
exit 0
