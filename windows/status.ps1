#Requires -Version 5.1
<#
  Shows whether the screentime agent is installed, running and syncing.
    powershell -ExecutionPolicy Bypass -File .\status.ps1
#>
$TaskName = 'ScreentimeAgent'
$Root = Join-Path $env:LOCALAPPDATA 'ScreentimeAgent'

$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if (-not $task) {
    Write-Host "Task '$TaskName' is not installed. Run install.ps1." -ForegroundColor Yellow
    return
}
$info = $task | Get-ScheduledTaskInfo
$hint = switch ($info.LastTaskResult) {
    0       { 'ok' }
    267009  { 'task is currently running' }
    267011  { 'task has never run' }
    default { 'error code' }
}
$procs = @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
    Where-Object { $_.CommandLine -like '*ScreentimeAgent\agent.ps1*' })

Write-Host ''
Write-Host "Task state:      $($task.State)"
Write-Host "Last run:        $($info.LastRunTime)"
Write-Host "Last result:     $($info.LastTaskResult) ($hint)"
if ($procs.Count -gt 0) {
    Write-Host "Agent process:   running (pid $(($procs | ForEach-Object { $_.ProcessId }) -join ', '))" -ForegroundColor Green
} else {
    Write-Host 'Agent process:   NOT running' -ForegroundColor Red
}

$statePath = Join-Path $Root 'state.json'
if (Test-Path $statePath) {
    $age = [int]((Get-Date) - (Get-Item $statePath).LastWriteTime).TotalMinutes
    Write-Host "state.json:      saved $age min ago (a running agent saves every minute)"
} else {
    Write-Host 'state.json:      not created yet'
}

$configPath = Join-Path $Root 'config.json'
if (Test-Path $configPath) {
    $server = (Get-Content $configPath -Raw | ConvertFrom-Json).server
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Invoke-RestMethod -Uri "$server/api/health" -TimeoutSec 15 | Out-Null
        Write-Host "Server:          $server reachable" -ForegroundColor Green
    } catch {
        Write-Host "Server:          $server NOT reachable ($($_.Exception.Message))" -ForegroundColor Red
    }
} else {
    Write-Host "config.json:     missing in $Root" -ForegroundColor Red
}

$logPath = Join-Path $Root 'agent.log'
Write-Host ''
if (Test-Path $logPath) {
    Write-Host 'Last log lines:'
    Get-Content $logPath -Tail 15 | ForEach-Object { Write-Host "  $_" }
} else {
    Write-Host 'No agent.log yet: the agent has never started on this account.'
}
