# keepalive.ps1 - keeps the MCP bridge and its Cloudflare connector alive.
#
# IDEMPOTENT BY DESIGN: safe to run every 10 minutes forever. It only acts when
# something is actually broken. Run it manually any time to self-heal.
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File keepalive.ps1
#
# EDIT THE CONFIG BLOCK BELOW before first use.

$ErrorActionPreference = 'Continue'

# ============================ CONFIG - EDIT ME ============================
$BridgeDir    = 'C:\Users\YOU\mcp-bridge'
$BridgeFile   = Join-Path $BridgeDir 'bridge.js'
$Reports      = Join-Path $BridgeDir 'logs'
$NodeExe      = 'C:\Program Files\nodejs\node.exe'
$CfExe        = 'C:\Program Files (x86)\cloudflared\cloudflared.exe'
$TunnelName   = 'my-mcp'                          # cloudflared named tunnel
$PublicHost   = 'https://mcp.example.com'         # your routed hostname
$BridgePort   = 8766
$BuildMarker  = 'mcp-bridge-v1'                   # MUST match BUILD in bridge.js

# Environment the bridge needs. Adjust to your upstream MCP server.
$BridgeEnv = @{
    BRIDGE_PORT           = "$BridgePort"
    BRIDGE_TOKEN_FILE     = Join-Path $BridgeDir 'token.txt'
    BRIDGE_PIN_FILE       = Join-Path $Reports  'pinned-token.txt'
    BRIDGE_LOG_FILE       = Join-Path $Reports  'access.jsonl'
    BRIDGE_GUARD_MS       = '90000'
    BRIDGE_TOOL_MS        = '75000'
    BRIDGE_CWD            = 'C:\Users\YOU'
    # --- upstream stdio MCP server (leave blank to serve local tools only) ---
    BRIDGE_CHILD_CMD      = ''
    BRIDGE_CHILD_ARGS     = '[]'
    BRIDGE_CHILD_CWD      = 'C:\Users\YOU'
    BRIDGE_CHILD_INIT_MS  = '60000'
}
# ==========================================================================

$OutLog  = Join-Path $Reports 'bridge-out.log'
$ErrLog  = Join-Path $Reports 'bridge-err.log'
$CfOut   = Join-Path $Reports 'cloudflared-out.log'
$CfErr   = Join-Path $Reports 'cloudflared-err.log'
$BootLog = Join-Path $Reports 'keepalive.log'
$Loop    = "http://127.0.0.1:$BridgePort"

if (-not (Test-Path $Reports)) { New-Item -ItemType Directory -Path $Reports -Force | Out-Null }

function Note {
    param([string]$Text)
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Add-Content -Path $BootLog -Value ($stamp + '  ' + $Text) -ErrorAction SilentlyContinue
    Write-Host ($stamp + '  ' + $Text)
}

function Start-Connector {
    $exe = 'cloudflared'
    if (Test-Path $CfExe) { $exe = $CfExe }
    Start-Process -FilePath $exe `
        -ArgumentList @('tunnel','--no-autoupdate','--loglevel','info','--protocol','http2','run',$TunnelName) `
        -RedirectStandardOutput $CfOut -RedirectStandardError $CfErr -WindowStyle Hidden
    Note ("started connector via " + $exe)
    Start-Sleep -Seconds 8
}

Note '--- keepalive check ---'

# 0. Rotate fat logs so nothing ever fills the disk.
foreach ($rf in @($OutLog, $ErrLog, $CfOut, $CfErr, $BootLog, $BridgeEnv.BRIDGE_LOG_FILE)) {
    if ($rf -and (Test-Path $rf)) {
        $item = Get-Item $rf -ErrorAction SilentlyContinue
        if ($item -and $item.Length -gt 20971520) {
            $archive = $rf + '.' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.old'
            Move-Item -Path $rf -Destination $archive -Force -ErrorAction SilentlyContinue
            Note ('rotated ' + $rf)
        }
    }
}

# Export bridge env so the child process inherits it.
foreach ($k in $BridgeEnv.Keys) { Set-Item -Path ("Env:" + $k) -Value $BridgeEnv[$k] }

# 1. Is the CORRECT bridge answering on loopback?
#    The build marker is the proof - a 200 alone only means "something listens".
$healthy = $false
$body = ''
try { $body = ((& curl.exe -s --max-time 5 ($Loop + '/healthz')) | Out-String) } catch { }
if ($body -and $body.Contains($BuildMarker)) { $healthy = $true }

if ($healthy) {
    Note 'bridge OK on loopback'
} else {
    Note 'bridge NOT healthy - clearing port and restarting'
    foreach ($conn in @(Get-NetTCPConnection -LocalPort $BridgePort -State Listen -ErrorAction SilentlyContinue)) {
        $owner = Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
        if ($owner) {
            Note ('clearing PID ' + $owner.Id + ' (' + $owner.ProcessName + ')')
            Stop-Process -Id $owner.Id -Force -ErrorAction SilentlyContinue
        }
    }
    Start-Sleep -Seconds 2

    if (Test-Path $BridgeFile) {
        $useNode = 'node'
        if (Test-Path $NodeExe) { $useNode = $NodeExe }
        Start-Process -FilePath $useNode -ArgumentList $BridgeFile `
            -RedirectStandardOutput $OutLog -RedirectStandardError $ErrLog -WindowStyle Hidden
        Note ('started bridge via ' + $useNode)
        Start-Sleep -Seconds 5
        $body2 = ''
        try { $body2 = ((& curl.exe -s --max-time 5 ($Loop + '/healthz')) | Out-String) } catch { }
        if ($body2 -and $body2.Contains($BuildMarker)) { Note 'bridge restarted OK' }
        else { Note 'BRIDGE RESTART FAILED - check ' + $ErrLog }
    } else {
        Note ('MISSING bridge file ' + $BridgeFile)
    }
}

# 2. Exactly one connector, never two. Two connectors on one hostname causes
#    random request failures that look like intermittent network faults.
$cf = @(Get-Process cloudflared -ErrorAction SilentlyContinue)
if ($cf.Count -gt 1) {
    Note ('too many connectors (' + $cf.Count + ') - reducing to one')
    for ($i = 1; $i -lt $cf.Count; $i++) { Stop-Process -Id $cf[$i].Id -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 2
    $cf = @(Get-Process cloudflared -ErrorAction SilentlyContinue)
}
if ($cf.Count -eq 0) {
    Note 'no connector running - starting one'
    Start-Connector
}

# 3. Does the PUBLIC EDGE actually answer? A live local process and a live
#    connector process still do not prove the edge works. Cache-bust the check.
$rand = [guid]::NewGuid().ToString('N').Substring(0,6)
$code = ''
try { $code = ((& curl.exe -s -o NUL -w '%{http_code}' --max-time 20 ($PublicHost + '/healthz?v=' + $rand)) | Out-String).Trim() } catch { }
Note ('edge healthz = ' + $code)

if ($code -ne '200') {
    Note 'edge not answering - recycling the connector'
    foreach ($zp in @(Get-Process cloudflared -ErrorAction SilentlyContinue)) {
        Stop-Process -Id $zp.Id -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 3
    Start-Connector
    $code2 = ''
    try { $code2 = ((& curl.exe -s -o NUL -w '%{http_code}' --max-time 20 ($PublicHost + '/healthz?v=' + $rand + 'r')) | Out-String).Trim() } catch { }
    Note ('edge healthz after recycle = ' + $code2)
}

Note '--- done ---'
