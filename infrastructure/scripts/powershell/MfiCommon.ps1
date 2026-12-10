<#
  MfiCommon.ps1 - helpers shared by the Windows release scripts (ADR-0050). Dot-sourced; not run alone.
  Works in Windows PowerShell 5.1 (the one Windows Server ships) and PowerShell 7.

  Layout on the server (MFI_HOME, default C:\Technopick\MFI):
    releases\<version>\     installed releases, read-only to the services and the staff site
    current                 junction to the active release
    jre                     junction to the Java 25 runtime
    config\                 core-banking.env, integration.env (+ integration.yml): Administrators and SYSTEM only
    config-public\          staff-web-config.json, read by the staff site
    services\<id>\          WinSW wrapper and its definition (holds the settings): the service's own account only
    logs\<id>\, tmp\<id>\   written by the service
    www\callbacks\          root of the callback site (web.config only)
    release-history.log
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:MfiServices = [ordered]@{
    'mfi-core-banking' = @{ Name = 'core-banking'; Jar = 'core-banking.jar'; Display = 'Core banking';
                            Ready = 'http://127.0.0.1:8080/actuator/health/readiness' }
    'mfi-integration'  = @{ Name = 'integration'; Jar = 'integration.jar'; Display = 'Integration runtime';
                            Ready = 'http://127.0.0.1:8081/actuator/health/readiness' }
}
$script:VersionPattern = '^[0-9A-Za-z][0-9A-Za-z._-]{0,40}$'
# WinSW v2.12.0 WinSW-x64.exe from https://github.com/winsw/winsw/releases (hash taken 2026-12-10).
$script:WinSwSha256 = '05B82D46AD331CC16BDC00DE5C6332C1EF818DF8CEEFCD49C726553209B3A0DA'

function Assert-MfiAdministrator {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this from an elevated (Administrator) PowerShell.'
    }
}

function Get-MfiHome {
    if ($env:MFI_HOME) { return $env:MFI_HOME.TrimEnd('\') }
    return 'C:\Technopick\MFI'
}

function Write-MfiLog([string] $Message) {
    Write-Host ((Get-Date).ToUniversalTime().ToString('HH:mm:ss') + ' ' + $Message)
}

function Add-MfiHistory([string] $MfiHome, [string] $Line) {
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    Add-Content -LiteralPath (Join-Path $MfiHome 'release-history.log') -Value "$stamp $Line" -Encoding ASCII
}

# True if a Windows account name resolves (an IIS app pool or a service's virtual account exists).
function Test-MfiAccount([string] $Identity) {
    try {
        (New-Object System.Security.Principal.NTAccount($Identity)).Translate([System.Security.Principal.SecurityIdentifier]) | Out-Null
        return $true
    } catch { return $false }
}

# Replaces the ACL of a file or folder: Administrators and SYSTEM full control, plus the given grants,
# nothing inherited from above. Folders pass the rules on to everything inside them.
function Set-MfiAcl([string] $Path, [hashtable] $Grants = @{}) {
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.PSIsContainer) {
        $acl = New-Object System.Security.AccessControl.DirectorySecurity
        $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
    } else {
        $acl = New-Object System.Security.AccessControl.FileSecurity
        $inherit = [System.Security.AccessControl.InheritanceFlags]::None
    }
    $acl.SetAccessRuleProtection($true, $false)
    $all = [ordered]@{ 'BUILTIN\Administrators' = 'FullControl'; 'NT AUTHORITY\SYSTEM' = 'FullControl' }
    foreach ($k in $Grants.Keys) { $all[$k] = $Grants[$k] }
    foreach ($id in $all.Keys) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($id, $all[$id], $inherit,
            [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Allow)
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}

# Who may read the installed releases: both services and, once it exists, the staff site.
function Set-MfiReleasesAcl([string] $MfiHome) {
    $grants = @{}
    foreach ($id in @('NT SERVICE\mfi-core-banking', 'NT SERVICE\mfi-integration', 'IIS AppPool\mfi-staff')) {
        if (Test-MfiAccount $id) { $grants[$id] = 'ReadAndExecute' }
    }
    Set-MfiAcl (Join-Path $MfiHome 'releases') $grants
}

# Settings files: Administrators and SYSTEM only; integration.yml also readable by the integration service.
function Set-MfiConfigAcl([string] $MfiHome) {
    $config = Join-Path $MfiHome 'config'
    Set-MfiAcl $config
    Get-ChildItem -LiteralPath $config -File -Force | ForEach-Object { Set-MfiAcl $_.FullName }
    $yml = Join-Path $config 'integration.yml'
    if ((Test-Path -LiteralPath $yml) -and (Test-MfiAccount 'NT SERVICE\mfi-integration')) {
        Set-MfiAcl $yml @{ 'NT SERVICE\mfi-integration' = 'Read' }
    }
}

# Runs a program and returns its exit code, its standard output (StdOut), its standard error (StdErr) and
# both together (Output), without PowerShell 5.1 turning anything written to standard error into an error.
function Invoke-MfiNative([string] $FilePath, [string[]] $Arguments) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $all = New-Object System.Collections.Generic.List[string]
    $std = New-Object System.Collections.Generic.List[string]
    $err = New-Object System.Collections.Generic.List[string]
    try {
        & $FilePath @Arguments 2>&1 | ForEach-Object {
            $text = "$_"
            $all.Add($text)
            if ($_ -is [System.Management.Automation.ErrorRecord]) { $err.Add($text) } else { $std.Add($text) }
        }
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $old }
    return [pscustomobject]@{ Code = $code; Output = ($all -join "`n"); StdOut = ($std -join "`n"); StdErr = ($err -join "`n") }
}

function Read-MfiManifest([string] $ReleaseDir) {
    $m = @{}
    foreach ($line in Get-Content -LiteralPath (Join-Path $ReleaseDir 'MANIFEST')) {
        if ($line -match '^([a-z_]+)=(.*)$') { $m[$Matches[1]] = $Matches[2] }
    }
    return $m
}

# $null when every file of the release matches SHA256SUMS and nothing is missing or extra; else the reason.
function Test-MfiReleaseFiles([string] $ReleaseDir) {
    $root = (Get-Item -LiteralPath $ReleaseDir -Force).FullName.TrimEnd('\')
    $sums = Join-Path $root 'SHA256SUMS'
    if (-not (Test-Path -LiteralPath $sums)) { return 'no SHA256SUMS' }
    $listed = @{}
    foreach ($line in Get-Content -LiteralPath $sums) {
        if ($line -notmatch '^([0-9a-f]{64}) [ *]\./(.+)$') { return "unreadable SHA256SUMS line: $line" }
        $listed[$Matches[2]] = $Matches[1]
    }
    $files = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force |
               Where-Object { $_.FullName -ne $sums })
    if ($files.Count -ne $listed.Count) { return "$($files.Count) files present but $($listed.Count) listed" }
    foreach ($f in $files) {
        $rel = $f.FullName.Substring($root.Length + 1).Replace('\', '/')
        if (-not $listed.ContainsKey($rel)) { return "$rel is not listed" }
        $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $f.FullName).Hash.ToLowerInvariant()
        if ($hash -ne $listed[$rel]) { return "$rel does not match" }
    }
    return $null
}

# The version the current junction points at, or '' when there is none.
function Get-MfiCurrentVersion([string] $MfiHome) {
    $c = Join-Path $MfiHome 'current'
    if (-not (Test-Path -LiteralPath $c)) { return '' }
    $item = Get-Item -LiteralPath $c -Force
    if ($item.LinkType -ne 'Junction') { throw "$c is not a junction" }
    return Split-Path -Leaf ([string](@($item.Target)[0]))
}

function Remove-MfiJunction([string] $Path) {
    if (Test-Path -LiteralPath $Path) {
        # rmdir removes the junction itself, never what it points at
        $r = Invoke-MfiNative "$env:SystemRoot\System32\cmd.exe" @('/c', 'rmdir', $Path)
        if ($r.Code -ne 0) { throw "could not remove junction ${Path}: $($r.Output)" }
    }
}

# Points current at a release: a new junction is made beside it and swapped in by two renames.
function Set-MfiCurrentVersion([string] $MfiHome, [string] $Version) {
    $next = Join-Path $MfiHome 'current.next'
    $old = Join-Path $MfiHome 'current.old'
    Remove-MfiJunction $next
    Remove-MfiJunction $old
    New-Item -ItemType Junction -Path $next -Target (Join-Path $MfiHome "releases\$Version") | Out-Null
    if (Test-Path -LiteralPath (Join-Path $MfiHome 'current')) { Rename-Item -LiteralPath (Join-Path $MfiHome 'current') -NewName 'current.old' }
    Rename-Item -LiteralPath $next -NewName 'current'
    Remove-MfiJunction $old
}

# NAME=value lines (as on Linux); blank lines and # comments ignored.
function Read-MfiEnvFile([string] $Path) {
    $vars = [ordered]@{}
    $n = 0
    foreach ($line in Get-Content -LiteralPath $Path -Encoding UTF8) {
        $n++
        $t = $line.Trim()
        if ($t -eq '' -or $t.StartsWith('#')) { continue }
        if ($t -notmatch '^([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { throw "$Path line ${n}: expected NAME=value" }
        $vars[$Matches[1]] = $Matches[2]
    }
    return $vars
}

function ConvertTo-MfiXmlText([string] $Value) { return [System.Security.SecurityElement]::Escape($Value) }

# Writes services\<id>\<id>.xml from the template of the active release and the service's settings file.
# Without a settings file (just after host setup) the definition carries no settings.
function Write-MfiServiceDefinition([string] $MfiHome, [string] $ServiceId, [string[]] $DependsOn = @(), [string] $Template = '') {
    $svc = $script:MfiServices[$ServiceId]
    if (-not $Template) { $Template = Join-Path $MfiHome 'current\deploy\windows-server\winsw\service-template.xml' }
    $xml = Get-Content -Raw -LiteralPath $Template -Encoding UTF8
    $envFile = Join-Path $MfiHome ("config\" + $svc.Name + '.env')
    $vars = [ordered]@{}
    if (Test-Path -LiteralPath $envFile) { $vars = Read-MfiEnvFile $envFile }
    $javaOpts = '-XX:+ExitOnOutOfMemoryError'
    if ($vars.Contains('JAVA_OPTS')) { $javaOpts = $vars['JAVA_OPTS']; $vars.Remove('JAVA_OPTS') }
    if ($javaOpts -match '["<>&]') { throw "JAVA_OPTS in $envFile may not contain quotes or < > &" }
    $envXml = ($vars.Keys | ForEach-Object { '<env name="' + $_ + '" value="' + (ConvertTo-MfiXmlText ([string]$vars[$_])) + '"/>' }) -join "`r`n  "
    $depXml = ($DependsOn | Where-Object { $_ } | ForEach-Object { '<depend>' + (ConvertTo-MfiXmlText $_) + '</depend>' }) -join "`r`n  "
    $values = @{
        '@@SERVICE_ID@@'   = $ServiceId
        '@@DISPLAY_NAME@@' = $svc.Display
        '@@MFI_HOME@@'     = $MfiHome
        '@@JAVA_OPTS@@'    = $javaOpts
        '@@TMP_DIR@@'      = (Join-Path $MfiHome "tmp\$ServiceId")
        '@@JAR@@'          = $svc.Jar
        '@@LOG_DIR@@'      = (Join-Path $MfiHome "logs\$ServiceId")
    }
    foreach ($k in $values.Keys) { $xml = $xml.Replace($k, (ConvertTo-MfiXmlText $values[$k])) }
    $xml = $xml.Replace('@@DEPENDS@@', $depXml).Replace('@@ENVIRONMENT@@', $envXml)
    $target = Join-Path $MfiHome "services\$ServiceId\$ServiceId.xml"
    # written to a file that already has the folder's restricted ACL
    [System.IO.File]::WriteAllText($target, $xml, (New-Object System.Text.UTF8Encoding($false)))
    if (Test-MfiAccount "NT SERVICE\$ServiceId") { Set-MfiAcl $target @{ "NT SERVICE\$ServiceId" = 'Read' } }
}

# Waits for a service's readiness endpoint to answer UP; shows its last log lines if it does not.
function Wait-MfiReady([string] $MfiHome, [string] $ServiceId, [int] $Timeout) {
    $url = $script:MfiServices[$ServiceId].Ready
    $waited = 0
    while ($waited -lt $Timeout) {
        try {
            # plain JSON: Windows PowerShell 5.1 returns the actuator's own media type as bytes
            $r = Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 5 -Headers @{ Accept = 'application/json' }
            $body = $r.Content
            if ($body -is [byte[]]) { $body = [System.Text.Encoding]::UTF8.GetString($body) }
            if ($r.StatusCode -eq 200 -and $body -match '"status"\s*:\s*"UP"') { Write-MfiLog "  $ServiceId ready after ${waited}s"; return $true }
        } catch { }
        Start-Sleep -Seconds 3
        $waited += 3
    }
    Write-MfiLog "  $ServiceId not ready after ${Timeout}s; last log lines:"
    foreach ($f in @("$ServiceId.out.log", "$ServiceId.err.log", "$ServiceId.wrapper.log")) {
        $p = Join-Path $MfiHome "logs\$ServiceId\$f"
        if (Test-Path -LiteralPath $p) { Get-Content -LiteralPath $p -Tail 15 | ForEach-Object { Write-Host "    | $_" } }
    }
    return $false
}

# gpg starts helper programs (gpg-agent, keyboxd) that keep running after it ends. Started by gpg, they would
# inherit the output pipe a script is reading and keep it open, so the script would wait for ever. Started
# here first, through the Windows shell, they hold none of this script's handles; gpg then uses them.
function Start-MfiGpgHelpers([string] $GpgExe, [string] $GpgHome = '') {
    $gpgconf = Join-Path (Split-Path -Parent $GpgExe) 'gpgconf.exe'
    if (-not (Test-Path -LiteralPath $gpgconf)) { return }
    foreach ($helper in @('gpg-agent', 'keyboxd')) {
        $a = @()
        if ($GpgHome) { $a += @('--homedir', ('"' + $GpgHome + '"')) }
        $a += @('--launch', $helper)
        $p = Start-Process -FilePath $gpgconf -ArgumentList ($a -join ' ') -WindowStyle Hidden -PassThru
        $p.WaitForExit(30000) | Out-Null   # gpgconf only; never waits for the helper it started
    }
}
function Stop-MfiGpgHelpers([string] $GpgExe, [string] $GpgHome = '') {
    $gpgconf = Join-Path (Split-Path -Parent $GpgExe) 'gpgconf.exe'
    if (-not (Test-Path -LiteralPath $gpgconf)) { return }
    $a = @()
    if ($GpgHome) { $a += @('--homedir', ('"' + $GpgHome + '"')) }
    $a += @('--kill', 'all')
    $p = Start-Process -FilePath $gpgconf -ArgumentList ($a -join ' ') -WindowStyle Hidden -PassThru
    $p.WaitForExit(30000) | Out-Null
}

# A random password of letters and digits from the system's cryptographic random generator.
function New-MfiSecret([int] $Length = 32) {
    $chars = [char[]]'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $sb = New-Object System.Text.StringBuilder
    $buf = New-Object byte[] 64
    while ($sb.Length -lt $Length) {
        $rng.GetBytes($buf)
        foreach ($b in $buf) {
            # 248 = 4 x 62: bytes above it are skipped so every character is equally likely
            if ($b -lt 248 -and $sb.Length -lt $Length) { [void]$sb.Append($chars[$b % 62]) }
        }
    }
    return $sb.ToString()
}

# PostgreSQL's SCRAM-SHA-256 form of a password (RFC 5802/7677, 4096 iterations, as PostgreSQL makes it).
# ALTER ROLE ... PASSWORD '<this>' stores it as it is, so the password itself never appears in any SQL text
# or server log.
function New-MfiScramVerifier([string] $Password) {
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $salt = New-Object byte[] 16
    $rng.GetBytes($salt)
    $kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes(([System.Text.Encoding]::UTF8.GetBytes($Password)), $salt, 4096,
                                                                      [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    $salted = $kdf.GetBytes(32)
    $hmac = New-Object System.Security.Cryptography.HMACSHA256 -ArgumentList (,$salted)
    $clientKey = $hmac.ComputeHash([System.Text.Encoding]::ASCII.GetBytes('Client Key'))
    $serverKey = $hmac.ComputeHash([System.Text.Encoding]::ASCII.GetBytes('Server Key'))
    $storedKey = [System.Security.Cryptography.SHA256]::Create().ComputeHash($clientKey)
    return 'SCRAM-SHA-256$4096:' + [Convert]::ToBase64String($salt) + '$' + [Convert]::ToBase64String($storedKey) + ':' + [Convert]::ToBase64String($serverKey)
}

# Writes a windows_exporter textfile (.prom) in one step: written beside it, then moved over it.
function Write-MfiTextMetrics([string] $Path, [string[]] $Lines) {
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, (($Lines -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

# Loads NAME=value settings into this process's environment. A password file in the settings wins over any
# password the machine's environment happens to carry.
function Import-MfiSettings([string] $SettingsFile) {
    $settings = Read-MfiEnvFile $SettingsFile
    foreach ($k in $settings.Keys) { Set-Item -Path "Env:\$k" -Value ([string]$settings[$k]) }
    if ($settings.Contains('PGPASSFILE') -and -not $settings.Contains('PGPASSWORD') -and $env:PGPASSWORD) { Remove-Item Env:\PGPASSWORD }
}

# psql with the connection from the environment; returns standard output, throws with the error otherwise.
function Invoke-MfiPsql([string] $Bin, [string[]] $Arguments) {
    $r = Invoke-MfiNative (Join-Path $Bin 'psql.exe') (@('-X', '-q', '-A', '-t', '-w', '-v', 'ON_ERROR_STOP=1') + $Arguments)
    if ($r.Code -ne 0) { throw "psql: $($r.Output.Trim())" }
    return $r.StdOut.Trim()
}

# The fields of a base backup's base-info.txt (name=value lines).
function Read-MfiBaseInfo([string] $BaseDir) {
    $info = @{}
    $f = Join-Path $BaseDir 'base-info.txt'
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    foreach ($line in Get-Content -LiteralPath $f) { if ($line -match '^([a-z_]+)=(.*)$') { $info[$Matches[1]] = $Matches[2] } }
    return $info
}
