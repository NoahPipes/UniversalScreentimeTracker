#Requires -Version 5.1
<#
  Screentime agent for Windows.

  Every few seconds it records which app is in the foreground, skipping time when the PC is
  idle (no keyboard/mouse input for 5 minutes) or locked. Running daily totals per app are kept
  in %LOCALAPPDATA%\ScreentimeAgent\state.json and uploaded every 10 minutes.

  Installed by install.ps1 as a per-user scheduled task that starts hidden at logon.
#>

# Run it by hand with -Console to see what it's doing (and any error) in the window:
#   powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\ScreentimeAgent\agent.ps1" -Console
param([switch]$Console)

$ErrorActionPreference = 'Stop'

$Root       = Join-Path $env:LOCALAPPDATA 'ScreentimeAgent'
$ConfigPath = Join-Path $Root 'config.json'
$StatePath  = Join-Path $Root 'state.json'
$LogPath    = Join-Path $Root 'agent.log'

$TickSeconds    = 5
$IdleLimitMs    = 5 * 60 * 1000
$SyncEvery      = [TimeSpan]::FromMinutes(10)
$SaveEvery      = [TimeSpan]::FromMinutes(1)
$KeepDays       = 3
$IgnoredProcs   = @('LockApp', 'Idle', 'ScreenClippingHost')

if (-not (Test-Path $Root)) { New-Item -ItemType Directory -Path $Root -Force | Out-Null }

function Write-Log([string]$msg) {
    $line = "{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $msg
    if ($Console) { Write-Host $line }
    try {
        if ((Test-Path $LogPath) -and (Get-Item $LogPath).Length -gt 512KB) {
            Move-Item $LogPath "$LogPath.old" -Force
        }
        Add-Content -Path $LogPath -Value $line
    } catch { }
}

# Any error that would otherwise kill the agent silently (hidden window, no console) gets logged.
trap {
    Write-Log "FATAL: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
    exit 1
}

Write-Log "launching (pid $PID)"

# Only one copy per user session.
$mutex = New-Object System.Threading.Mutex($false, 'Local\ScreentimeAgent')
if (-not $mutex.WaitOne(0)) { Write-Log "another agent is already running, exiting"; exit 0 }

Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;

public static class StNative {
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr parent, EnumProc cb, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO lii);

    public static uint IdleMs() {
        LASTINPUTINFO l = new LASTINPUTINFO();
        l.cbSize = (uint)Marshal.SizeOf(l);
        if (!GetLastInputInfo(ref l)) return 0;
        return unchecked((uint)Environment.TickCount - l.dwTime);
    }

    // PID of the foreground app. Store/UWP apps are hosted in ApplicationFrameHost,
    // so look through its child windows for the real app process.
    public static uint ForegroundPid() {
        IntPtr h = GetForegroundWindow();
        if (h == IntPtr.Zero) return 0;
        uint pid;
        GetWindowThreadProcessId(h, out pid);
        try {
            Process p = Process.GetProcessById((int)pid);
            if (p.ProcessName == "ApplicationFrameHost") {
                uint found = 0;
                EnumChildWindows(h, delegate(IntPtr c, IntPtr l) {
                    uint cp;
                    GetWindowThreadProcessId(c, out cp);
                    if (cp != pid) { found = cp; return false; }
                    return true;
                }, IntPtr.Zero);
                if (found != 0) return found;
            }
        } catch { }
        return pid;
    }
}
'@

# ---------- config & state ----------

if (-not (Test-Path $ConfigPath)) { Write-Log "missing $ConfigPath, exiting"; exit 1 }
$Config = Get-Content $ConfigPath -Raw | ConvertFrom-Json
$Server = $Config.server.TrimEnd('/')
$Token  = $Config.token

# $State: @{ days = @{ 'yyyy-MM-dd' = @{ apps = @{ exeName = @{ name; seconds } }; hours = double[24] } }; lastSyncedDay }
# Use [type[]]::new() for arrays that get serialized: PowerShell 5.1 turns a New-Object array
# into {"value":[...],"Count":24} in ConvertTo-Json, which the server rejects.
function New-Day { return @{ apps = @{}; hours = [double[]]::new(24) } }

function Load-State {
    $s = @{ days = @{}; lastSyncedDay = $null }
    if (Test-Path $StatePath) {
        try {
            $raw = Get-Content $StatePath -Raw | ConvertFrom-Json
            $s.lastSyncedDay = $raw.lastSyncedDay
            foreach ($d in $raw.days.PSObject.Properties) {
                $day = New-Day
                if ($d.Value.apps) {
                    foreach ($a in $d.Value.apps.PSObject.Properties) {
                        $day.apps[$a.Name] = @{ name = [string]$a.Value.name; seconds = [double]$a.Value.seconds }
                    }
                }
                $hours = $d.Value.hours
                if ($hours.value) { $hours = $hours.value }   # wrapped form saved by older versions
                if ($hours -and @($hours).Count -eq 24) {
                    for ($i = 0; $i -lt 24; $i++) { $day.hours[$i] = [double]$hours[$i] }
                }
                $s.days[$d.Name] = $day
            }
        } catch { Write-Log "could not read state, starting fresh: $_" }
    }
    return $s
}

function Save-State {
    $tmp = "$StatePath.tmp"
    ConvertTo-Json -InputObject $State -Depth 6 -Compress | Set-Content -Path $tmp -Encoding UTF8
    Move-Item $tmp $StatePath -Force
}

function Prune-State {
    $cutoff = (Get-Date).Date.AddDays(-($KeepDays - 1)).ToString('yyyy-MM-dd')
    foreach ($k in @($State.days.Keys)) { if ($k -lt $cutoff) { $State.days.Remove($k) } }
}

# ---------- tracking ----------

$NameCache = @{}
function Get-FriendlyName($proc) {
    $key = $proc.ProcessName
    if ($NameCache.ContainsKey($key)) { return $NameCache[$key] }
    $name = $null
    try { $name = $proc.MainModule.FileVersionInfo.FileDescription } catch { }
    if ([string]::IsNullOrWhiteSpace($name)) { $name = $key }
    $name = $name.Trim()
    $NameCache[$key] = $name
    return $name
}

function Add-ForegroundTime([double]$seconds) {
    if ([StNative]::IdleMs() -ge $IdleLimitMs) { return }
    $procId = [StNative]::ForegroundPid()
    if ($procId -eq 0) { return }
    $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
    if (-not $proc -or $IgnoredProcs -contains $proc.ProcessName) { return }

    $now = Get-Date
    $day = $now.ToString('yyyy-MM-dd')
    if (-not $State.days.ContainsKey($day)) { $State.days[$day] = New-Day }
    $State.days[$day].hours[$now.Hour] += $seconds
    $apps = $State.days[$day].apps
    $id = $proc.ProcessName.ToLowerInvariant()
    if (-not $apps.ContainsKey($id)) { $apps[$id] = @{ name = (Get-FriendlyName $proc); seconds = 0.0 } }
    $apps[$id].seconds += $seconds
}

# ---------- upload ----------

function Sync-Usage {
    $today = (Get-Date).ToString('yyyy-MM-dd')
    $yesterday = (Get-Date).Date.AddDays(-1).ToString('yyyy-MM-dd')
    $sendDays = @($today)
    # Send yesterday's final totals once after midnight.
    if ($State.lastSyncedDay -ne $today -and $State.days.ContainsKey($yesterday)) { $sendDays = @($yesterday, $today) }

    $days = New-Object System.Collections.Generic.List[object]
    foreach ($d in $sendDays) {
        $apps = New-Object System.Collections.Generic.List[object]
        $hours = [int[]]::new(24)
        if ($State.days.ContainsKey($d)) {
            foreach ($kv in $State.days[$d].apps.GetEnumerator()) {
                $sec = [math]::Round($kv.Value.seconds)
                if ($sec -ge 1) { $apps.Add(@{ id = $kv.Key; name = $kv.Value.name; seconds = [int]$sec }) }
            }
            for ($i = 0; $i -lt 24; $i++) { $hours[$i] = [int][math]::Min(3600, [math]::Round($State.days[$d].hours[$i])) }
        }
        $days.Add(@{ day = $d; apps = $apps.ToArray(); hours = $hours })
    }
    $body = ConvertTo-Json -InputObject @{ days = $days.ToArray() } -Depth 6 -Compress

    try {
        Invoke-RestMethod -Method Post -Uri "$Server/api/ingest" -TimeoutSec 30 `
            -Headers @{ Authorization = "Bearer $Token" } -ContentType 'application/json; charset=utf-8' `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
        $State.lastSyncedDay = $today
        Write-Log "synced ($($apps.Count) apps)"
        return $true
    } catch {
        # ErrorDetails holds the response body, e.g. {"error":"hours must have 24 entries"}.
        $detail = ''
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
            $detail = ($_.ErrorDetails.Message -replace '\s+', ' ').Trim()
            if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) + '...' }
            $detail = " - server said: $detail"
        }
        Write-Log "upload failed: $($_.Exception.Message)$detail"
        return $false
    }
}

# ---------- main loop ----------

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$State = Load-State
Write-Log "agent started (pid $PID)"

$clock = [System.Diagnostics.Stopwatch]::StartNew()
$lastTick = $clock.Elapsed
$lastSync = [TimeSpan]::Zero - $SyncEvery   # sync soon after start
$lastSave = [TimeSpan]::Zero
$tick = 0
if ($Console) { Write-Host 'Console mode: showing what the agent sees every 30 s. Press Ctrl+C to stop.' }

while ($true) {
    Start-Sleep -Seconds $TickSeconds
    $tick++
    $now = $clock.Elapsed
    # Cap each step so time spent asleep/hibernated is never counted.
    $step = [math]::Min(($now - $lastTick).TotalSeconds, $TickSeconds * 2)
    $lastTick = $now

    try { Add-ForegroundTime $step } catch { Write-Log "track error: $_" }

    if ($Console -and ($tick % 6 -eq 0)) {
        $fg = $null
        $fgPid = [StNative]::ForegroundPid()
        if ($fgPid -ne 0) { $fg = Get-Process -Id $fgPid -ErrorAction SilentlyContinue }
        $k = (Get-Date).ToString('yyyy-MM-dd')
        $trackedToday = 0
        if ($State.days.ContainsKey($k)) { foreach ($a in $State.days[$k].apps.Values) { $trackedToday += $a.seconds } }
        $fgName = '(none)'
        if ($fg) { $fgName = $fg.ProcessName }
        Write-Host ("  foreground: {0}   idle: {1}s   tracked today: {2} min" -f $fgName, [int]([StNative]::IdleMs() / 1000), [int]($trackedToday / 60))
    }

    if ($now - $lastSync -ge $SyncEvery) {
        $lastSync = $now
        $lastSave = $now
        try {
            Prune-State
            $ok = Sync-Usage
            Save-State
            # Network often isn't up yet right after logon or wake: retry in 30 s instead of waiting 10 min.
            if (-not $ok) { $lastSync = $now - $SyncEvery + [TimeSpan]::FromSeconds(30) }
        } catch { Write-Log "sync error: $_" }
    } elseif ($now - $lastSave -ge $SaveEvery) {
        # Save locally every minute so a shutdown loses at most a minute of tracking.
        $lastSave = $now
        try { Save-State } catch { Write-Log "save error: $_" }
    }
}
