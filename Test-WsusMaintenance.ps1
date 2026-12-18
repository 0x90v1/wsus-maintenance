# Author: Andreas K.
<#
.SYNOPSIS
Runs the offline regression suite using local fixtures and simulated maintenance steps.
.DESCRIPTION
Use Windows PowerShell 5.1. Tests cover the calendar, decline rules, report
formats and command dispatch without connecting to WSUS or modifying its database.
#>
$ErrorActionPreference='Stop'
$root=$PSScriptRoot
$cfg=Get-Content -LiteralPath (Join-Path $root 'Maintenance.example.json') -Encoding UTF8 -Raw|ConvertFrom-Json
$asts=@{}
foreach($f in Get-ChildItem $root -Filter '*.ps1'){
    $parseErrors=$null
    $asts[$f.Name]=[Management.Automation.Language.Parser]::ParseFile($f.FullName,[ref]$null,[ref]$parseErrors)
    if($parseErrors){throw ($parseErrors.Message -join ', ')}
}
. (Join-Path $root 'WsusRules.ps1')
. (Join-Path $root 'WsusOperations.ps1')
. (Join-Path $root 'WsusDatabase.ps1')
$tested=0
function Assert-Case($name,$value){if(!$value){throw "Failed: $name"};$script:tested++}
& {
    $gate=[pscustomobject]@{Timeout=-1}
    $gate|Add-Member ScriptMethod WaitOne {param($ms) $this.Timeout=$ms;return ($ms -gt 0)}
    Assert-Case 'Live routine waits up to five minutes' ((Enter-WsusMaintenanceLock $gate $true) -and $gate.Timeout -eq 300000)
    Assert-Case 'Other modes fail fast' (!(Enter-WsusMaintenanceLock $gate $false) -and !$gate.Timeout)
    $fn=$asts['Install-WsusMaintenance.ps1'].Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Set-StandardSchedule'},$true)
    . ([scriptblock]::Create($fn.Extent.Text))
    [xml]$daily='<Task xmlns="urn:test"><Triggers><CalendarTrigger><ScheduleByDay><DaysInterval>1</DaysInterval></ScheduleByDay></CalendarTrigger></Triggers><Settings><Enabled>false</Enabled></Settings></Task>'
    [xml]$approval='<Task><Triggers><TimeTrigger><StartBoundary>2026-01-01T13:15:00+01:00</StartBoundary><Repetition><Interval>PT15M</Interval></Repetition></TimeTrigger></Triggers><Actions><Exec><Arguments>-Apply</Arguments></Exec></Actions></Task>'
    foreach($pass in 1,2){
        Set-StandardSchedule $daily $true 0
        Set-StandardSchedule $approval $false 0
    }
    $retry=$daily.Task.Settings.RestartOnFailure
    Assert-Case 'Three retries ten minutes apart' ($retry.Interval -eq 'PT10M' -and [string]$retry.Count -eq '3' -and $daily.Task.Settings.Enabled -eq 'false')
    Assert-Case 'Approval phase and evidence are idempotent' ($approval.Task.Triggers.TimeTrigger.StartBoundary -eq '2026-01-01T13:20:00+01:00' -and $approval.Task.Actions.Exec.Arguments -eq '-Apply -ReportRetries')
    Set-StandardSchedule $approval $false 58
    Assert-Case 'Custom minute wraps to next phase' ($approval.Task.Triggers.TimeTrigger.StartBoundary -like '*T13:18:*')
    $approval.Task.Triggers.TimeTrigger.Repetition.Interval='PT5M'
    $rejected=$false
    try{Set-StandardSchedule $approval $false 0}catch{$rejected=$true}
    Assert-Case 'Reject custom cadence' $rejected
}
foreach($pair in @(@('2026-01-01','Quarterly'),@('2026-02-01','Monthly'),@('2026-02-02','Daily'),@('2026-10-01','Quarterly'))){
    Assert-Case "Calendar $($pair[0])" ((Get-RunPeriod $cfg ([datetime]$pair[0]) Scheduled) -eq $pair[1])
}
$first=[datetime]'2027-03-01'
$today=[datetime]'2027-03-02'
$plan=Get-WsusCalendarPlan $cfg $today $first @()
Assert-Case 'Catch up a missed month' ($plan.Period -eq 'Monthly' -and $plan.CatchUp -and $plan.DueMonth -eq '2027-03')
$record=[pscustomobject]@{Host=$cfg.HostName;Period='Monthly';Mode='Scheduled';Apply=$true;CalendarDue='2027-03';State='Completed';StartUTC=$today;EndUTC=$today;MaintenanceCompletedUTC=$null}
Assert-Case 'Run monthly maintenance only once' ((Get-WsusCalendarPlan $cfg $today $first @($record)).Period -eq 'Daily')
Assert-Case 'Catch up a missed quarter' ((Get-WsusCalendarPlan $cfg ([datetime]'2027-04-03') $first @($record)).Period -eq 'Quarterly')
$record.State='Failed'
Assert-Case 'Process the oldest due month first' ((Get-WsusCalendarPlan $cfg ([datetime]'2027-04-03') $first @($record)).DueMonth -eq '2027-03')
$record.State='MailFailed';$record.MaintenanceCompletedUTC=$today
Assert-Case 'A mail failure does not repeat completed maintenance' ((Get-WsusCalendarPlan $cfg $today $first @($record)).Period -eq 'Daily')
$record.State='Completed';$record.Apply=$false
Assert-Case 'A simulation does not complete a period' ((Get-WsusCalendarPlan $cfg $today $first @($record)).Period -eq 'Monthly')
$record.Apply=$true;$record.CalendarDue=$null;$record.Mode='Quarterly';$record.Period='Quarterly'
Assert-Case 'Manual quarterly maintenance covers its month' ((Get-WsusCalendarPlan $cfg $today $first @($record)).Period -eq 'Daily')
$record.Period='Monthly';$record.Mode='Monthly';$record.StartUTC=[datetime]'2027-04-02'
Assert-Case 'Monthly maintenance cannot replace a due quarterly run' ((Get-WsusCalendarPlan $cfg ([datetime]'2027-04-03') ([datetime]'2027-04-01') @($record)).Period -eq 'Quarterly')
Assert-Case 'New installations have no custom decline rules' (@(Get-DeclineRules $cfg Monthly).Count -eq 0)
# Exercise a historical opt-in policy in memory, independent of installation defaults.
$testFilters=@(
    'Superseded','SupersededDefinitionUpdates','SupersededUpgrades','Expired','Preview'
    'Itanium','Beta','IE7','IE8','IE9'
    'IE10','SharepointUpdates','ComputerUpdates32bit','Embedded','ARM64'
    'WinXP','Windows7','Microsoft_Edge','Microsoft_Office','SpecificLanguageUpdates'
    'Win10_1507','Win10_1511','Win10_1607','Win10_1703','Win10_1709'
    'Win10_1803','Win10_1809','Win10_1903','Win10_1909','Win10_2004'
    'Win10_20H2','Win10_21H1','Win10_21H2','Win10_22H2','Win11_21H2'
    'Win11_22H2','Win11_23H2','Win11_24H2','Win11_25H2','Server_2012_R2'
    'Server_2016','EdgeWebView2Runtime_x86','EdgeWebView2Runtime_ARM64'
)
foreach($name in $testFilters){$cfg.Filters.$name=$true}
$monthly=@(Get-DeclineRules $cfg Monthly)
$daily=@(Get-DeclineRules $cfg Daily)
Assert-Case 'Two daily rules' ($daily.Count -eq 2)
Assert-Case '53 main rules' ($cfg.Filters.PSObject.Properties.Name.Count -eq 53)
Assert-Case '55 language options' ($cfg.Languages.PSObject.Properties.Name.Count -eq 55)
Assert-Case '43 enabled main rules' (@($cfg.Filters.PSObject.Properties|Where-Object Value).Count -eq 43)
function FakeUpdate($title){
    [pscustomobject]@{Title=$title;CreationDate=[datetime]'2026-01-01';IsDeclined=$false;IsSuperseded=$false;PublicationState='Published';
        UpdateSource='MicrosoftUpdate';ProductTitles=@();ProductFamilyTitles=@();LegacyName='';UpdateClassificationTitle='Security Updates'}
}
foreach($case in @(
    @('Preview for Windows 11','Preview'),@('Update for Windows 10 Version 21H2','Win10_21H2'),
    @('Update for Windows Server 2016',''),@('Update for Windows Server 2025',''),
    @('Windows 11 Version 25H2 x64','Win11_25H2'),@('Windows 11, version 24H2 for x64','Win11_24H2'),
    @('Windows 10 Version 22H2 for x64','Win10_22H2'),@('Windows 11 Version 26H2 x64',''),
    @('Microsoft Edge-WebView2 Runtime for x86 based Editions','EdgeWebView2Runtime_x86'),
    @('Microsoft Edge-WebView2 Runtime for ARM64 based Editions','EdgeWebView2Runtime_ARM64'),
    @('Microsoft Edge-WebView2 Runtime for x64 based Editions',''),
    @('Feature update fr-fr','SpecificLanguageUpdates'),
    @('Feature update de-de',''),@('Feature update en-us',''),@('Microsoft Edge-Dev Channel for x64 based Editions','Microsoft_Edge/Dev'),
    @('Microsoft Edge-Stable Channel x64',''),@('Security Update for Office 2016 x64',''),
    @('Microsoft 365 Apps x64',''),@('Cumulative update ARM64-based systems','ARM64')
)){
    $why=@(Get-DeclineReasons (FakeUpdate $case[0]) $monthly $cfg ([datetime]::UtcNow))
    if($case[1]){Assert-Case $case[0] ($case[1] -in $why)}else{Assert-Case $case[0] (!$why.Count)}
}
$u=FakeUpdate 'Monthly quality update'
foreach($case in @(
 @('Microsoft 365 Apps Update for Windows 7','Microsoft 365 Apps/Office 2019/Office LTSC','Windows7',$false),
 @('Shared Windows 7 update','Windows 7|Windows Server 2008 R2','Windows7',$false),
 @('Security update','Windows 7','Windows7',$true),
 @('Shared Windows Server 2016 update','Windows Server 2016|Windows 10','Server_2016',$false),
 @('Security update','Windows Server 2016','Server_2016',$true),
 @('Office update','Office 2016','Microsoft_Office/Office 2016',$true),
 @('Feature update en-us x86','Windows','ComputerUpdates32bit',$false),
 @('Update for x86-based Systems','Windows','ComputerUpdates32bit',$true))){
    $sample=FakeUpdate $case[0];$sample.ProductTitles=@($case[1].Split('|'))
    $why=@(Get-DeclineReasons $sample $monthly $cfg ([datetime]::UtcNow))
    Assert-Case "$($case[0]) / $($case[1])" (($case[2] -in $why) -eq $case[3])
}
$u.ProductTitles=@('Windows 10, version 1903 and later')
Assert-Case 'A shared product category cannot identify an exact OS version' (@(Get-DeclineReasons $u $monthly $cfg ([datetime]::UtcNow)).Count -eq 0)
$u.IsSuperseded=$true;$u.UpdateClassificationTitle='Definition Updates'
Assert-Case 'Separate definitions' ((@(Get-DeclineReasons $u $monthly $cfg ([datetime]::UtcNow)) -join ',') -eq 'SupersededDefinitionUpdates')
$u.UpdateClassificationTitle='Upgrades'
Assert-Case 'Separate upgrades' ((@(Get-DeclineReasons $u $monthly $cfg ([datetime]::UtcNow)) -join ',') -eq 'SupersededUpgrades')
$u.IsDeclined=$true
Assert-Case 'Repeated run' (@(Get-DeclineReasons $u $monthly $cfg ([datetime]::UtcNow)).Count -eq 0)
foreach($p in 'C:\ProgramData\Example','C:\ProgramData\Example\data','C:\ProgramData\Example-a\..\Example','\\offline.invalid\unused','C:\'){
    $rejected=$false;try{$null=Get-RegularDirectory $p}catch{$rejected=$true}
    Assert-Case "Path protection $p" $rejected
}
$main=$asts['Invoke-Wsus.ps1']
function Import-TestFunction($name){
    $f=$main.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true)
    if(!$f){throw "Missing test function: $name"}
    $declaration=[scriptblock]::Create($f.Extent.Text)
    . $declaration
    (Get-Command $name -CommandType Function).ScriptBlock
}
$save=Import-TestFunction 'Save-Run'
$render=Import-TestFunction 'Render-Report'
$jsonPath=Join-Path ([IO.Path]::GetTempPath()) ("WSUS-Test-"+[guid]::NewGuid().ToString('N')+'.json')
$steps=[Collections.Generic.List[object]]::new()
$run=[ordered]@{State='Running';Host='offline';Steps=$steps}
try{
    & $save
    $run.State='Failed'
    $run.Error='Test <Error>'
    & $save
    Assert-Case 'Atomic report update' ((Get-Content $jsonPath -Raw|ConvertFrom-Json).State -eq 'Failed')
    Assert-Case 'HTML encodes error text' ((& $render -Html) -match '&lt;Error&gt;')
}finally{[IO.File]::Delete($jsonPath);[IO.File]::Delete($jsonPath+'.tmp')}

# Verify that a long report can be opened by a PDF reader using its byte offsets.
$pdfFile=[IO.Path]::ChangeExtension($jsonPath,'.pdf')
try{
    for($i=0;$i -lt 100;$i++){$steps.Add(@{Name="Check ($i)";State='Completed'})}
    & (Import-TestFunction 'Export-PdfReport') $pdfFile
    $pdf=[Text.Encoding]::GetEncoding(1252).GetString([IO.File]::ReadAllBytes($pdfFile))
    Assert-Case 'PDF contains three pages' ($pdf -match '/Type /Pages /Count 3\b')
    Assert-Case 'Valid PDF cross-reference' ($pdf -match 'startxref\s+(\d+)' -and $pdf.Substring([int]$Matches[1],4) -eq 'xref')
    $offsets=[regex]::Matches($pdf,'(?m)^(\d{10}) 00000 n ')
    $ok=$true
    for($i=0;$i -lt $offsets.Count;$i++){
        $pos=[int]$offsets[$i].Groups[1].Value
        if(!$pdf.Substring($pos).StartsWith("$($i+1) 0 obj")){$ok=$false}
    }
    Assert-Case 'Valid PDF object offsets' ($offsets.Count -eq 9 -and $ok)
}finally{$steps.Clear();[IO.File]::Delete($pdfFile)}

# Exercise the actual routine dispatcher without site, SQL or changes.
$routine=Import-TestFunction 'Invoke-Routine'
function Step([string]$Name,[scriptblock]$Work){$sequence.Add($Name)}
foreach($period in 'First','Daily','Monthly','Quarterly'){
    $Mode=$period
    $sequence=[Collections.Generic.List[string]]::new()
    & $routine
    Assert-Case "Cleanup and statistics $period" ('WSUS Cleanup Wizard' -in $sequence -and $sequence[-1] -eq 'Database metrics')
    Assert-Case "Backup schedule $period" (('SUSDB backup' -in $sequence) -eq ($period -ne 'Daily'))
    Assert-Case "Manual shrink $period" (('SQL file sizes' -in $sequence) -eq ($period -eq 'Monthly'))
    Assert-Case "Manual orphan cleanup $period" (('Orphaned data' -in $sequence) -eq ($period -eq 'Daily'))
}
foreach($Mode in 'Scheduled','Audit'){
    foreach($period in 'Daily','Monthly','Quarterly'){
        $sequence.Clear()
        & $routine
        Assert-Case "Monthly shrink $Mode $period" (('SQL file sizes' -in $sequence) -eq ($period -ne 'Daily'))
        Assert-Case "Daily orphan cleanup $Mode $period" ('Orphaned data' -in $sequence)
    }
}

$write=$false
$det=[guid]::NewGuid()
$dbCalls=[Collections.Generic.List[string]]::new()
function Invoke-Db([string]$Sql,[hashtable]$Parameters=@{},[switch]$Rows){
    $dbCalls.Add($Sql)
    if(!$Rows){throw 'SQL write attempted in preview'}
    if($Sql -like 'SELECT DISTINCT u.UpdateID*'){[pscustomobject]@{Id=$det}}
    else{[pscustomobject]@{N=1}}
}
$observed=Remove-TestDetectoids
Assert-Case 'Detectoid preview reads candidates' ($observed.Before -eq 1 -and $observed.Remaining -eq 1 -and $dbCalls.Count -eq 2)
$callsBefore=$dbCalls.Count
$observed=Invoke-RowCleanup 'tbPrerequisiteDependency' 'p' $orphanWhere
Assert-Case 'Orphan preview preserves all rows' ($observed.Candidates -eq 1 -and $dbCalls.Count -eq $callsBefore+1)
& {
    $write=$true
    function Invoke-Db([string]$Sql,[hashtable]$Parameters=@{},[switch]$Rows){
        if($Sql -like 'SELECT COUNT_BIG*'){return [pscustomobject]@{N=10000005}}
        Assert-Case 'SQL batch and upper limit' ($Parameters.batch -eq 4000 -and $Parameters.maximum -eq 10000000)
        Assert-Case 'Bounded final deletion batch' ($Sql -match '@maximum-@removed' -and $Sql -match 'DELETE TOP \(@batchRows\)' -and $Sql -match 'SET @affected=@@ROWCOUNT')
        [pscustomobject]@{Removed=10000000}
    }
    $result=Invoke-RowCleanup 'tbPrerequisiteDependency' 'p' $orphanWhere -Maximum $cfg.OrphanMaxRows
    Assert-Case 'Report includes the limit and actual count' ($result.Candidates -eq 10000005 -and $result.Planned -eq 10000000 -and $result.Removed -eq 10000000)
}
$specs=@(Get-WsusIndexDefinitions)
Assert-Case 'Seven unique index definitions' ($specs.Count -eq 7 -and @($specs.Name|Sort-Object -Unique).Count -eq 7)
$complex=$specs|Where-Object Table -eq 'tbDeadDeployment'
Assert-Case 'Composite key and all INCLUDE columns' ($complex.Keys -eq 'TargetGroupTypeID,LastChangeNumber,UpdateType' -and $complex.Includes -eq 'TargetGroupID,UpdateID,RevisionNumber')
$sample=[pscustomobject]@{Run='Example';Host='TESTSERVER';Mode='Daily';State='Completed';Steps=@(@{Name='Finding';State='Completed';Result=@(@{Value='<Check>'})})}
Assert-Case 'Queued report encodes each value' ((Format-QueuedReport $sample -Html) -match '(?:&lt;|\\u003c)Check(?:&gt;|\\u003e)')
& {
    $sid='S-1-5-20'
    $granted=Test-WsusAccess 'TestShare' $sid Read 'D:(A;;FA;;;NS)'
    $denied=Test-WsusAccess 'TestShare' $sid FullControl 'D:(D;;FA;;;NS)'
    Assert-Case 'Explicit read grant' ($granted.State -eq 'OK')
    Assert-Case 'Explicit denial reported' ($denied.State -eq 'Warning')
}
$allTools=@(($main.ParamBlock.Parameters|Where-Object {$_.Name.VariablePath.UserPath -eq 'Tool'}).Attributes|Where-Object {$_.TypeName.Name -eq 'ValidateSet'}|ForEach-Object {$_.PositionalArguments|ForEach-Object Value})
$selector=$main.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-SelectedTool'},$true)
$cases=@($selector.Body.Find({param($n)$n -is [Management.Automation.Language.SwitchStatementAst]},$true).Clauses|ForEach-Object {$_.Item1.Value})
Assert-Case 'All tools are reachable' (!(Compare-Object ($allTools|Sort-Object) ($cases|Sort-Object)))
# Intentionally fail a step and check that the journal contains the original message.
$stepBody=Import-TestFunction 'Step'
Set-Item Function:Save-Run -Value $save
$run.State='Running';$steps.Clear()
try{
    $failed=$false;try{& $stepBody 'Test failure' {throw 'simulated database error'}}catch{$failed=$true}
    $journal=Get-Content -Raw -LiteralPath $jsonPath|ConvertFrom-Json
    Assert-Case 'Journal includes errors' ($failed -and $journal.Steps[0].State -eq 'Failed' -and $journal.Steps[0].Error -eq 'simulated database error')
}finally{[IO.File]::Delete($jsonPath);[IO.File]::Delete($jsonPath+'.tmp')}
function Invoke-Db([string]$Sql,[hashtable]$Parameters=@{},[switch]$Rows){
    if($Sql -match 'DBCC CHECKDB'){if($fakeCorrupt){[pscustomobject]@{MessageText='consistency error'}};return}
    $dbCalls.Add($Sql)
}
$check=Import-TestFunction 'Test-SusDatabase'
$fakeCorrupt=$false
Assert-Case 'Empty CHECKDB result passes' ((& $check) -match 'reported no')
$fakeCorrupt=$true
$exception=$null
try{& $check}catch{$exception=$_.Exception.Message}
Assert-Case 'CHECKDB findings fail the run' ($exception -match 'consistency error')
$switchTrigger=Import-TestFunction 'Switch-OsLabelTrigger'
$script:verifiedBackup='simulation only'
function Update-OsLabels {throw 'Trigger test failure'}
$dbCalls.Clear()
try{& $switchTrigger}catch{$exception=$_.Exception.Message}
Assert-Case 'Failed trigger takeover rolls back' ($dbCalls.Count -eq 3 -and $dbCalls[2] -match 'ROLLBACK' -and $exception -eq 'Trigger test failure')
$journalTest=Join-Path ([IO.Path]::GetTempPath()) ('WSUS-Journal-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -Type Directory -Path $journalTest
$testLogs=Join-Path $journalTest 'Logs'
$null=New-Item -Type Directory -Path $testLogs
$testFiles=@()
try{
    $reader=Join-Path $root 'Get-WsusLog.ps1'
    $localReader=Join-Path $journalTest 'Get-WsusLog.ps1'
    Copy-Item -LiteralPath $reader -Destination $localReader
    $testFiles+=$localReader
    foreach($status in 'Preview','Completed','Failed','Running','ReadError'){
        $id='20261207-110000-'+[guid]::NewGuid().ToString('N')
        $file=Join-Path $testLogs ($id+'.json')
        $testFiles+=$file
        $record=@{Run=$id;Mode='Daily';StartUTC='2026-12-07T10:00:00Z';State=$status;Apply=($status -eq 'Completed');Steps=@()}
        if($status -ne 'Running'){$record.EndUTC='2026-12-07T10:00:13Z'}
        if($status -eq 'Preview'){$record.Steps=@(@{Name='Health';Result=@(@{Check='IIS';State='Warning'})})}
        if($status -eq 'Failed'){$record.MailError='Test SMTP'}
        if($status -eq 'ReadError'){[IO.File]::WriteAllText($file,'{')}else{$record|ConvertTo-Json -Depth 5|Set-Content -LiteralPath $file -Encoding UTF8}
    }
    $data=@(& $localReader)
    Assert-Case 'Reader defaults to the Logs subfolder' ($data.Count -eq 5 -and @($data|Where-Object {(Split-Path $_.Path) -ne $testLogs}).Count -eq 0)
    Assert-Case 'All run states including read errors' ($data.Count -eq 5 -and 'ReadError' -in $data.State)
    $preview=$data|Where-Object State -eq Preview
    Assert-Case 'Duration and warning' ($preview.Seconds -eq 13 -and $preview.Warnings -contains 'IIS')
    Assert-Case 'Report errors are visible' (($data|Where-Object State -eq Failed).Error -eq 'Test SMTP')
    Assert-Case 'Run without an end time' ($null -eq ($data|Where-Object State -eq Running).Seconds)
    Assert-Case 'Problem filter' (@(& $reader -Path $testLogs -ProblemsOnly).Count -eq 4)
    Assert-Case 'Live filter retains unreadable journals' (@(& $reader -Path $testLogs -LiveOnly).Count -eq 2)
    Assert-Case 'Time filter retains unreadable journals' (@(& $reader -Path $testLogs -Since ([datetimeoffset]'2026-12-08T00:00:00Z')).Count -eq 1)
    foreach($case in 'MissingEnd','Reversed','FailedStep','RunningStep','Finalization'){
        $id='20261207-113000-'+[guid]::NewGuid().ToString('N')
        $file=Join-Path $testLogs ($id+'.json')
        $testFiles+=$file
        $record=@{Run=$id;Mode=$case;StartUTC='2026-12-07T10:00:00Z';EndUTC='2026-12-07T10:01:00Z';State='Completed'}
        switch($case){
            'MissingEnd' {$record.Remove('EndUTC')}
            'Reversed' {$record.EndUTC='2026-12-07T09:59:00Z'}
            'FailedStep' {$record.Steps=@(@{Name='Backup';State='Failed'})}
            'RunningStep' {$record.Steps=@(@{Name='Cleanup';State='Running'})}
            'Finalization' {$record.FinalizationError='Report failed'}
        }
        $record|ConvertTo-Json -Depth 5|Set-Content -LiteralPath $file -Encoding UTF8
        $problems=@(& $reader -Path $testLogs -Mode $case -ProblemsOnly)
        Assert-Case "Problem filter retains $case" ($id -in $problems.Run)
    }
    $serviceLog=Join-Path $testLogs 'SoftwareDistribution.log.old'
    $testFiles+=$serviceLog
    $client=[pscustomobject]@{Id=[guid]::NewGuid();FullDomainName='client.example.test'}
    $byIp=@{'192.0.2.1'=@($client)}
    $faultLine="2020-01-01 11:59:59.999 UTC Warning w3wp.1 SoapUtilities.CreateException ThrowException: actor = https://example.test/ReportingWebService/ReportingWebService.asmx, ErrorCode=CookieExpired, Message=, Client=$($client.Id)"
    @($faultLine,$faultLine.Replace('CookieExpired','ServerChanged'),$faultLine.Replace('ReportingWebService','ClientWebService')) | Set-Content -LiteralPath $serviceLog -Encoding UTF8
    $at=[datetime]::SpecifyKind([datetime]'2020-01-01T12:00:00','Utc')
    $faults=@(Read-WsusCookieFaults $testLogs $at $at.AddSeconds(10))
    Assert-Case 'Only reporting cookie faults qualify' ($faults.Count -eq 1 -and $faults[0].Source -eq 'SoftwareDistribution.log.old:1')
    $bad=[pscustomobject]@{UTC=$at;File='example.log';Line=7;IP='192.0.2.1';Agent='Windows-Update-Agent/Test';Status='500';Sub='0';Win32='0'}
    $good=$bad.PSObject.Copy()
    $good.Line=9
    $good.Status='200'
    $pair=@($bad,$good)
    $resolved=@(Resolve-WsusReportingRetries $pair $byIp $faults)
    Assert-Case 'Same-second retry with source lines' ($resolved.Count -eq 1 -and $resolved[0].RetrySource -eq 'example.log:9')
    Assert-Case 'Match a retry to the exact service warning' ($resolved[0].FaultKey -ceq '2020-01-01 11:59:59.999|w3wp.1')
    Assert-Case 'No evidence keeps the warning' (@(Resolve-WsusReportingRetries $pair $byIp @()).Count -eq 0)
    Assert-Case 'A missing retry keeps the warning' (@(Resolve-WsusReportingRetries @($bad) $byIp $faults).Count -eq 0)
    Assert-Case 'Ambiguous fault keeps the warning' (@(Resolve-WsusReportingRetries $pair $byIp ($faults+$faults)).Count -eq 0)
    Assert-Case 'One fault cannot resolve two failures' (@(Resolve-WsusReportingRetries ($pair+$pair) $byIp $faults).Count -eq 1)
    $good.UTC=$at.AddSeconds(6)
    Assert-Case 'Late retry keeps the warning' (@(Resolve-WsusReportingRetries $pair $byIp $faults).Count -eq 0)
    $good.UTC=$at
    $bad.Status='503'
    Assert-Case 'Service unavailability remains visible' (@(Resolve-WsusReportingRetries $pair $byIp $faults).Count -eq 0)
    $bad.Status='500'
    $byIp[$bad.IP]=@($client,$client)
    Assert-Case 'Shared IP keeps the warning' (@(Resolve-WsusReportingRetries $pair $byIp $faults).Count -eq 0)
    $byIp[$bad.IP]=@([pscustomobject]@{Id=[guid]::NewGuid()})
    Assert-Case 'Reassigned IP keeps the warning' (@(Resolve-WsusReportingRetries $pair $byIp $faults).Count -eq 0)
}finally{foreach($file in $testFiles){if([IO.File]::Exists($file)){[IO.File]::Delete($file)}};[IO.Directory]::Delete($testLogs);[IO.Directory]::Delete($journalTest)}
$w3cFile=Join-Path ([IO.Path]::GetTempPath()) ('WsusMaintenance-W3C-'+[guid]::NewGuid().ToString('N')+'.log')
try{
    @(
        '#Fields: c-ip date time cs-method cs-uri-stem sc-status sc-substatus sc-win32-status cs(User-Agent)'
        '192.0.2.1 2026-12-05 12:00:00 POST /ReportingWebService/ReportingWebService.asmx 200 0 0 Windows-Update-Agent/Test'
        '192.0.2.1 2026-12-07 12:00:00 POST /ReportingWebService/ReportingWebService.asmx 200 0 0 Windows-Update-Agent/Test'
        '192.0.2.1 2026-12-07 12:00:02 GET /ReportingWebService/ReportingWebService.asmx 200 0 0 Probe'
        '#Fields: date time c-ip cs-method cs-uri-stem sc-status sc-substatus sc-win32-status cs(User-Agent)'
        '2026-12-07 12:01:00 192.0.2.2 POST /ReportingWebService/ReportingWebService.asmx 503 2 0 Windows-Update-Agent/Test'
    )|Set-Content -LiteralPath $w3cFile -Encoding ASCII
    $posts=@(Read-WsusReportingPosts @((Get-Item $w3cFile)) ([datetime]'2026-12-07') ([datetime]'2026-12-08'))
    Assert-Case 'W3C date and POST filters' ($posts.Count -eq 2)
    Assert-Case 'W3C field changes and source line' ($posts[0].IP -eq '192.0.2.1' -and $posts[0].Line -eq 3 -and $posts[1].Line -eq 6 -and $posts[1].Status -eq '503' -and $posts[1].Sub -eq '2')
    Assert-Case 'W3C UTC' ($posts[0].UTC.Kind -eq 'Utc')
    '#Fields: date time'|Set-Content -LiteralPath $w3cFile -Encoding ASCII
    $invalid=$false
    try{$null=Read-WsusReportingPosts @((Get-Item $w3cFile)) ([datetime]'2026-12-07') ([datetime]'2026-12-08')}catch{$invalid=$_.Exception.Message -like '*W3C field*'}
    Assert-Case 'Missing W3C field detected' $invalid
}finally{if([IO.File]::Exists($w3cFile)){[IO.File]::Delete($w3cFile)}}
$release=([IO.File]::ReadAllText((Join-Path $root 'VERSION'))).Trim()
$manual=[IO.File]::ReadAllText((Join-Path $root 'README.md'))
Assert-Case 'Semantic package version' ($release -match '^\d+\.\d+\.\d+$')
$changes=[IO.File]::ReadAllText((Join-Path $root 'CHANGELOG.md'))
Assert-Case 'README links the changelog' ($manual.Contains('[changelog](CHANGELOG.md)'))
Assert-Case 'Changelog includes the package version' ($changes -match ('(?m)^## '+[regex]::Escape($release)+'(?: - \d{4}-\d{2}-\d{2})?\s*$'))
foreach($toolName in $allTools){
    Assert-Case "README tool $toolName" ($manual -match ('(?m)^\| '+[char]96+[regex]::Escape($toolName)+'(?: |'+[char]96+')'))
}
foreach($file in $asts.Keys){Assert-Case "Author $file" ([IO.File]::ReadAllText((Join-Path $root $file)) -match '(?m)^# Author: Andreas K\.\s*$')}
$protected=FakeUpdate 'Preview for Windows 11'
$protected|Add-Member NoteProperty IsApproved $true
Assert-Case 'Approved preview protected' (@(Get-DeclineReasons $protected $monthly $cfg ([datetime]::UtcNow)).Count -eq 0)
$wizard=Import-TestFunction 'Invoke-Wizard'
& {
    $write=$false
    $selected=@(& $wizard)
    Assert-Case 'Fresh policy skips native declines' ($selected.Count -eq 3 -and !($selected -match 'Decline'))
    $cfg=[pscustomobject]@{}
    Assert-Case 'Legacy policy retains native declines' (@(& $wizard).Count -eq 5)
}
& {
    $period='First';$Mode='First';$sequence=[Collections.Generic.List[string]]::new()
    & $routine
    Assert-Case 'Fresh first run preserves drivers' ('Initial driver cleanup' -notin $sequence)
    $cfg=[pscustomobject]@{};$sequence.Clear()
    & $routine
    Assert-Case 'Legacy first run retains driver cleanup' ('Initial driver cleanup' -in $sequence)
}
foreach($title in 'Microsoft Edge-Beta Channel','Microsoft 365 (Preview)','Beta 2','Windows 11 Preview','Defender Beta Channel'){
    Assert-Case "Exclude $title" (Test-WsusPrerelease ([pscustomobject]@{Title=$title;IsBeta=$false}))
}
foreach($title in 'Security Update','Intelligence Update','Stable Channel','Alphabetical'){
    Assert-Case "Keep $title" (!(Test-WsusPrerelease ([pscustomobject]@{Title=$title;IsBeta=$false})))
}
Assert-Case 'Honor the WSUS beta flag' (Test-WsusPrerelease ([pscustomobject]@{Title='Release';IsBeta=$true}))


# Exercise the actual decision loop with in-memory update and group objects.
& {
    $source=$asts['Invoke-WsusApprovals.ps1']
    $loop=$source.Find({param($n) $n -is [Management.Automation.Language.ForEachStatementAst] -and $n.Condition.Extent.Text -eq '$updates'},$true)
    if(!$loop){throw 'Missing approval loop'}
    function Write-ApprovalRecord($Data){}
    function Save-ApprovalState($Data){}
    $sub=[pscustomobject]@{}
    $sub|Add-Member ScriptMethod GetSynchronizationStatus {'NotProcessing'}
    $byClass=@{'security'=@{a=[pscustomobject]@{Id='a'};b=[pscustomobject]@{Id='b'}}}
    $state=[pscustomobject]@{Pending=$null}
    $Apply=$true
    $summary=@{ApprovedGroups=0;Eligible=0;Skipped=0;Excluded=0}
    $updates=@(foreach($name in 'Release','Beta','Preview','Existing','Declined','License','Revision','Other'){
        $item=[pscustomobject]@{Id=[pscustomobject]@{UpdateId=[guid]::NewGuid();RevisionNumber=1};Title=$name
            IsLatestRevision=$true;HasEarlierRevision=($name -eq 'Revision');IsApproved=($name -eq 'Existing')
            IsDeclined=($name -eq 'Declined');PublicationState='Published';RequiresLicenseAgreementAcceptance=($name -eq 'License')
            Targets=[Collections.Generic.List[object]]::new()}
        $item|Add-Member ScriptMethod GetUpdateClassification {if($this.Title -eq 'Other'){@{Id='other'}}else{@{Id='security'}}}
        $item|Add-Member ScriptMethod GetUpdateApprovals {$this.Targets.ToArray()}
        $item|Add-Member ScriptMethod Approve {param($action,$group)
            $decision=[pscustomobject]@{Action=$action;ComputerTargetGroupId=$group.Id}
            $this.Targets.Add($decision)
            $decision
        }
        $item
    })
    $process=[scriptblock]::Create($loop.Extent.Text)
    & $process
    Assert-Case 'Only new stable releases reach the target groups' ($summary.ApprovedGroups -eq 2 -and $updates[0].Targets.Count -eq 2)
    Assert-Case 'Respect scope, prior decisions and licenses' ($summary.Skipped -eq 5 -and $summary.Excluded -eq 2)
    $updates=@($updates[0])
    $updates[0].Targets.RemoveAt(0)
    $state.Pending=@{Id=$updates[0].Id.UpdateId.ToString();Revision=1}
    & $process
    Assert-Case 'Resume only missing approvals' ($summary.ApprovedGroups -eq 3 -and $updates[0].Targets.Count -eq 2 -and !$state.Pending)
    & $process
    Assert-Case 'Preserve existing decisions on retry' ($summary.ApprovedGroups -eq 3)
}

"OK: $tested offline checks, PowerShell $($PSVersionTable.PSVersion)"
