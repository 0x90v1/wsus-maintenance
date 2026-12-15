#requires -Version 5.1
# Author: Andreas K.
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
    $config=Get-Content (Join-Path $stage 'Maintenance.example.json') -Raw -Encoding UTF8|ConvertFrom-Json
    $config.HostName=$env:COMPUTERNAME
    $config.Fqdn='wsus.example.invalid'
    $config.CalendarStartMonth='2026-01'
    $config.BackupDirectory=Join-Path $stage 'BackupFixture'
    $configSource=Join-Path $stage 'site.json'
    $config|ConvertTo-Json -Depth 20|Set-Content -LiteralPath $configSource -Encoding UTF8
    $installer=Join-Path $stage Install-WsusMaintenance.ps1
    # Exercise the installer's actual legacy-retirement loop against tagged 1.5 files.
    # These disposable fixtures never load modules, configure a task or connect to WSUS.
    $ast=[Management.Automation.Language.Parser]::ParseFile($installer,[ref]$null,[ref]$null)
    $manifestNode=$ast.Find({param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -ceq '$legacyHelpers'},$true)
    $loop=$ast.Find({param($n) $n -is [Management.Automation.Language.ForEachStatementAst] -and $n.Condition.Extent.Text -eq '$legacyHelpers.Keys'},$true)
    if(!$manifestNode -or !$loop){throw 'Missing legacy migration code'}
    $cleanupLoop=[scriptblock]::Create($loop.Extent.Text)
    $legacyHelpers=$manifestNode.Right.Expression.SafeGetValue()
    $baseline=Join-Path $stage 'baseline.zip'
    $helperNames=@($legacyHelpers.Keys)
    git -C $root archive --format=zip --output=$baseline '46dd0c487e8ce2b17b5fd1d1baf193e9d06569e5' -- $helperNames
    if($LASTEXITCODE){throw 'The 1.5.0 baseline commit is required for upgrade regression tests'}
    $original=Join-Path $stage 'baseline'
    [IO.Compression.ZipFile]::ExtractToDirectory($baseline,$original)
    foreach($variant in 'LF','CRLF','Edited'){
        & {
            $root=Join-Path $stage $variant
            $null=[IO.Directory]::CreateDirectory($root)
            $previous=@{}
            $changed=[Collections.Generic.List[string]]::new()
            foreach($name in $helperNames){
                $text=[Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes((Join-Path $original $name))).Replace("`r`n","`n")
                if($variant -eq 'CRLF'){$text=$text.Replace("`n","`r`n")}
                if($variant -eq 'Edited'){$text+="`n# Local customization"}
                [IO.File]::WriteAllBytes((Join-Path $root $name),[Text.Encoding]::UTF8.GetBytes($text))
            }
            . $cleanupLoop
            $remaining=@(Get-ChildItem -LiteralPath $root -File).Count
            if($variant -eq 'Edited'){
                if($changed.Count -or $remaining -ne $helperNames.Count){throw 'Edited helpers were retired'}
            }elseif($remaining -or $changed.Count -ne $helperNames.Count){throw "Legacy migration failed for $variant"}
        }
    }
    $fresh=& $installer -NonInteractive -ConfigPath $configSource -WhatIf
    if($fresh.PreserveConfig -or $fresh.CustomDeclines.Count -or (Test-Path $env:ProgramFiles)){throw 'Fresh plan changed state or enabled declines'}
    # Exercise the actual discovery, rename and recovery code in a disposable tree.
    & {
        foreach($fn in 'Find-PreviousSite','Set-SiteLayout','Get-MigrationTasks'){
            $node=$ast.Find({param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $fn},$true)
            . ([scriptblock]::Create($node.Extent.Text))
        }
        $root=Join-Path $env:ProgramFiles 'WSUS Maintenance'
        $configFile=Join-Path $root Maintenance.json
        $old=Join-Path $env:ProgramFiles 'WSUS Legacy'
        $null=[IO.Directory]::CreateDirectory((Join-Path $old Logs))
        [IO.File]::WriteAllText((Join-Path $old VERSION),'1.7.0')
        foreach($leaf in 'Legacy.example.json','Legacy.json','ApprovalState.json','Logs\sample.json','Invoke-Wsus.ps1'){
            [IO.File]::WriteAllText((Join-Path $old $leaf),$leaf)
        }
        $site=Find-PreviousSite
        if($site.Directory -ne $old){throw 'Previous site not detected'}
        $scheduled=@(foreach($name in 'WSUS Legacy','WSUS Filtered Approvals'){
            $arg=if($name -eq 'WSUS Legacy'){'"'+$old+'\Invoke-Wsus.ps1" -Mode Scheduled -Apply'}else{'"'+$old+'\Invoke-WsusApprovals.ps1" -RuleIds "3,4" -SinceUtc "2026-01-01T00:00:00Z" -Apply'}
            [pscustomobject]@{TaskName=$name;TaskPath='\';State='Ready';Principal=@{UserId='SYSTEM'};Settings=@{Enabled=$true}
                Actions=@([pscustomobject]@{Execute="$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe";WorkingDirectory=$old;Arguments='-NoProfile -NonInteractive -File '+$arg})}
        })
        function Get-ScheduledTask {$scheduled}
        function Export-ScheduledTask($TaskPath,$TaskName){
            '<Task><RegistrationInfo><URI>old</URI><Author>old</Author><Description>old</Description></RegistrationInfo><Actions><Exec><WorkingDirectory>old</WorkingDirectory><Arguments>old</Arguments></Exec></Actions></Task>'
        }
        $plans=@(Get-MigrationTasks $site)
        if($plans.Count -ne 2 -or $plans[0].NewName -ne 'WSUS Maintenance' -or $plans[1].NewName -ne 'WSUS Filtered Approvals'){throw 'Unexpected task names'}
        foreach($plan in $plans){
            $action=([xml]$plan.Updated).Task.Actions.Exec
            if($action.WorkingDirectory -ne $root -or $action.Arguments -cne ($scheduled|Where-Object TaskName -eq $plan.Name).Actions[0].Arguments.Replace($old,$root)){throw 'Task arguments changed'}
        }
        $scheduled[0].State='Running'
        $rejected=$false
        try{$null=Get-MigrationTasks $site}catch{$rejected=$true}
        if(!$rejected){throw 'Accepted running task'}
        $liveConfig=Join-Path $old 'Legacy.json'
        [IO.File]::Copy($configSource,$liveConfig,$true)
        $snapshot=(Get-FileHash $liveConfig).Hash
        $preview=& $installer -NonInteractive -WhatIf
        if(!$preview.PreserveConfig -or $preview.PreviousDirectory -ne $old -or $preview.Destination -ne $root -or
           (Test-Path $root) -or (Get-FileHash $liveConfig).Hash -ne $snapshot){throw 'Migration preview changed the installation'}
        [IO.File]::WriteAllText($liveConfig,'Legacy.json')
        Set-SiteLayout $site
        foreach($leaf in 'Maintenance.json','Maintenance.example.json','ApprovalState.json','Logs\sample.json'){
            if([IO.File]::ReadAllText((Join-Path $root $leaf)) -cne $leaf.Replace('Maintenance','Legacy')){throw "Migration mismatch: $leaf"}
        }
        Set-SiteLayout $site -Restore
        if((Test-Path $root) -or !(Test-Path $site.Config) -or !(Test-Path (Join-Path $old $site.Example))){throw 'Rollback mismatch'}
        $null=[IO.Directory]::CreateDirectory($root)
        $rejected=$false
        try{$null=Find-PreviousSite}catch{$rejected=$true}
        if(!$rejected){throw 'Accepted conflicting installations'}
        # Keep the second installation plan separate from these migration fixtures.
        [IO.Directory]::Move($old,(Join-Path $stage 'PreviousFixture'))
    }

    $destination=Join-Path $env:ProgramFiles 'WSUS Maintenance'
    $null=[IO.Directory]::CreateDirectory($destination)
    $config.Filters.Preview=$true
    $installed=Join-Path $destination Maintenance.json
    $config|ConvertTo-Json -Depth 20|Set-Content -LiteralPath $installed -Encoding UTF8
    $before=(Get-FileHash -LiteralPath $installed).Hash
    $upgrade=& $installer -NonInteractive -WhatIf
    if(!$upgrade.PreserveConfig -or $upgrade.CustomDeclines.Count -ne 1 -or $upgrade.CustomDeclines[0] -ne 'Preview' -or (Get-FileHash -LiteralPath $installed).Hash -ne $before){throw 'Upgrade plan changed site policy'}
    "Verified $($expected.Count) packaged files, checksum, fresh plan, migration, task paths, rollback and upgrade plan."
}finally{
    $env:ProgramFiles=$previousProgramFiles
    if((Split-Path $stage) -ine $tempRoot -or (Split-Path $stage -Leaf) -notmatch '^WsusReleaseTest-[a-f0-9]{32}$'){throw 'Unexpected cleanup path'}
    if(Test-Path -LiteralPath $stage){Remove-Item -LiteralPath $stage -Recurse -Force}
}
