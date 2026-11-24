#Requires -Version 5.1
<#
  Installs the screentime agent for the current Windows user. No admin rights needed.

    powershell -ExecutionPolicy Bypass -File .\install.ps1 -Token st_xxxxxxxx

  It copies agent.ps1 to %LOCALAPPDATA%\ScreentimeAgent and registers a scheduled task
  named "ScreentimeAgent" that starts it hidden at logon and restarts it if it stops.
  Remove it with uninstall.ps1.
#>
param(
    [Parameter(Mandatory = $true)][string]$Token,
    [string]$Server = 'https://screentime.noahpipes.dev'
)
$ErrorActionPreference = 'Stop'

$Root = Join-Path $env:LOCALAPPDATA 'ScreentimeAgent'
$TaskName = 'ScreentimeAgent'
New-Item -ItemType Directory -Path $Root -Force | Out-Null

# Re-running this to update: stop the agent that's running now so the new one replaces it.
if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
}
Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
    Where-Object { $_.CommandLine -like '*ScreentimeAgent\agent.ps1*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

Copy-Item (Join-Path $PSScriptRoot 'agent.ps1') (Join-Path $Root 'agent.ps1') -Force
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

# conhost --headless runs PowerShell with no console window at all.
$agent = Join-Path $Root 'agent.ps1'
$action = New-ScheduledTaskAction -Execute "$env:WINDIR\System32\conhost.exe" `
    -Argument "--headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$agent`""
$user = "$env:USERDOMAIN\$env:USERNAME"
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal `
    -Description "Uploads app usage time to $Server for screentime accountability. Files in $Root." -Force | Out-Null
Start-ScheduledTask -TaskName $TaskName

Write-Host "Installed. The agent is running in the background and starts at every logon."
Write-Host "Data and log: $Root"
