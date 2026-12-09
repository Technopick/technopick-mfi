<#
.SYNOPSIS
  Puts IIS with TLS in front of the services (ADR-0050): the staff site (staff app and API) and the
  callback site. Run elevated, after Initialize-MfiHost.ps1 and the first Enable-MfiRelease.ps1.

.DESCRIPTION
  - installs the IIS role services it needs (static content, request filtering, dynamic IP restrictions,
    logging, management tools) when missing
  - installs URL Rewrite 2.1 and Application Request Routing 3.0 from the given Microsoft installers when
    missing; each installer must carry a valid Microsoft Corporation signature
  - server settings: ARR proxy on (host header kept), the two X-Forwarded server variables allowed,
    dynamic IP restrictions usable by a site
  - app pools mfi-staff and mfi-callbacks (no managed code, own identities) and their read rights
  - site mfi-staff: https on the staff name (SNI, certificate from LocalMachine\My), http that only
    redirects, root current\staff-web (its web.config comes with the release), /_settings = config-public,
    and the Content-Security-Policy naming this server's identity provider
  - site mfi-callbacks: https on the callback name, root www\callbacks with the release's callbacks web.config
  - stops the Default Web Site (unless -KeepDefaultWebSite), so names other than ours get no answer
  Safe to run again: the two sites are rebuilt from scratch each time.

.PARAMETER IdentityProviderOrigin
  Origin of the identity provider the staff app signs in with (for example https://idp.kilimo.co.ke);
  the only other origin the staff app may talk to or frame.
.PARAMETER StaffCertThumbprint
  Thumbprint of the staff name's certificate in Cert:\LocalMachine\My (imported with its private key,
  not exportable). The same for CallbackCertThumbprint.

.EXAMPLE
  .\Set-MfiIisSites.ps1 -StaffHostName staff.kilimo.co.ke -CallbackHostName callbacks.kilimo.co.ke `
     -IdentityProviderOrigin https://idp.kilimo.co.ke -StaffCertThumbprint 1A2B... -CallbackCertThumbprint 3C4D... `
     -UrlRewriteMsi D:\drop\rewrite_amd64_en-US.msi -ArrMsi D:\drop\requestRouter_amd64.msi
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidatePattern('^[a-z0-9.-]+$')] [string] $StaffHostName,
    [Parameter(Mandatory)] [ValidatePattern('^[a-z0-9.-]+$')] [string] $CallbackHostName,
    [Parameter(Mandatory)] [ValidatePattern('^https://[a-z0-9.-]+(:[0-9]{1,5})?$')] [string] $IdentityProviderOrigin,
    [Parameter(Mandatory)] [ValidatePattern('^[A-Fa-f0-9]{40}$')] [string] $StaffCertThumbprint,
    [Parameter(Mandatory)] [ValidatePattern('^[A-Fa-f0-9]{40}$')] [string] $CallbackCertThumbprint,
    [int] $HttpsPort = 443,
    [int] $HttpPort = 80,
    [string] $UrlRewriteMsi = '',
    [string] $ArrMsi = '',
    [switch] $KeepDefaultWebSite
)
. (Join-Path $PSScriptRoot 'MfiCommon.ps1')
Assert-MfiAdministrator
$mfiHome = Get-MfiHome
if (-not (Get-MfiCurrentVersion $mfiHome)) { throw 'activate a release first (Enable-MfiRelease.ps1): the staff site serves the active release' }
$apphost = 'MACHINE/WEBROOT/APPHOST'

foreach ($c in @(@($StaffCertThumbprint, $StaffHostName), @($CallbackCertThumbprint, $CallbackHostName))) {
    $cert = Get-Item -LiteralPath ("Cert:\LocalMachine\My\" + $c[0].ToUpperInvariant()) -ErrorAction SilentlyContinue
    if (-not $cert) { throw "certificate $($c[0]) is not in LocalMachine\My" }
    if (-not $cert.HasPrivateKey) { throw "certificate $($c[0]) has no private key" }
    if (@($cert.DnsNameList | ForEach-Object { $_.Unicode }) -notcontains $c[1]) { throw "certificate $($c[0]) is not for $($c[1])" }
    if ($cert.NotAfter -lt (Get-Date)) { throw "certificate $($c[0]) expired on $($cert.NotAfter)" }
}

# IIS role services
$features = @('Web-Server', 'Web-Static-Content', 'Web-Default-Doc', 'Web-Http-Errors', 'Web-Http-Logging',
              'Web-Filtering', 'Web-IP-Security', 'Web-Stat-Compression', 'Web-Mgmt-Console', 'Web-Scripting-Tools')
$missing = @(Get-WindowsFeature -Name $features | Where-Object { -not $_.Installed } | ForEach-Object { $_.Name })
if ($missing.Count -gt 0) {
    Write-MfiLog ('installing IIS features: ' + ($missing -join ', '))
    $r = Install-WindowsFeature -Name $missing
    if (-not $r.Success) { throw 'IIS features could not be installed' }
}
Import-Module WebAdministration

function Install-MfiMsi([string] $Msi, [string] $What) {
    if (-not $Msi) { throw "$What is not installed: pass its installer (see the runbook for where to get it)" }
    $sig = Get-AuthenticodeSignature -LiteralPath $Msi
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        throw "REFUSED: $Msi is not signed by Microsoft ($($sig.Status))"
    }
    Write-MfiLog "installing $What from $Msi (signed by Microsoft)"
    $p = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -ArgumentList @('/i', "`"$Msi`"", '/qn', '/norestart') -Wait -PassThru
    if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) { throw "$What installer failed with exit code $($p.ExitCode)" }
}
if (-not (Get-WebGlobalModule -Name 'RewriteModule' -ErrorAction SilentlyContinue)) { Install-MfiMsi $UrlRewriteMsi 'URL Rewrite 2.1' }
if (-not (Get-WebGlobalModule -Name 'ApplicationRequestRouting' -ErrorAction SilentlyContinue)) { Install-MfiMsi $ArrMsi 'Application Request Routing 3.0' }

# server settings
Set-WebConfigurationProperty -PSPath $apphost -Filter 'system.webServer/proxy' -Name 'enabled' -Value 'True'
Set-WebConfigurationProperty -PSPath $apphost -Filter 'system.webServer/proxy' -Name 'preserveHostHeader' -Value 'True'
Set-WebConfigurationProperty -PSPath $apphost -Filter 'system.webServer/proxy' -Name 'reverseRewriteHostInResponseHeaders' -Value 'False'
foreach ($var in @('HTTP_X_FORWARDED_FOR', 'HTTP_X_FORWARDED_PROTO')) {
    if (-not (Get-WebConfiguration -PSPath $apphost -Filter "system.webServer/rewrite/allowedServerVariables/add[@name='$var']")) {
        Add-WebConfiguration -PSPath $apphost -Filter 'system.webServer/rewrite/allowedServerVariables' -Value @{ name = $var }
    }
}
Set-WebConfiguration -PSPath $apphost -Filter 'system.webServer/security/dynamicIpSecurity' -Metadata overrideMode -Value Allow
Set-WebConfigurationProperty -PSPath $apphost -Filter 'system.webServer/security/requestFiltering' -Name 'removeServerHeader' -Value 'True'

# app pools: no managed code, each its own identity
foreach ($pool in @('mfi-staff', 'mfi-callbacks')) {
    if (-not (Test-Path "IIS:\AppPools\$pool")) { New-WebAppPool -Name $pool | Out-Null }
    Set-ItemProperty "IIS:\AppPools\$pool" -Name managedRuntimeVersion -Value ''
    Set-ItemProperty "IIS:\AppPools\$pool" -Name processModel.identityType -Value ApplicationPoolIdentity
}
Set-MfiReleasesAcl $mfiHome
Set-MfiAcl (Join-Path $mfiHome 'config-public') @{ 'IIS AppPool\mfi-staff' = 'Read' }
$callbackRoot = Join-Path $mfiHome 'www\callbacks'
Copy-Item -LiteralPath (Join-Path $mfiHome 'current\deploy\windows-server\iis\callbacks-web.config') -Destination (Join-Path $callbackRoot 'web.config') -Force
Set-MfiAcl $callbackRoot @{ 'IIS AppPool\mfi-callbacks' = 'ReadAndExecute' }

# the two sites, rebuilt
function Remove-MfiSite([string] $Name) {
    if (Get-Website -Name $Name) {
        foreach ($b in @(Get-WebBinding -Name $Name -Protocol https)) {
            try { $b.RemoveSslCertificate() } catch { }
        }
        Remove-Website -Name $Name
    }
}
function New-MfiSite([string] $Name, [string] $Root, [string] $HostName, [string] $Thumbprint) {
    Remove-MfiSite $Name
    New-Website -Name $Name -PhysicalPath $Root -ApplicationPool $Name -HostHeader $HostName -Port $HttpsPort -Ssl -SslFlags 1 | Out-Null
    (Get-WebBinding -Name $Name -Protocol https -Port $HttpsPort -HostHeader $HostName).AddSslCertificate($Thumbprint.ToUpperInvariant(), 'My')
    New-WebBinding -Name $Name -Protocol http -Port $HttpPort -HostHeader $HostName | Out-Null
    # files are read as the app pool, not as the shared anonymous user
    Set-WebConfigurationProperty -PSPath $apphost -Location $Name -Filter 'system.webServer/security/authentication/anonymousAuthentication' -Name 'userName' -Value ''
}
New-MfiSite 'mfi-staff' (Join-Path $mfiHome 'current\staff-web') $StaffHostName $StaffCertThumbprint
New-WebVirtualDirectory -Site 'mfi-staff' -Name '_settings' -PhysicalPath (Join-Path $mfiHome 'config-public') | Out-Null
# the staff app talks only to itself and this server's identity provider
$csp = "default-src 'self'; connect-src 'self' $IdentityProviderOrigin; frame-src $IdentityProviderOrigin; img-src 'self' data:; " +
       "style-src 'self' 'unsafe-inline'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'"
Remove-WebConfigurationProperty -PSPath $apphost -Location 'mfi-staff' -Filter 'system.webServer/httpProtocol/customHeaders' -Name '.' `
    -AtElement @{ name = 'Content-Security-Policy' } -ErrorAction SilentlyContinue
Add-WebConfigurationProperty -PSPath $apphost -Location 'mfi-staff' -Filter 'system.webServer/httpProtocol/customHeaders' -Name '.' `
    -Value @{ name = 'Content-Security-Policy'; value = $csp }
New-MfiSite 'mfi-callbacks' $callbackRoot $CallbackHostName $CallbackCertThumbprint

if (-not $KeepDefaultWebSite -and (Get-Website -Name 'Default Web Site')) {
    Stop-Website -Name 'Default Web Site'
    Set-ItemProperty 'IIS:\Sites\Default Web Site' -Name serverAutoStart -Value $false
    Write-MfiLog 'stopped the Default Web Site (other names get no answer)'
}
foreach ($pool in @('mfi-staff', 'mfi-callbacks')) {
    if ((Get-WebAppPoolState -Name $pool).Value -eq 'Started') { Restart-WebAppPool -Name $pool } else { Start-WebAppPool -Name $pool }
}
Start-Website -Name 'mfi-staff'
Start-Website -Name 'mfi-callbacks'
Write-MfiLog "IIS: https://${StaffHostName}:$HttpsPort (staff app and API), https://${CallbackHostName}:$HttpsPort (callbacks)"
