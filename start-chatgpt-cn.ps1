# ChatGPT desktop (MSIX package OpenAI.Codex) launcher:
#   1. Persistently enable the built-in Chinese UI (statsig layer 72216192).
#   2. Cut startup time by black-holing GFW-poisoned domains (see blocked-hosts.txt).
#
# How the i18n switch works: the desktop app has no official language setting.
# Chinese is gated behind `enable_i18n` in a statsig experiment layer; the
# server-side rollout overrides the local cache, so cache-only patches get
# reverted whenever the machine is online. We therefore launch the app with
# Chromium --host-rules that make the statsig endpoints unreachable, then seed
# the local cache with enable_i18n=true via CDP and reload.
param(
    [switch]$VerifyOnly
)

$ErrorActionPreference = 'Stop'
$layerName = '72216192'

# Domains whose DNS answers are poisoned to black-hole IPs: the TCP handshake
# never fails fast, it hangs until timeout (6s+ each; the app fires many in
# parallel at startup -> tens of seconds of white screen). Mapping them to
# 127.0.0.1:9 fails instantly (ECONNREFUSED), same as being offline.
# ONLY map "needed but unreachable here" domains. Static/CDN domains
# (cdn.oaistatic.com, persistent.oaistatic.com, cdn.openai.com ...) MUST be
# kept reachable or the app renders a blank window.
# Extra domains can be appended in blocked-hosts.txt (one per line, # comments).
$blockedHosts = @(
    'api.oaistatsig.com',      # statsig rollout (blocking lets the local Chinese cache win)
    'statsigcdn.openai.com',
    'api.openai.com',           # model API (we use a custom provider instead)
    'chatgpt.com',             # account/session/A-B endpoints
    'api.chatgpt.com',
    'ab.chatgpt.com',
    'desktop.chatgpt.com',      # desktop update check (updates come from the Store)
    'chat.openai.com',          # legacy domain, still probed
    'learn.chatgpt.com'
)
$extraFile = Join-Path $PSScriptRoot 'blocked-hosts.txt'
if (Test-Path $extraFile) {
    Get-Content -LiteralPath $extraFile | ForEach-Object {
        $h = $_.Trim()
        if ($h -and -not $h.StartsWith('#') -and $blockedHosts -notcontains $h) { $blockedHosts += $h }
    }
}
$blocked = (($blockedHosts | ForEach-Object { "MAP $_ 127.0.0.1:9" }) -join ', ')

function Write-Step([string]$m) { Write-Host "[chatgpt-cn] $m" }

function Stop-Codex {
    $pat = '^(ChatGPT|Codex|codex-command-runner|codex-windows-sandbox-service|codex-code-mode-host)(\.exe)?$'
    Get-CimInstance Win32_Process | Where-Object { $_.Name -match $pat } | ForEach-Object {
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
    }
    $deadline = (Get-Date).AddSeconds(10)
    do {
        Start-Sleep -Milliseconds 250
        $left = @(Get-CimInstance Win32_Process | Where-Object { $_.Name -match $pat })
        # the sandbox helper service often survives with elevated rights; harmless for relaunch
        $blocking = @($left | Where-Object { $_.Name -notmatch '^codex-windows-sandbox-service' })
    } while ($blocking.Count -gt 0 -and (Get-Date) -lt $deadline)
    if ($blocking.Count -gt 0) { throw 'ChatGPT/Codex processes did not exit. Quit them fully (incl. tray icon) and retry.' }
    if ($left.Count -gt 0) { Write-Step ('note: sandbox helper still running (PID ' + (($left | ForEach-Object { $_.ProcessId }) -join ',') + '), harmless') }
}

function Find-FreePort {
    foreach ($p in 9230..9270) {
        $l = $null
        try {
            $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $p)
            $l.Start(); return $p
        } catch { continue } finally { if ($l) { $l.Stop() } }
    }
    throw 'no free debug port in 9230-9270'
}

function Start-App([int]$DebugPort) {
    # MSIX-packaged apps ignore command-line arguments when launched normally,
    # so we go through the ActivationManager COM interface (same as the Store).
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace CodexCn {
    public static class Act {
        private const uint CLSCTX_LOCAL_SERVER = 0x4;
        [DllImport("ole32.dll")]
        private static extern int CoCreateInstance(ref Guid rclsid, IntPtr pUnkOuter, uint dwClsContext, ref Guid riid, out IntPtr ppv);
        [UnmanagedFunctionPointer(CallingConvention.Winapi)]
        private delegate int ActivateApplicationDelegate(IntPtr self, [MarshalAs(UnmanagedType.LPWStr)] string appUserModelId, [MarshalAs(UnmanagedType.LPWStr)] string arguments, int options, out uint processId);
        public static int Activate(string aumid, string arguments, out uint processId) {
            Guid clsid = new Guid("45BA127D-10A8-46EA-8AB7-56EA9078943C");
            Guid iid = new Guid("2e941141-7f97-4756-ba1d-9decde894a3d");
            IntPtr mgr;
            int hr = CoCreateInstance(ref clsid, IntPtr.Zero, CLSCTX_LOCAL_SERVER, ref iid, out mgr);
            if (hr < 0) { processId = 0; return hr; }
            try {
                IntPtr vt = Marshal.ReadIntPtr(mgr);
                IntPtr fnp = Marshal.ReadIntPtr(vt, 3 * IntPtr.Size);
                var fn = (ActivateApplicationDelegate)Marshal.GetDelegateForFunctionPointer(fnp, typeof(ActivateApplicationDelegate));
                return fn(mgr, aumid, arguments, 0, out processId);
            } finally { Marshal.Release(mgr); }
        }
    }
}
'@ -ErrorAction SilentlyContinue
    $pkg = Get-AppxPackage -Name OpenAI.Codex | Sort-Object Version -Descending | Select-Object -First 1
    if (-not $pkg) { throw 'OpenAI.Codex is not installed (install the ChatGPT/Codex desktop app from the Microsoft Store first)' }
    [xml]$mf = Get-Content -Raw -LiteralPath (Join-Path $pkg.InstallLocation 'AppxManifest.xml')
    $app = @($mf.Package.Applications.Application) | Where-Object { $_.Id -eq 'App' } | Select-Object -First 1
    $aumid = "$($pkg.PackageFamilyName)!$($app.Id)"
    $arguments = "--host-rules=`"$blocked`" --remote-debugging-port=$DebugPort --remote-allow-origins=http://127.0.0.1:$DebugPort"
    [uint32]$procId = 0
    $hr = [CodexCn.Act]::Activate($aumid, $arguments, [ref]$procId)
    if ($hr -lt 0) { throw ('app activation failed HRESULT=0x{0:X8}' -f $hr) }
}

# ---------- CDP ----------
$script:ws = $null
$script:msgId = 0
function Connect-Cdp([int]$Port, [int]$TimeoutSec = 120) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            $list = Invoke-RestMethod "http://127.0.0.1:$Port/json/list" -TimeoutSec 2
            $t = $list | Where-Object { $_.type -eq 'page' -and $_.url -like 'app://-/index.html*' } | Select-Object -First 1
            if ($t) {
                $ws = [System.Net.WebSockets.ClientWebSocket]::new()
                $ws.Options.Proxy = $null
                $cts = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(120))
                [void]$ws.ConnectAsync([Uri]$t.webSocketDebuggerUrl, $cts.Token).GetAwaiter().GetResult()
                $script:ws = $ws
                return
            }
        } catch { }
        Start-Sleep -Milliseconds 500
    }
    throw 'timed out waiting for the debug endpoint'
}
function Eval-Js([string]$Expression) {
    $script:msgId++
    $id = $script:msgId
    $payload = @{ id=$id; method='Runtime.evaluate'; params=@{ expression=$Expression; awaitPromise=$true; returnByValue=$true } } | ConvertTo-Json -Depth 10 -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($payload)
    [void]$script:ws.SendAsync([ArraySegment[byte]]::new($bytes), [System.Net.WebSockets.WebSocketMessageType]::Text, $true, [Threading.CancellationToken]::None).GetAwaiter().GetResult()
    $buf = [byte[]]::new(2000000)
    $sb = [Text.StringBuilder]::new()
    while ($true) {
        $res = $script:ws.ReceiveAsync([ArraySegment[byte]]::new($buf), [Threading.CancellationToken]::None).GetAwaiter().GetResult()
        if ($res.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) { throw 'CDP connection closed' }
        [void]$sb.Append([Text.Encoding]::UTF8.GetString($buf, 0, $res.Count))
        if ($res.EndOfMessage) {
            $msg = $sb.ToString() | ConvertFrom-Json
            if ($msg.id -eq $id) {
                if ($msg.PSObject.Properties['result'] -and $msg.result.PSObject.Properties['result']) { return $msg.result.result.value }
                return $null
            }
            [void]$sb.Clear()
        }
    }
}

$probeJs = @"
(()=>{const r=window.__STATSIG__||globalThis.__STATSIG__;const c=r&&(r.firstInstance||(typeof r.instance==='function'?r.instance():null));if(!c)return JSON.stringify({ready:false});const L=c.getLayer&&c.getLayer('$layerName',{disableExposureLog:true});return JSON.stringify({ready:true,status:c.loadingStatus,i18n:L?(L.get('enable_i18n')??null):null,src:L?(L.get('locale_source')??null):null,lang:document.documentElement.lang,text:(document.getElementById('root')?.textContent||'').slice(0,80)})})()
"@

$patchJs = @"
(()=>{try{
const r=window.__STATSIG__||globalThis.__STATSIG__;const c=r&&(r.firstInstance||(typeof r.instance==='function'?r.instance():null));
if(!c)return JSON.stringify({ok:false,why:'statsig-client-missing'});
const ctx=c.getContext();const key=String(c.dataAdapter._getCacheKey(ctx.user));const raw=localStorage.getItem(key);
let wrapper,payload,dataWasString=true;
if(raw){wrapper=JSON.parse(raw);dataWasString=typeof wrapper.data==='string';payload=dataWasString?JSON.parse(wrapper.data):wrapper.data;}
else{wrapper={source:'Bootstrap'};payload={has_updates:true,response_format:'init-v2',time:Date.now(),feature_gates:{},dynamic_configs:{},layer_configs:{},values:{},param_stores:{},sdk_flags:{},exposures:{}};}
payload.values=payload.values||{};payload.layer_configs=payload.layer_configs||{};
let i=0;while(Object.prototype.hasOwnProperty.call(payload.values,String(i)))i++;
payload.values[String(i)]={enable_i18n:true,locale_source:'SYSTEM'};
payload.layer_configs['$layerName']={v:String(i),r:'chatgpt-cn',s:[],is_device_based:true};
payload.has_updates=true;
wrapper.data=dataWasString?JSON.stringify(payload):payload;wrapper.receivedAt=Date.now();
localStorage.setItem(key,JSON.stringify(wrapper));
return JSON.stringify({ok:true,key:key,hadCache:raw!==null});
}catch(e){return JSON.stringify({ok:false,why:String(e)})}})()
"@

# ---------- main ----------
if ($VerifyOnly) {
    $port = 9240
    Connect-Cdp -Port $port -TimeoutSec 10
    Write-Host (Eval-Js $probeJs)
    $script:ws.Dispose()
    return
}

# Self-heal: rebuild ~/.codex config if missing, normalize hooks, pin catalog path.
try {
    $fixer = Join-Path $PSScriptRoot 'codex-config-fix.py'
    $python = (Get-Command python -ErrorAction SilentlyContinue)
    if ((Test-Path $fixer) -and $python) {
        $env:PYTHONIOENCODING = 'utf-8'
        $out = & $python.Source $fixer 2>&1
        if ($LASTEXITCODE -eq 1) {
            Write-Step 'config.toml fixed/rebuilt:'
            $out | Where-Object { $_ -match '->|rebuilt|fixed|normalized' } | ForEach-Object { Write-Step ('  ' + $_ ) }
        } elseif ($LASTEXITCODE -ne 0) {
            Write-Step ('warning: config fix failed: ' + ($out -join ' '))
        }
    }
} catch { Write-Step ('warning: config fix errored: ' + $_.Exception.Message) }

Write-Step 'Stopping running ChatGPT/Codex ...'
Stop-Codex

$port = Find-FreePort
Write-Step "Starting ChatGPT desktop (statsig blocked, debug port $port)..."
Start-App -DebugPort $port
Connect-Cdp -Port $port -TimeoutSec 180

Write-Step 'Waiting for the statsig client (first run may take 30-60s)...'
$state = $null
$deadline = (Get-Date).AddSeconds(180)
$needsPatch = $true
while ((Get-Date) -lt $deadline) {
    try { $js = Eval-Js $probeJs; if ($js) { $state = $js | ConvertFrom-Json } } catch { }
    if ($state -and $state.ready) {
        if ($state.i18n -eq $true) { $needsPatch = $false; break }
        if ($state.status -eq 'Ready') { break }
    }
    Start-Sleep -Seconds 2
}

if ($needsPatch) {
    Write-Step 'Seeding the i18n switch into the local cache ...'
    $res = Eval-Js $patchJs
    Write-Step "patch: $res"
    [void](Eval-Js 'location.reload(); "reloading"')
    Start-Sleep -Seconds 8
    $state = $null
    $deadline = (Get-Date).AddSeconds(150)
    while ((Get-Date) -lt $deadline) {
        try { $js = Eval-Js $probeJs; if ($js) { $state = $js | ConvertFrom-Json } } catch { }
        if ($state -and $state.ready -and $state.status -eq 'Ready') { break }
        Start-Sleep -Seconds 2
    }
}

# Wait for actual render completion (statsig timeout fallback ~60s)
$deadline = (Get-Date).AddSeconds(120)
while ((Get-Date) -lt $deadline) {
    if ($state -and $state.status -eq 'Ready' -and $state.text) { break }
    try { $js = Eval-Js $probeJs; if ($js) { $state = $js | ConvertFrom-Json } } catch { }
    Start-Sleep -Seconds 2
}

if ($state -and $state.i18n -eq $true) {
    Write-Step "Done: Chinese enabled (lang=$($state.lang))"
} else {
    Write-Step "warning: i18n switch not confirmed (i18n=$($state.i18n), status=$($state.status)); UI may still be English"
}

$script:ws.Dispose()
