#requires -Version 5.1
# Author: Andreas Klaus
<#
.SYNOPSIS
Checks the release checksum, ZIP allowlist, offline suite and unattended installer plans.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ZipPath)
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot
$zip=(Get-Item -LiteralPath $ZipPath).FullName
$hash=(Get-FileHash -LiteralPath $zip).Hash.ToLowerInvariant()
if([IO.File]::ReadAllText($zip+'.sha256').TrimEnd() -cne "$hash  $([IO.Path]::GetFileName($zip))"){throw 'Invalid checksum sidecar'}
Add-Type -AssemblyName System.IO.Compression.FileSystem
$expected=(Import-PowerShellDataFile -LiteralPath (Join-Path $root Package.psd1)).Files
$archive=[IO.Compression.ZipFile]::OpenRead($zip)
try {
    $names=@($archive.Entries|ForEach-Object FullName)
    if(($names.Count -ne $expected.Count) -or (Compare-Object $names $expected -CaseSensitive)){throw 'Unexpected archive contents'}
}finally{$archive.Dispose()}
$tempRoot=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$stage=Join-Path $tempRoot ('WsusReleaseTest-'+[guid]::NewGuid().ToString('N'))
if(Test-Path -LiteralPath $stage){throw 'Test directory collision'}
$previousProgramFiles=$env:ProgramFiles
try {
    [IO.Compression.ZipFile]::ExtractToDirectory($zip,$stage)
    $version=([IO.File]::ReadAllText((Join-Path $stage VERSION))).Trim()
    if([IO.Path]::GetFileName($zip) -cne "WSUS-Maintenance-v$version.zip"){throw 'Version mismatch'}
    & (Join-Path $stage 'Test-WsusMaintenance.ps1')
    # Isolate the installer's destination from any real installation on the test machine.
    $env:ProgramFiles=Join-Path $stage 'ProgramFilesFixture'
    $config=Get-Content (Join-Path $stage 'Wartung.example.json') -Raw -Encoding UTF8|ConvertFrom-Json
    $config.HostName=$env:COMPUTERNAME
    $config.Fqdn='wsus.example.invalid'
    $config.CalendarStartMonth='2026-01'
    $config.BackupDirectory=Join-Path $stage 'BackupFixture'
    $configSource=Join-Path $stage 'site.json'
    $config|ConvertTo-Json -Depth 20|Set-Content -LiteralPath $configSource -Encoding UTF8
    $installer=Join-Path $stage Install-WsusMaintenance.ps1
    $fresh=& $installer -NonInteractive -ConfigPath $configSource -WhatIf
    if($fresh.PreserveConfig -or $fresh.CustomDeclines.Count -or (Test-Path $env:ProgramFiles)){throw 'Fresh plan changed state or enabled declines'}
    $destination=Join-Path $env:ProgramFiles 'WSUS Wartung'
    $null=[IO.Directory]::CreateDirectory($destination)
    $config.Filters.Preview=$true
    $installed=Join-Path $destination Wartung.json
    $config|ConvertTo-Json -Depth 20|Set-Content -LiteralPath $installed -Encoding UTF8
    $before=(Get-FileHash -LiteralPath $installed).Hash
    $upgrade=& $installer -NonInteractive -WhatIf
    if(!$upgrade.PreserveConfig -or $upgrade.CustomDeclines.Count -ne 1 -or $upgrade.CustomDeclines[0] -ne 'Preview' -or (Get-FileHash -LiteralPath $installed).Hash -ne $before){throw 'Upgrade plan changed site policy'}
    "Verified $($expected.Count) packaged files, checksum, fresh plan and upgrade plan."
}finally{
    $env:ProgramFiles=$previousProgramFiles
    if((Split-Path $stage) -ine $tempRoot -or (Split-Path $stage -Leaf) -notmatch '^WsusReleaseTest-[a-f0-9]{32}$'){throw 'Unexpected cleanup path'}
    if(Test-Path -LiteralPath $stage){Remove-Item -LiteralPath $stage -Recurse -Force}
}
