<#
.SYNOPSIS
  Schedules the nightly database backup on this Windows server (ADR-0051). Run elevated; safe to run again.

.DESCRIPTION
  - writes MFI_HOME\config\backup.env (no secrets: the password is in config\backup.pgpass, which you
    write from the secret store in PostgreSQL's pgpass format: localhost:5432:mfi:mfi_backup:<password>)
  - restricts the backup folder, backup.env and backup.pgpass to Administrators and SYSTEM
  - registers the scheduled task "Technopick MFI backup": daily, as SYSTEM, running the active release's
    Backup-MfiDatabase.ps1 with those settings; one run at a time, at most 4 hours, started late if the
    server was off at the time; each run's log in logs\backup\
  The backup folder must not be the only copy: copy it off the server every day (runbook).

.EXAMPLE
  .\Register-MfiBackupTask.ps1 -BackupDir E:\mfi-backups -At 01:30 -KeepDays 30 `
     -MetricsFile 'C:\Program Files\windows_exporter\textfile_inputs\mfi_backup.prom' `
     -GpgRecipient backups@kilimo.co.ke -GpgExe 'C:\Program Files (x86)\GnuPG\bin\gpg.exe' -GpgHome C:\Technopick\MFI\config\gnupg
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $BackupDir,
    [ValidatePattern('^([01][0-9]|2[0-3]):[0-5][0-9]$')] [string] $At = '01:30',
    [ValidateRange(1, 3650)] [int] $KeepDays = 30,
    [string] $PgBin = 'C:\Program Files\PostgreSQL\17\bin',
    [string] $Database = 'mfi',
    [string] $MetricsFile = '',
    [string] $GpgRecipient = '',
    [string] $GpgExe = '',
    [string] $GpgHome = '',
    # normally the active release's script; a drill may name another copy
    [string] $ScriptPath = ''
)
. (Join-Path $PSScriptRoot 'MfiCommon.ps1')
Assert-MfiAdministrator
$mfiHome = Get-MfiHome
if (-not $ScriptPath) {
    if (-not (Get-MfiCurrentVersion $mfiHome)) { throw 'activate a release first: the task runs the active release''s backup script' }
    $ScriptPath = Join-Path $mfiHome 'current\scripts\powershell\Backup-MfiDatabase.ps1'
}
if (-not (Test-Path -LiteralPath $ScriptPath)) { throw "$ScriptPath not found" }
foreach ($d in @('', 'config')) {
    $p = Join-Path $mfiHome $d
    if (-not (Test-Path -LiteralPath $p)) { throw "$p does not exist: prepare the host first (Initialize-MfiHost.ps1)" }
}
if (-not (Test-Path -LiteralPath (Join-Path $PgBin 'pg_dump.exe'))) { throw "pg_dump.exe not found in $PgBin" }
$pgpass = Join-Path $mfiHome 'config\backup.pgpass'
if (-not (Test-Path -LiteralPath $pgpass)) {
    throw "write $pgpass first (localhost:5432:$($Database):mfi_backup:<password from the secret store>)"
}
if ($GpgRecipient -and -not $GpgExe) { throw 'with -GpgRecipient, give -GpgExe (and -GpgHome holding the public key)' }

if (-not (Test-Path -LiteralPath $BackupDir)) { New-Item -ItemType Directory -Path $BackupDir | Out-Null }
Set-MfiAcl $BackupDir
$logDir = Join-Path $mfiHome 'logs\backup'
if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir | Out-Null }
Set-MfiAcl $logDir

$settings = @(
    '# Written by Register-MfiBackupTask.ps1 (ADR-0051). No secrets: the password is in backup.pgpass.',
    'PGHOST=localhost', 'PGPORT=5432', 'PGUSER=mfi_backup', "PGDATABASE=$Database", "PGPASSFILE=$pgpass",
    "MFI_PG_BIN=$PgBin", "MFI_BACKUP_DIR=$BackupDir", "MFI_BACKUP_KEEP_DAYS=$KeepDays", "MFI_BACKUP_LOG_DIR=$logDir")
if ($MetricsFile) { $settings += "MFI_BACKUP_METRICS_FILE=$MetricsFile" }
if ($GpgRecipient) { $settings += @("MFI_BACKUP_GPG_RECIPIENT=$GpgRecipient", "MFI_GPG_EXE=$GpgExe") }
if ($GpgHome) { $settings += "MFI_BACKUP_GPG_HOME=$GpgHome" }
$envFile = Join-Path $mfiHome 'config\backup.env'
[System.IO.File]::WriteAllText($envFile, (($settings -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
Set-MfiConfigAcl $mfiHome

$script = $ScriptPath
$action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`" -SettingsFile `"$envFile`""
$trigger = New-ScheduledTaskTrigger -Daily -At $At
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$options = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 4) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName 'Technopick MFI backup' -TaskPath '\Technopick\' -Action $action -Trigger $trigger `
    -Principal $principal -Settings $options -Description 'Nightly backup of the core banking database (ADR-0051)' -Force | Out-Null
Write-MfiLog "scheduled: \Technopick\Technopick MFI backup, daily at $At as SYSTEM, into $BackupDir (kept $KeepDays days)"
Write-MfiLog 'run it now once to check: Start-ScheduledTask -TaskPath \Technopick\ -TaskName "Technopick MFI backup"'
