<#
  TEST-ONLY release drill for Windows Server (ADR-0050) on a throwaway machine (a CI runner). Never run it
  on a real server. Prepares the host, installs and activates a release with both services in PRODUCTION
  mode (startup checks on, secrets generated for this run) under their own virtual accounts, puts IIS with
  TLS in front (self-signed TEST-ONLY certificates, test ports), upgrades, activates a broken release and
  sees it rolled back automatically, refuses damaged and changed releases, and rolls back by hand.

  Env (set by the CI job):
    MFI_DRILL_DIST      folder with the archives of make-drill-archives.sh
    JAVA_HOME           Java 25
    PGBIN PGHOST PGUSER PGPASSWORD   administrator of the TEST PostgreSQL on this machine
    PG_SERVICE          its Windows service name;  RABBIT_USER RABBIT_PASSWORD   TEST broker (service RabbitMQ)
    WINSW_EXE URL_REWRITE_MSI ARR_MSI   the downloaded WinSW, URL Rewrite and ARR installers
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$P = Split-Path -Parent $PSScriptRoot
. (Join-Path $P 'MfiCommon.ps1')
$env:MFI_HOME = 'C:\Technopick\MFI'
$mfiHome = $env:MFI_HOME
$dist = $env:MFI_DRILL_DIST
$script:failures = 0
function Pass([string] $m) { Write-Host "DRILL PASS $m" }
function Fail([string] $m) { Write-Host "DRILL FAIL $m"; $script:failures++ }
function Check([bool] $ok, [string] $m) { if ($ok) { Pass $m } else { Fail $m } }
function New-Secret { -join ((48..57) + (65..90) + (97..122) | Get-Random -Count 32 | ForEach-Object { [char]$_ }) }
# each script in its own Windows PowerShell 5.1, as an administrator would run it
function Invoke-Step([string] $Script, [string[]] $Arguments = @()) {
    $r = Invoke-MfiNative "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $P $Script)) + $Arguments)
    $r.Output -split "`n" | ForEach-Object { Write-Host "   | $_" }
    return $r
}
function Current { return Get-MfiCurrentVersion $mfiHome }
$curl = "$env:SystemRoot\System32\curl.exe"
$HttpsPort = 18443; $HttpPort = 18080
$resolve = @('--resolve', "staff.example.co.ke:${HttpsPort}:127.0.0.1", '--resolve', "callbacks.example.co.ke:${HttpsPort}:127.0.0.1",
             '--resolve', "other.example.co.ke:${HttpsPort}:127.0.0.1", '--resolve', "staff.example.co.ke:${HttpPort}:127.0.0.1", '-k', '-s')
function Code([string[]] $Arguments) { return (Invoke-MfiNative $curl ($resolve + @('-o', 'NUL', '-w', '%{http_code}') + $Arguments)).Output.Trim() }
function Body([string] $Url) { return (Invoke-MfiNative $curl ($resolve + @($Url))).Output }

Write-Host '== TEST database roles and database (passwords generated for this run)'
$appPw = New-Secret; $relayPw = New-Secret
$psql = Join-Path $env:PGBIN 'psql.exe'
foreach ($sql in @("CREATE ROLE mfi_app LOGIN PASSWORD '$appPw' NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE",
                   "CREATE ROLE mfi_relay LOGIN PASSWORD '$relayPw' NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE",
                   'CREATE DATABASE mfi')) {
    $r = Invoke-MfiNative $psql @('-X', '-q', '-v', 'ON_ERROR_STOP=1', '-d', 'postgres', '-c', $sql)
    if ($r.Code -ne 0) { throw "psql: $($r.Output)" }
}
$r = Invoke-MfiNative $psql @('-X', '-q', '-d', 'mfi', '-c', 'CREATE EXTENSION IF NOT EXISTS btree_gist')

Write-Host '== host setup'
$r = Invoke-Step 'Initialize-MfiHost.ps1' @('-Release', "$dist\mfi-1.0.0-ci.tar.gz", '-JavaHome', $env:JAVA_HOME, '-WinSwExe', $env:WINSW_EXE,
                                          '-DatabaseService', $env:PG_SERVICE, '-BrokerService', 'RabbitMQ')
Check ($r.Code -eq 0) 'host prepared (services installed under their own virtual accounts)'
$bad = Copy-Item -LiteralPath $env:WINSW_EXE -Destination "$env:TEMP\winsw-bad.exe" -PassThru
[System.IO.File]::AppendAllText($bad.FullName, 'x')
$r = Invoke-Step 'Initialize-MfiHost.ps1' @('-Release', "$dist\mfi-1.0.0-ci.tar.gz", '-JavaHome', $env:JAVA_HOME, '-WinSwExe', $bad.FullName)
Check ($r.Code -ne 0 -and $r.Output -match 'not WinSW v2.12.0') 'a WinSW that differs from the pinned hash is refused'

$core = @"
MFI_ENVIRONMENT=production
MFI_DB_URL=jdbc:postgresql://localhost:5432/mfi
MFI_DB_APP_USER=mfi_app
MFI_DB_APP_PASSWORD=$appPw
MFI_DB_OWNER_USER=$($env:PGUSER)
MFI_DB_OWNER_PASSWORD=$($env:PGPASSWORD)
SPRING_SECURITY_OAUTH2_RESOURCESERVER_JWT_ISSUER_URI=https://idp.example.invalid/realms/technopick
SERVER_ADDRESS=127.0.0.1
SERVER_PORT=8080
SERVER_FORWARD_HEADERS_STRATEGY=native
MFI_JOBS_ENABLED=true
JAVA_OPTS=-Xms256m -Xmx768m -XX:+ExitOnOutOfMemoryError
"@
$integration = @"
MFI_ENVIRONMENT=production
MFI_DB_URL=jdbc:postgresql://localhost:5432/mfi
MFI_DB_RELAY_PASSWORD=$relayPw
MFI_RABBITMQ_HOST=localhost
MFI_RABBITMQ_USER=$($env:RABBIT_USER)
MFI_RABBITMQ_PASSWORD=$($env:RABBIT_PASSWORD)
MFI_CORE_BASE_URL=http://localhost:8080
MFI_CORE_TOKEN_URI=https://idp.example.invalid/realms/technopick/protocol/openid-connect/token
MFI_CORE_CLIENT_SECRET=$(New-Secret)
MFI_DARAJA_STK_CONSUMER_ENABLED=false
MFI_DARAJA_B2C_CONSUMER_ENABLED=false
MFI_DARAJA_RECONCILER_ENABLED=false
MFI_DARAJA_B2C_QUERIES_ENABLED=false
MFI_SMS_ENABLED=false
SERVER_ADDRESS=127.0.0.1
MFI_INTEGRATION_PORT=8081
SERVER_FORWARD_HEADERS_STRATEGY=native
JAVA_OPTS=-Xms128m -Xmx384m -XX:+ExitOnOutOfMemoryError
"@
Set-Content -LiteralPath "$mfiHome\config\core-banking.env" -Value $core -Encoding ASCII
Set-Content -LiteralPath "$mfiHome\config\integration.env" -Value $integration -Encoding ASCII
Copy-Item "$mfiHome\config-public\staff-web-config.example.json" "$mfiHome\config-public\staff-web-config.json"

Write-Host '== install and activate 1.0.0 (production mode)'
$r = Invoke-Step 'Install-MfiRelease.ps1' @('-Archive', "$dist\mfi-1.0.0-ci.tar.gz")
Check ($r.Code -eq 0) 'release 1.0.0 installed'
$r = Invoke-Step 'Enable-MfiRelease.ps1' @('-Version', '1.0.0-ci')
Check ($r.Code -eq 0) '1.0.0 active, both services ready in production mode'
foreach ($id in @('mfi-core-banking', 'mfi-integration')) {
    $log = "$mfiHome\logs\$id\$id.out.log"
    Check ((Test-Path $log) -and ((Get-Content -Raw $log) -match "Startup checks for environment 'production' passed")) "$id ran its production startup checks"
    $svc = Get-CimInstance Win32_Service -Filter "Name='$id'"
    Check ($svc.StartName -eq "NT SERVICE\$id") "$id is configured to run as NT SERVICE\$id"
    $java = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($svc.ProcessId)" | Where-Object { $_.Name -eq 'java.exe' })
    $owner = if ($java.Count -eq 1) { Invoke-CimMethod -InputObject $java[0] -MethodName GetOwner } else { $null }
    Check ($null -ne $owner -and "$($owner.Domain)\$($owner.User)" -eq "NT SERVICE\$id") "$id's java runs as NT SERVICE\$id"
}
$listen = @(Get-NetTCPConnection -State Listen -LocalPort 8080, 8081 -ErrorAction SilentlyContinue)
Check ($listen.Count -gt 0 -and @($listen | Where-Object { $_.LocalAddress -ne '127.0.0.1' }).Count -eq 0) "services listen on 127.0.0.1 only ($(($listen | ForEach-Object { "$($_.LocalAddress):$($_.LocalPort)" }) -join ' '))"

Write-Host '== who can read what'
function Readers([string] $Path) { return @((Get-Acl -LiteralPath $Path).Access | ForEach-Object { $_.IdentityReference.Value } | Sort-Object -Unique) }
$admins = @('BUILTIN\Administrators', 'NT AUTHORITY\SYSTEM')
Check ((Compare-Object (Readers "$mfiHome\config\core-banking.env") $admins) -eq $null) "settings files: Administrators and SYSTEM only ($((Readers "$mfiHome\config\core-banking.env") -join ', '))"
foreach ($id in @('mfi-core-banking', 'mfi-integration')) {
    $who = Readers "$mfiHome\services\$id\$id.xml"
    Check ((Compare-Object $who ($admins + "NT SERVICE\$id")) -eq $null) "$id's definition (with its secrets) readable only by its own account ($($who -join ', '))"
}
Check ((Get-Content -Raw "$mfiHome\services\mfi-core-banking\mfi-core-banking.xml") -notmatch [regex]::Escape($relayPw)) "core banking's definition holds none of the integration runtime's secrets"
$who = Readers "$mfiHome\releases"
Check (($who -notcontains 'BUILTIN\Users') -and ($who -notcontains 'Everyone')) "releases not readable by ordinary users ($($who -join ', '))"

Write-Host '== IIS with TLS in front (self-signed TEST-ONLY certificates)'
$thumbs = @{}
foreach ($n in @('staff', 'callbacks')) {
    $thumbs[$n] = (New-SelfSignedCertificate -DnsName "$n.example.co.ke" -CertStoreLocation 'Cert:\LocalMachine\My' -NotAfter (Get-Date).AddDays(2)).Thumbprint
}
$r = Invoke-Step 'Set-MfiIisSites.ps1' @('-StaffHostName', 'staff.example.co.ke', '-CallbackHostName', 'callbacks.example.co.ke',
        '-IdentityProviderOrigin', 'https://idp.example.invalid', '-StaffCertThumbprint', $thumbs['staff'], '-CallbackCertThumbprint', $thumbs['callbacks'],
        '-HttpsPort', "$HttpsPort", '-HttpPort', "$HttpPort", '-UrlRewriteMsi', $env:URL_REWRITE_MSI, '-ArrMsi', $env:ARR_MSI)
Check ($r.Code -eq 0) 'IIS sites set up (URL Rewrite and ARR installers checked for Microsoft signatures)'
$staff = "https://staff.example.co.ke:$HttpsPort"
$cb = "https://callbacks.example.co.ke:$HttpsPort"
Check ((Code @("$staff/")) -eq '200' -and (Body "$staff/") -match '<div id="root">') 'staff app served over TLS'
$headers = (Invoke-MfiNative $curl ($resolve + @('-D', '-', '-o', 'NUL', "$staff/"))).Output
foreach ($h in @("strict-transport-security: max-age=31536000", "content-security-policy: default-src 'self'; connect-src 'self' https://idp.example.invalid;",
                 'x-frame-options: DENY', 'x-content-type-options: nosniff')) {
    Check ($headers -match ('(?im)^' + [regex]::Escape($h))) "header $h"
}
Check ($headers -notmatch '(?im)^(server|x-powered-by):') 'no Server or X-Powered-By header'
Check ((Body "$staff/config.json") -match 'oidcAuthority') 'per-server config.json served'
Check ((Code @("$staff/customers/123")) -eq '200') 'app routes load the app'
Check ((Code @("$staff/api/v1/lending/guarantor-calls")) -eq '401') 'API reached through IIS (401 without a token)'
Check ((Code @("$staff/actuator/prometheus")) -eq '404') 'metrics not published through IIS'
Check ((Code @("$staff/web.config")) -eq '404') 'web.config not served'
Check ((Code @("http://staff.example.co.ke:$HttpPort/")) -eq '301') 'plain http redirects to https'
Check ((Code @("$cb/api/v1/lending/guarantor-calls")) -eq '404') 'callback host does not expose the API'
$c = Code @("$cb/ussd/abc")
Check ($c -match '^(403|404|405)$') "callback host refuses GET ($c)"
$c = Code @('-X', 'POST', '-d', 'x=1', "$cb/ussd/not-a-configured-token")
Check ($c -match '^(400|401|403|404)$') "callback POST reaches the runtime and is refused there ($c)"
$r = Invoke-MfiNative $curl ($resolve + @('-o', 'NUL', "https://other.example.co.ke:$HttpsPort/"))
Check ($r.Code -ne 0) "unknown host name gets no answer (curl exit $($r.Code))"

Write-Host '== upgrade to 1.0.1'
$r = Invoke-Step 'Install-MfiRelease.ps1' @('-Archive', "$dist\mfi-1.0.1-ci.tar.gz")
$r = Invoke-Step 'Enable-MfiRelease.ps1' @('-Version', '1.0.1-ci')
Check ($r.Code -eq 0 -and (Current) -eq '1.0.1-ci') '1.0.1 active'

Write-Host '== a broken release is rolled back automatically'
$r = Invoke-Step 'Install-MfiRelease.ps1' @('-Archive', "$dist\mfi-1.0.2-ci.tar.gz")
$env:MFI_READY_TIMEOUT = '60'
$r = Invoke-Step 'Enable-MfiRelease.ps1' @('-Version', '1.0.2-ci')
Remove-Item Env:\MFI_READY_TIMEOUT
Check ($r.Code -eq 1 -and (Current) -eq '1.0.1-ci') "1.0.2 failed, 1.0.1 active again (exit $($r.Code), current $(Current))"
Check ((Code @("$staff/api/v1/lending/guarantor-calls")) -eq '401') 'service answering through IIS after the rollback'

Write-Host '== archives that fail checks are refused'
$r = Invoke-Step 'Install-MfiRelease.ps1' @('-Archive', "$dist\copy.tar.gz")
Check ($r.Output -match 'does not match its .sha256') 'damaged archive refused'
$r = Invoke-Step 'Install-MfiRelease.ps1' @('-Archive', "$dist\mfi-1.0.3-ci.tar.gz")
Check ($r.Output -match 'do not match its SHA256SUMS') 'changed file refused'
$r = Invoke-Step 'Install-MfiRelease.ps1' @('-Archive', "$dist\mfi-1.0.1-ci.tar.gz")
Check ($r.Output -match 'already installed') 'reinstall over a release refused'
$index = "$mfiHome\releases\1.0.0-ci\staff-web\index.html"
$saved = Get-Content -Raw -LiteralPath $index
Add-Content -LiteralPath $index -Value 'tamper'
$r = Invoke-Step 'Enable-MfiRelease.ps1' @('-Version', '1.0.0-ci')
Check ($r.Output -match 'changed since install') 'activation refuses a release changed on disk'
[System.IO.File]::WriteAllText($index, $saved, (New-Object System.Text.UTF8Encoding($false)))

Write-Host '== rollback by hand'
$r = Invoke-Step 'Undo-MfiRelease.ps1'
Check ($r.Code -eq 0 -and (Current) -eq '1.0.0-ci') 'rolled back by hand to 1.0.0'

Write-Host '== a changed setting applied without a release'
(Get-Content "$mfiHome\config\core-banking.env") -replace '^MFI_DB_POOL_SIZE=.*$', '' | Set-Content "$mfiHome\config\core-banking.env" -Encoding ASCII
Add-Content "$mfiHome\config\core-banking.env" 'MFI_DB_POOL_SIZE=7' -Encoding ASCII
$r = Invoke-Step 'Restart-MfiServices.ps1'
Check ($r.Code -eq 0 -and (Get-Content -Raw "$mfiHome\services\mfi-core-banking\mfi-core-banking.xml") -match 'name="MFI_DB_POOL_SIZE" value="7"') 'settings re-applied and both services ready again'
Get-Content "$mfiHome\release-history.log" | ForEach-Object { Write-Host "   $_" }

Stop-Service mfi-integration, mfi-core-banking -ErrorAction SilentlyContinue
Write-Host ''
if ($script:failures -gt 0) { Write-Host "DRILL RESULT: $($script:failures) failure(s)"; exit 1 }
Write-Host 'DRILL RESULT: all checks passed'
