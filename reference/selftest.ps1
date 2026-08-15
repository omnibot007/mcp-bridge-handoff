# selftest.ps1 - proves bridge.js works BEFORE you involve Cloudflare or Notion.
#
# Runs the bridge on spare loopback ports with a throwaway token and exercises
# the whole endpoint contract, the stdio upstream proxy, and auto-restart.
# Touches nothing outside $env:TEMP. Needs no tunnel, no domain, no MCP server.
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File selftest.ps1
#
# Run this first. If it fails, fix the bridge before touching the tunnel -
# otherwise you will be debugging two layers at once.

$ErrorActionPreference = 'Continue'

$Bridge = Join-Path $PSScriptRoot 'bridge.js'
$Child  = Join-Path $PSScriptRoot 'selftest-upstream.js'
$Marker = 'mcp-bridge-v1'   # must match BUILD in bridge.js
$PortA  = 8799              # phase 1: no upstream
$PortB  = 8798              # phase 2: with stdio upstream

$Node = 'node'
if (Test-Path 'C:\Program Files\nodejs\node.exe') { $Node = 'C:\Program Files\nodejs\node.exe' }

$pass = 0; $fail = 0
function Check($name, $ok, $detail) {
    if ($ok) { Write-Host "  [PASS] $name" -ForegroundColor Green; $script:pass++ }
    else     { Write-Host "  [FAIL] $name  -- $detail" -ForegroundColor Red; $script:fail++ }
}

if (-not (Test-Path $Bridge)) { Write-Host "FAIL: bridge.js not found at $Bridge" -ForegroundColor Red; exit 1 }
if (-not (Test-Path $Child))  { Write-Host "FAIL: selftest-upstream.js not found at $Child" -ForegroundColor Red; exit 1 }

$Work = Join-Path $env:TEMP ('mcp-bridge-selftest-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Path $Work -Force | Out-Null

# Throwaway token for a loopback-only test process.
$bytes = New-Object byte[] 32
[System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$tok = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+','-').Replace('/','_')
$tokFile = Join-Path $Work 'token.txt'
Set-Content -Path $tokFile -Value $tok -NoNewline -Encoding ascii

function Post($base, $file) {
    $o = Join-Path $Work ('o' + [guid]::NewGuid().ToString('N').Substring(0,6) + '.json')
    $c = ((& curl.exe -s -o $o -w '%{http_code}' --max-time 25 -X POST "$base/mcp" `
        -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' `
        -H ("Authorization: Bearer " + $tok) --data-binary ('@' + $file)) | Out-String).Trim()
    $b = ''
    if (Test-Path $o) { $b = (Get-Content $o -Raw).Trim(); Remove-Item $o -Force -ErrorAction SilentlyContinue }
    return @{ code = $c; body = $b }
}

function Body($name, $json) {
    $f = Join-Path $Work $name
    # JSON MUST go through a file. Inline JSON through a shell gets mangled and
    # produces a misleading -32700 that looks like a server bug.
    Set-Content -Path $f -NoNewline -Encoding ascii -Value $json
    return $f
}

Write-Host ''
Write-Host '################ PHASE 1: bridge with no upstream ################' -ForegroundColor Cyan

Write-Host ''
Write-Host '--- A. refuses to start with no token and no TOFU ---' -ForegroundColor Yellow
$env:BRIDGE_TOKEN_FILE = ''
$env:BRIDGE_TOKEN      = ''
$env:BRIDGE_TOFU       = '0'
$env:BRIDGE_PORT       = "$PortA"
$refuse = (& $Node $Bridge 2>&1 | Out-String)
Check 'exits rather than serving unauthenticated' ($refuse -match 'Refusing to start') $refuse.Trim()

Write-Host ''
Write-Host '--- B. starts with a token ---' -ForegroundColor Yellow
$env:BRIDGE_TOKEN_FILE = $tokFile
$env:BRIDGE_LOG_FILE   = Join-Path $Work 'access.jsonl'
$env:BRIDGE_CHILD_CMD  = ''
$BaseA = "http://127.0.0.1:$PortA"
$pA = Start-Process -FilePath $Node -ArgumentList $Bridge `
    -RedirectStandardOutput (Join-Path $Work 'a-out.log') -RedirectStandardError (Join-Path $Work 'a-err.log') `
    -WindowStyle Hidden -PassThru
Start-Sleep -Seconds 3
Check 'process is running' (-not $pA.HasExited) (Get-Content (Join-Path $Work 'a-err.log') -Raw -ErrorAction SilentlyContinue)

Write-Host ''
Write-Host '--- C. /healthz carries the build marker ---' -ForegroundColor Yellow
$h = ((& curl.exe -s --max-time 5 "$BaseA/healthz") | Out-String).Trim()
Write-Host "  $h"
Check 'healthz contains build marker' ($h -match $Marker) $h
Check 'healthz lists local fallback tools' ($h -match 'bridge_run_command') $h

Write-Host ''
Write-Host '--- D. unauthenticated POST /mcp -> 401 ---' -ForegroundColor Yellow
$raw = ((& curl.exe -s -i -X POST --max-time 5 "$BaseA/mcp" -H 'Content-Type: application/json' --data-binary '{}') | Out-String)
Check 'returns 401' ($raw -match '401') (($raw -split "`n")[0])
Check 'sends WWW-Authenticate with resource_metadata' ($raw -match 'WWW-Authenticate' -and $raw -match 'resource_metadata') 'header missing'

Write-Host ''
Write-Host '--- E. authenticated initialize -> 200 + serverInfo ---' -ForegroundColor Yellow
$r = Post $BaseA (Body 'init.json' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"selftest","version":"1"}}}')
Write-Host "  HTTP $($r.code)  $($r.body)"
Check 'initialize returns 200 with serverInfo' ($r.code -eq '200' -and $r.body -match 'serverInfo') $r.body

Write-Host ''
Write-Host '--- F. tools/list -> 3 fallback tools ---' -ForegroundColor Yellow
$r = Post $BaseA (Body 'list.json' '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}')
$names = @(); try { $o = $r.body | ConvertFrom-Json; foreach ($t in @($o.result.tools)) { $names += $t.name } } catch { }
Write-Host "  HTTP $($r.code) - $($names.Count) tools: $($names -join ', ')"
Check 'three fallback tools present' ($names.Count -eq 3) "$($names -join ',')"

Write-Host ''
Write-Host '--- G. tools/call actually executes ---' -ForegroundColor Yellow
$probe = Join-Path $Work 'probe.txt'
Set-Content -Path $probe -Value 'SELFTEST_PROBE' -NoNewline -Encoding ascii
$r = Post $BaseA (Body 'call.json' ('{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"bridge_read_text","arguments":{"path":"' + $probe.Replace('\','\\') + '"}}}'))
Check 'fallback tool round-trips real content' ($r.code -eq '200' -and $r.body -match 'SELFTEST_PROBE') $r.body

Write-Host ''
Write-Host '--- H. unknown tool with upstream down degrades, never hangs ---' -ForegroundColor Yellow
$r = Post $BaseA (Body 'up.json' '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"nope","arguments":{}}}')
Check 'clean error instead of a hang' ($r.code -eq '200' -and $r.body -match 'not ready') $r.body

Write-Host ''
Write-Host '--- I. method/path contract ---' -ForegroundColor Yellow
$c = ((& curl.exe -s -o NUL -w '%{http_code}' --max-time 5 -H ("Authorization: Bearer " + $tok) "$BaseA/mcp") | Out-String).Trim()
Check 'GET /mcp -> 405' ($c -eq '405') "got $c"
$c = ((& curl.exe -s -o NUL -w '%{http_code}' --max-time 5 "$BaseA/nope") | Out-String).Trim()
Check 'unknown path -> 404' ($c -eq '404') "got $c"
$c = ((& curl.exe -s -o NUL -w '%{http_code}' --max-time 5 "$BaseA/.well-known/oauth-protected-resource") | Out-String).Trim()
Check 'oauth-protected-resource -> 200' ($c -eq '200') "got $c"

Write-Host ''
Write-Host '--- J. malformed JSON -> clean -32700, no crash ---' -ForegroundColor Yellow
$o = Join-Path $Work 'bad.json'
$c = ((& curl.exe -s -o $o -w '%{http_code}' --max-time 5 -X POST "$BaseA/mcp" -H 'Content-Type: application/json' -H ("Authorization: Bearer " + $tok) --data-binary 'not json') | Out-String).Trim()
$b = (Get-Content $o -Raw -ErrorAction SilentlyContinue).Trim()
Check 'returns -32700 and stays alive' ($c -eq '400' -and $b -match '32700') "$c $b"

Write-Host ''
Write-Host '--- K. access log never contains the token ---' -ForegroundColor Yellow
$log = Get-Content $env:BRIDGE_LOG_FILE -Raw -ErrorAction SilentlyContinue
Check 'log written' ($log -and $log.Length -gt 0) 'empty'
Check 'records auth presence only' ($log -match '"authorization":"present"') 'missing'
Check 'TOKEN NOT LEAKED into log' (-not ($log -match [regex]::Escape($tok))) 'TOKEN LEAKED'

Write-Host ''
Write-Host '--- L. survived the suite ---' -ForegroundColor Yellow
$h = ((& curl.exe -s --max-time 5 "$BaseA/healthz") | Out-String).Trim()
Check 'still healthy' ($h -match $Marker) $h

Stop-Process -Id $pA.Id -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 1

Write-Host ''
Write-Host '################ PHASE 2: bridge with a stdio upstream ################' -ForegroundColor Cyan

$env:BRIDGE_PORT       = "$PortB"
$env:BRIDGE_CHILD_CMD  = $Node
$env:BRIDGE_CHILD_ARGS = (ConvertTo-Json @($Child) -Compress)
$env:BRIDGE_CHILD_CWD  = $Work
$BaseB = "http://127.0.0.1:$PortB"

$pB = Start-Process -FilePath $Node -ArgumentList $Bridge `
    -RedirectStandardOutput (Join-Path $Work 'b-out.log') -RedirectStandardError (Join-Path $Work 'b-err.log') `
    -WindowStyle Hidden -PassThru
Start-Sleep -Seconds 6

Write-Host ''
Write-Host '--- M. upstream handshake completed ---' -ForegroundColor Yellow
$h = ((& curl.exe -s --max-time 5 "$BaseB/healthz") | Out-String).Trim()
Write-Host "  $h"
Check 'upstream configured'      ($h -match '"configured":true') $h
Check 'upstream ready'           ($h -match '"ready":true') $h
Check 'upstream tools discovered'($h -match '"tools":1') $h
Check 'exactly one spawn'        ($h -match '"spawns":1') $h

Write-Host ''
Write-Host '--- N. initialize reflects UPSTREAM serverInfo ---' -ForegroundColor Yellow
$r = Post $BaseB (Body 'init2.json' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"selftest","version":"1"}}}')
Write-Host "  HTTP $($r.code)  $($r.body)"
Check 'serverInfo comes from the child' ($r.body -match 'fake-upstream') $r.body

Write-Host ''
Write-Host '--- O. tools/list merges upstream + fallback ---' -ForegroundColor Yellow
$r = Post $BaseB (Body 'list2.json' '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}')
$names = @(); try { $o = $r.body | ConvertFrom-Json; foreach ($t in @($o.result.tools)) { $names += $t.name } } catch { }
Write-Host "  HTTP $($r.code) - $($names.Count) tools: $($names -join ', ')"
Check 'upstream tool present'  ($names -contains 'echo_upstream') "$($names -join ',')"
Check 'fallback tools present' ($names -contains 'bridge_read_text') "$($names -join ',')"
Check 'total = upstream + 3'   ($names.Count -eq 4) "$($names -join ',')"

Write-Host ''
Write-Host '--- P. tools/call proxies over stdio ---' -ForegroundColor Yellow
$callFile = Body 'call2.json' '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo_upstream","arguments":{"text":"HELLO_PIPE"}}}'
$r = Post $BaseB $callFile
Write-Host "  HTTP $($r.code)  $($r.body)"
Check 'round-trips through the stdio child' ($r.code -eq '200' -and $r.body -match 'UPSTREAM_SAW:HELLO_PIPE') $r.body

Write-Host ''
Write-Host '--- Q. kill the child: bridge auto-restarts it ---' -ForegroundColor Yellow
$before = ((& curl.exe -s --max-time 5 "$BaseB/healthz") | Out-String)
$childPid = 0; try { $childPid = [int](($before | ConvertFrom-Json).upstream.pid) } catch { }
Write-Host "  child pid before: $childPid"
if ($childPid -gt 0) { Stop-Process -Id $childPid -Force -ErrorAction SilentlyContinue }
Start-Sleep -Seconds 8
$after = ((& curl.exe -s --max-time 5 "$BaseB/healthz") | Out-String).Trim()
Write-Host "  $after"
$newPid = 0; try { $newPid = [int](($after | ConvertFrom-Json).upstream.pid) } catch { }
Check 'upstream came back ready'   ($after -match '"ready":true') $after
Check 'restart counter incremented'($after -match '"restarts":1') $after
Check 'new child has a new pid'    ($newPid -gt 0 -and $newPid -ne $childPid) "before=$childPid after=$newPid"

Write-Host ''
Write-Host '--- R. still proxying after the restart ---' -ForegroundColor Yellow
$r = Post $BaseB $callFile
Write-Host "  HTTP $($r.code)  $($r.body)"
Check 'proxy works post-restart' ($r.body -match 'UPSTREAM_SAW:HELLO_PIPE') $r.body

# ---- cleanup: kill the bridge and any child it spawned, remove temp dir ----
Stop-Process -Id $pB.Id -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 1
foreach ($proc in @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue)) {
    if ($proc.CommandLine -and $proc.CommandLine.Contains('selftest-upstream.js')) {
        Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue
    }
}
Remove-Item $Work -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ''
Write-Host "################ SELFTEST: $pass passed, $fail failed ################" -ForegroundColor Cyan
Write-Host ''
if ($fail -gt 0) {
    Write-Host 'Fix the bridge before involving Cloudflare. Debugging two layers at once wastes hours.' -ForegroundColor Yellow
    exit 1
}
Write-Host 'Bridge logic is sound. Now set up the tunnel, then run verify.ps1.' -ForegroundColor Green
exit 0
