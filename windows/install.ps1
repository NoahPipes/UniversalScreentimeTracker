#Requires -Version 5.1
<#
  Installs the screentime agent for the current Windows user. No admin rights needed.

    powershell -ExecutionPolicy Bypass -File .\install.ps1 -Token st_xxxxxxxx

  It copies agent.ps1 to %LOCALAPPDATA%\ScreentimeAgent and registers a scheduled task
  named "ScreentimeAgent" that starts it hidden at logon and restarts it if it stops.
  It then waits for the agent to start and tells you if it didn't.
  Remove it with uninstall.ps1.
#>
param(
    [Parameter(Mandatory = $true)][string]$Token,
    [string]$Server = 'https://screentime.noahpipes.dev'
)
$ErrorActionPreference = 'Stop'

$Root = Join-Path $env:LOCALAPPDATA 'ScreentimeAgent'
$TaskName = 'ScreentimeAgent'
$agent = Join-Path $Root 'agent.ps1'
$logPath = Join-Path $Root 'agent.log'
$psExe = "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe"
$psArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$agent`""
$user = "$env:USERDOMAIN\$env:USERNAME"
New-Item -ItemType Directory -Path $Root -Force | Out-Null

function Stop-Agent {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    }
    Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
        Where-Object { $_.CommandLine -like '*ScreentimeAgent\agent.ps1*' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function Register-Agent([bool]$headless) {
    if ($headless) {
        # conhost --headless runs PowerShell with no console window at all.
        $action = New-ScheduledTaskAction -Execute "$env:WINDIR\System32\conhost.exe" -Argument "--headless `"$psExe`" $psArgs"
    } else {
        # Fallback: plain PowerShell; a window may flash briefly at logon.
        $action = New-ScheduledTaskAction -Execute $psExe -Argument $psArgs
    }
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal `
        -Description "Uploads app usage time to $Server for screentime accountability. Files in $Root." -Force | Out-Null
}

# Starts the task and waits up to 30 s for the agent to write "agent started" to its log.
function Start-AndCheck {
    $before = 0
    if (Test-Path $logPath) { $before = @(Get-Content $logPath).Count }
    Start-ScheduledTask -TaskName $TaskName
    $script:newLines = @()
    for ($i = 0; $i -lt 15; $i++) {
        Start-Sleep -Seconds 2
        try { if (Test-Path $logPath) { $script:newLines = @(Get-Content $logPath | Select-Object -Skip $before) } } catch { }
        if (@($script:newLines | Where-Object { $_ -match 'agent started' }).Count -gt 0) { return $true }
    }
    return $false
}

Stop-Agent
Copy-Item (Join-Path $PSScriptRoot 'agent.ps1') $agent -Force
@{ server = $Server.TrimEnd('/'); token = $Token.Trim() } | ConvertTo-Json | Set-Content (Join-Path $Root 'config.json') -Encoding UTF8

# Quick check that the server accepts this token before installing.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
try {
    Invoke-RestMethod -Method Post -Uri "$($Server.TrimEnd('/'))/api/ingest" -Headers @{ Authorization = "Bearer $($Token.Trim())" } `
        -ContentType 'application/json' -Body '{"days":[]}' -TimeoutSec 30 | Out-Null
    Write-Host 'Server accepted the device token.'
} catch {
    Write-Warning "Could not verify the token with $Server ($($_.Exception.Message)). Installing anyway; check agent.log if nothing shows up."
}

Register-Agent $true
Write-Host 'Starting the agent (up to 30 seconds)...'
$ok = Start-AndCheck

if (-not $ok) {
    Write-Warning 'The agent did not start with the hidden launcher. Trying plain hidden PowerShell instead...'
    Stop-Agent
    Register-Agent $false
    $ok = Start-AndCheck
}

Write-Host ''
if ($ok) {
    Write-Host 'The agent is running in the background and will start at every logon.' -ForegroundColor Green
    $script:newLines | ForEach-Object { Write-Host "  $_" }
    Write-Host 'Your PC should show up on the dashboard within about 10 minutes.'
} else {
    Write-Host 'The agent did NOT start.' -ForegroundColor Red
    $info = Get-ScheduledTask -TaskName $TaskName | Get-ScheduledTaskInfo
    Write-Host "Scheduled task last result: $($info.LastTaskResult)"
    if ($script:newLines.Count -gt 0) { Write-Host 'Log:'; $script:newLines | ForEach-Object { Write-Host "  $_" } }
    else { Write-Host "Nothing was written to $logPath." }
    Write-Host ''
    Write-Host 'To see the actual error, run the agent in this window and copy what it prints:'
    Write-Host "  powershell -ExecutionPolicy Bypass -File `"$agent`" -Console"
}
Write-Host "Data and log: $Root"
