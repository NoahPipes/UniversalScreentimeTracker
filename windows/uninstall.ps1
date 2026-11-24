#Requires -Version 5.1
# Stops and removes the screentime agent for the current user.
#   powershell -ExecutionPolicy Bypass -File .\uninstall.ps1
$TaskName = 'ScreentimeAgent'
$Root = Join-Path $env:LOCALAPPDATA 'ScreentimeAgent'

if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}
# Stop any agent still running from the task.
Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
    Where-Object { $_.CommandLine -like '*ScreentimeAgent\agent.ps1*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

Remove-Item $Root -Recurse -Force -ErrorAction SilentlyContinue
Write-Host 'Screentime agent removed.'
