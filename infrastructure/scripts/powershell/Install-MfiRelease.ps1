<#
.SYNOPSIS
  Unpacks a release archive into MFI_HOME\releases\<version> after checking it (ADR-0050). Run elevated.

.DESCRIPTION
  Does not touch the running release; activate it with Enable-MfiRelease.ps1.
  The .sha256 file next to the archive is checked when present; every file inside the archive is
  checked against its SHA256SUMS, and nothing may be missing or extra. An installed version is never
  overwritten. The release folder is readable by the services and the staff site only.

.EXAMPLE
  .\Install-MfiRelease.ps1 -Archive D:\drop\mfi-1.4.0.tar.gz
#>
[CmdletBinding()]
param([Parameter(Mandatory)] [string] $Archive)
. (Join-Path $PSScriptRoot 'MfiCommon.ps1')
Assert-MfiAdministrator
$mfiHome = Get-MfiHome
if (-not (Test-Path -LiteralPath $Archive -PathType Leaf)) { throw "$Archive not found" }
$Archive = (Get-Item -LiteralPath $Archive).FullName

$sidecar = "$Archive.sha256"
if (Test-Path -LiteralPath $sidecar) {
    $expected = ((Get-Content -LiteralPath $sidecar -TotalCount 1) -split '\s+')[0].ToLowerInvariant()
    $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $Archive).Hash.ToLowerInvariant()
    if ($expected -ne $actual) { Write-Host 'REFUSED: the archive does not match its .sha256 file'; exit 1 }
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('mfi-install-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    $r = Invoke-MfiNative "$env:SystemRoot\System32\tar.exe" @('-xzf', $Archive, '-C', $work)
    if ($r.Code -ne 0) { Write-Host "REFUSED: not a readable archive ($($r.Output))"; exit 1 }
    $dirs = @(Get-ChildItem -LiteralPath $work -Directory -Filter 'mfi-*')
    if ($dirs.Count -ne 1 -or -not (Test-Path -LiteralPath (Join-Path $dirs[0].FullName 'MANIFEST'))) {
        Write-Host 'REFUSED: not a release archive'; exit 1
    }
    $rel = $dirs[0].FullName
    $bad = Test-MfiReleaseFiles $rel
    if ($bad) { Write-Host "REFUSED: files in the archive do not match its SHA256SUMS ($bad)"; exit 1 }
    $manifest = Read-MfiManifest $rel
    $version = [string]$manifest['version']
    if ($version -notmatch $script:VersionPattern -or $dirs[0].Name -ne "mfi-$version") { Write-Host 'REFUSED: bad version in MANIFEST'; exit 1 }
    $target = Join-Path $mfiHome "releases\$version"
    if (Test-Path -LiteralPath $target) { Write-Host "REFUSED: release $version is already installed at $target"; exit 1 }
    Move-Item -LiteralPath $rel -Destination $target
    # a moved folder keeps the temporary folder's rules: give it the releases folder's rules again
    Set-MfiReleasesAcl $mfiHome
    $commit = [string]$manifest['commit']
    if ($commit.Length -gt 12) { $commit = $commit.Substring(0, 12) }
    Write-MfiLog "installed release $version (schema V$($manifest['schema_version']), commit $commit) at $target"
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
