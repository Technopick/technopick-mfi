<#
.SYNOPSIS
  One-time preparation of a Windows Server for Technopick MFI releases (ADR-0050). Run elevated.

.DESCRIPTION
  Safe to run again: creates only what is missing and never overwrites settings or secrets.
    - the folders under MFI_HOME (default C:\Technopick\MFI) with their ACLs (see MfiCommon.ps1)
    - jre: a junction to the Java 25 runtime
    - config\*.env.example and config-public\staff-web-config.example.json from the release
    - the Windows services mfi-core-banking and mfi-integration (WinSW, checked against its pinned
      SHA-256), each running as its own virtual account NT SERVICE\<id> with no password, started
      automatically (delayed) once a release is active
  IIS is set up separately (Set-MfiIisSites.ps1), PostgreSQL and RabbitMQ beforehand (runbook).

.PARAMETER Release
  A release archive (mfi-<version>.tar.gz) or an unpacked release folder; only its deploy files are used.
.PARAMETER JavaHome
  A Java 25 runtime (for example C:\Program Files\Eclipse Adoptium\jdk-25...).
.PARAMETER WinSwExe
  WinSW-x64.exe v2.12.0; refused unless it matches the pinned SHA-256.
.PARAMETER DatabaseService
  Windows service name of PostgreSQL on this server (for example postgresql-x64-17); core banking starts after it.
.PARAMETER BrokerService
  Windows service name of RabbitMQ on this server (normally RabbitMQ); the integration runtime starts after it.

.EXAMPLE
  .\Initialize-MfiHost.ps1 -Release D:\drop\mfi-1.4.0.tar.gz -JavaHome 'C:\Program Files\Eclipse Adoptium\jdk-25.0.1.8-hotspot' `
     -WinSwExe D:\drop\WinSW-x64.exe -DatabaseService postgresql-x64-17 -BrokerService RabbitMQ
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Release,
    [Parameter(Mandatory)] [string] $JavaHome,
    [Parameter(Mandatory)] [string] $WinSwExe,
    [string] $DatabaseService = '',
    [string] $BrokerService = ''
)
. (Join-Path $PSScriptRoot 'MfiCommon.ps1')
Assert-MfiAdministrator
$mfiHome = Get-MfiHome

$java = Join-Path $JavaHome 'bin\java.exe'
if (-not (Test-Path -LiteralPath $java)) { throw "$java not found" }
$v = Invoke-MfiNative $java @('-version')
if ($v.Output -notmatch 'version "25') { throw "$JavaHome is not a Java 25 runtime: $($v.Output)" }
if ((Get-FileHash -Algorithm SHA256 -LiteralPath $WinSwExe).Hash -ne $script:WinSwSha256) {
    throw "REFUSED: $WinSwExe is not WinSW v2.12.0 x64 (SHA-256 differs from the pinned $($script:WinSwSha256))"
}
foreach ($s in @($DatabaseService, $BrokerService)) {
    if ($s -and -not (Get-Service -Name $s -ErrorAction SilentlyContinue)) { throw "service $s is not installed" }
}

# the release's deploy files (an archive is unpacked to a temporary folder and checked)
$work = $null
$src = $Release
if (Test-Path -LiteralPath $Release -PathType Leaf) {
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ('mfi-setup-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $work | Out-Null
    $r = Invoke-MfiNative "$env:SystemRoot\System32\tar.exe" @('-xzf', $Release, '-C', $work)
    if ($r.Code -ne 0) { throw "could not unpack ${Release}: $($r.Output)" }
    $src = @(Get-ChildItem -LiteralPath $work -Directory -Filter 'mfi-*')[0].FullName
}
try {
    if (-not (Test-Path -LiteralPath (Join-Path $src 'MANIFEST'))) { throw "$Release is not a release" }
    $bad = Test-MfiReleaseFiles $src
    if ($bad) { throw "REFUSED: the release's files do not match its SHA256SUMS ($bad)" }
    $deploy = Join-Path $src 'deploy\windows-server'

    if (-not (Test-Path -LiteralPath $mfiHome)) {
        New-Item -ItemType Directory -Path $mfiHome | Out-Null
        # only when new: later the folder holds junctions, and its rules must not reach through them
        Set-MfiAcl $mfiHome
    }
    foreach ($d in @('releases', 'config', 'config-public', 'services', 'logs', 'tmp', 'www', 'www\callbacks')) {
        $p = Join-Path $mfiHome $d
        if (-not (Test-Path -LiteralPath $p)) { New-Item -ItemType Directory -Path $p | Out-Null }
    }
    $jre = Join-Path $mfiHome 'jre'
    Remove-MfiJunction $jre
    New-Item -ItemType Junction -Path $jre -Target $JavaHome | Out-Null

    foreach ($n in @('core-banking.env.example', 'integration.env.example')) {
        Copy-Item -LiteralPath (Join-Path $deploy "config\$n") -Destination (Join-Path $mfiHome "config\$n") -Force
    }
    Copy-Item -LiteralPath (Join-Path $src 'deploy\staff-web-config.example.json') -Destination (Join-Path $mfiHome 'config-public') -Force

    foreach ($id in $script:MfiServices.Keys) {
        $dir = Join-Path $mfiHome "services\$id"
        foreach ($p in @($dir, (Join-Path $mfiHome "logs\$id"), (Join-Path $mfiHome "tmp\$id"))) {
            if (-not (Test-Path -LiteralPath $p)) { New-Item -ItemType Directory -Path $p | Out-Null }
        }
        Set-MfiAcl $dir
        $exe = Join-Path $dir "$id.exe"
        Copy-Item -LiteralPath $WinSwExe -Destination $exe -Force
        $depends = @()
        if ($id -eq 'mfi-core-banking' -and $DatabaseService) { $depends = @($DatabaseService) }
        if ($id -eq 'mfi-integration' -and $BrokerService) { $depends = @($BrokerService) }
        Write-MfiServiceDefinition $mfiHome $id $depends (Join-Path $deploy 'winsw\service-template.xml')
        if (-not (Get-Service -Name $id -ErrorAction SilentlyContinue)) {
            $r = Invoke-MfiNative $exe @('install')
            if ($r.Code -ne 0) { throw "could not install service ${id}: $($r.Output)" }
            # its own virtual account: no password, no rights beyond what is granted below
            $r = Invoke-MfiNative "$env:SystemRoot\System32\sc.exe" @('config', $id, 'obj=', "NT SERVICE\$id")
            if ($r.Code -ne 0) { throw "could not set the account of ${id}: $($r.Output)" }
            Write-MfiLog "installed service $id (NT SERVICE\$id)"
        }
        Set-MfiAcl $dir @{ "NT SERVICE\$id" = 'ReadAndExecute' }
        Set-MfiAcl (Join-Path $mfiHome "logs\$id") @{ "NT SERVICE\$id" = 'Modify' }
        Set-MfiAcl (Join-Path $mfiHome "tmp\$id") @{ "NT SERVICE\$id" = 'Modify' }
    }
    Set-MfiReleasesAcl $mfiHome
    Set-MfiConfigAcl $mfiHome
    $public = @{}
    if (Test-MfiAccount 'IIS AppPool\mfi-staff') { $public['IIS AppPool\mfi-staff'] = 'Read' }
    Set-MfiAcl (Join-Path $mfiHome 'config-public') $public
} finally {
    if ($work) { Remove-Item -LiteralPath $work -Recurse -Force }
}

$missing = @()
foreach ($f in @('config\core-banking.env', 'config\integration.env', 'config-public\staff-web-config.json')) {
    if (-not (Test-Path -LiteralPath (Join-Path $mfiHome $f))) { $missing += (Join-Path $mfiHome $f) }
}
Write-MfiLog "host ready: $mfiHome, services mfi-core-banking and mfi-integration, Java $(($v.Output -split "`n")[0])"
if ($missing.Count -gt 0) {
    Write-MfiLog ("still to write (start from the .example files; secrets from the secret store): " + ($missing -join ', '))
}
