#requires -Version 5.1
# Author: Andreas Klaus
<#
.SYNOPSIS
Builds the installable ZIP from a Git commit and writes its SHA-256 sidecar.
#>
[CmdletBinding()]
param([string]$Ref='HEAD',[Parameter(Mandatory)][string]$OutputDirectory)
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot
$commit=git -C $root rev-parse --verify --end-of-options "$Ref^{commit}"
if($LASTEXITCODE -or $commit -notmatch '^[a-f0-9]{40,64}$'){throw 'Cannot resolve release commit'}
$version=git -C $root show "${commit}:VERSION"
if($LASTEXITCODE -or $version -notmatch '^\d+\.\d+\.\d+$'){throw 'Invalid release version'}
if($Ref -like 'v[0-9]*' -and $Ref -cne "v$version"){throw 'Tag and VERSION differ'}
$dir=[IO.Directory]::CreateDirectory($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)).FullName
$name="WSUS-Maintenance-v$version.zip"
$zip=Join-Path $dir $name
$temp=Join-Path $dir ([guid]::NewGuid().ToString('N')+'.psd1')
$partial=$temp+'.zip'
try {
    $manifest=git -C $root show "${commit}:Package.psd1"
    if($LASTEXITCODE){throw 'Missing package manifest at release commit'}
    $manifest|Set-Content -LiteralPath $temp -Encoding UTF8
    $files=(Import-PowerShellDataFile -LiteralPath $temp).Files
    if(!$files -or @($files|Where-Object {$_ -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*$'}).Count){throw 'Invalid manifest entry'}
    # Pin archive conversion to repository attributes, independently of the user's checkout settings.
    git -C $root -c core.autocrlf=false archive --format=zip --output=$partial $commit -- $files
    if($LASTEXITCODE){throw 'Git archive failed'}
    $hash=(Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash.ToLowerInvariant()
    [IO.File]::Copy($partial,$zip,$true)
    [IO.File]::WriteAllText($zip+'.sha256',"$hash  $name"+[char]10,[Text.Encoding]::ASCII)
    [pscustomobject]@{Version=$version;Commit=$commit;Path=$zip;SHA256=$hash}
} finally {
    foreach($file in $temp,$partial){if([IO.File]::Exists($file)){[IO.File]::Delete($file)}}
}
