# Author: Andreas Klaus
<#
.SYNOPSIS
Runs the offline regression suite using local fixtures and simulated maintenance steps.
.DESCRIPTION
Use Windows PowerShell 5.1. Tests cover the calendar, decline rules, report
formats and command dispatch without connecting to WSUS or modifying its database.
#>
$ErrorActionPreference='Stop'
$root=$PSScriptRoot
$cfg=Get-Content -LiteralPath (Join-Path $root 'Wartung.example.json') -Encoding UTF8 -Raw|ConvertFrom-Json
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
function Assert-Case($name,$value){if(!$value){throw "Fehlgeschlagen: $name"};$script:tested++}
foreach($pair in @(@('2026-01-01','Quarterly'),@('2026-02-01','Monthly'),@('2026-02-02','Daily'),@('2026-10-01','Quarterly'))){
    Assert-Case "Kalender $($pair[0])" ((Get-RunPeriod $cfg ([datetime]$pair[0]) Scheduled) -eq $pair[1])
}
$first=[datetime]'2027-03-01'
$today=[datetime]'2027-03-02'
$plan=Get-WsusCalendarPlan $cfg $today $first @()
Assert-Case 'Monat nachholen' ($plan.Period -eq 'Monthly' -and $plan.CatchUp -and $plan.DueMonth -eq '2027-03')
$record=[pscustomobject]@{Host=$cfg.HostName;Period='Monthly';Mode='Scheduled';Apply=$true;CalendarDue='2027-03';State='Completed';StartUTC=$today;EndUTC=$today;MaintenanceCompletedUTC=$null}
Assert-Case 'Monat nur einmal' ((Get-WsusCalendarPlan $cfg $today $first @($record)).Period -eq 'Daily')
Assert-Case 'Quartal nachholen' ((Get-WsusCalendarPlan $cfg ([datetime]'2027-04-03') $first @($record)).Period -eq 'Quarterly')
$record.State='Failed'
Assert-Case 'Aeltester faelliger Monat zuerst' ((Get-WsusCalendarPlan $cfg ([datetime]'2027-04-03') $first @($record)).DueMonth -eq '2027-03')
$record.State='MailFailed';$record.MaintenanceCompletedUTC=$today
Assert-Case 'Mailfehler wiederholt keine fertige Wartung' ((Get-WsusCalendarPlan $cfg $today $first @($record)).Period -eq 'Daily')
$record.State='Completed';$record.Apply=$false
Assert-Case 'Simulation quittiert keine Periode' ((Get-WsusCalendarPlan $cfg $today $first @($record)).Period -eq 'Monthly')
$record.Apply=$true;$record.CalendarDue=$null;$record.Mode='Quarterly';$record.Period='Quarterly'
Assert-Case 'Bestehende manuelle Quartalswartung deckt Monat ab' ((Get-WsusCalendarPlan $cfg $today $first @($record)).Period -eq 'Daily')
$record.Period='Monthly';$record.Mode='Monthly';$record.StartUTC=[datetime]'2027-04-02'
Assert-Case 'Monat ersetzt kein faelliges Quartal' ((Get-WsusCalendarPlan $cfg ([datetime]'2027-04-03') ([datetime]'2027-04-01') @($record)).Period -eq 'Quarterly')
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
Assert-Case 'zwei Tagesregeln' ($daily.Count -eq 2)
Assert-Case '53 Hauptregeln' ($cfg.Filters.PSObject.Properties.Name.Count -eq 53)
Assert-Case '55 Sprachoptionen' ($cfg.Languages.PSObject.Properties.Name.Count -eq 55)
Assert-Case '43 aktive Hauptregeln' (@($cfg.Filters.PSObject.Properties|Where-Object Value).Count -eq 43)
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
Assert-Case 'Gemeinsame Produktkategorie ist keine genaue Betriebssystemversion' (@(Get-DeclineReasons $u $monthly $cfg ([datetime]::UtcNow)).Count -eq 0)
$u.IsSuperseded=$true;$u.UpdateClassificationTitle='Definition Updates'
Assert-Case 'Definitionen getrennt' ((@(Get-DeclineReasons $u $monthly $cfg ([datetime]::UtcNow)) -join ',') -eq 'SupersededDefinitionUpdates')
$u.UpdateClassificationTitle='Upgrades'
Assert-Case 'Upgrades getrennt' ((@(Get-DeclineReasons $u $monthly $cfg ([datetime]::UtcNow)) -join ',') -eq 'SupersededUpgrades')
$u.IsDeclined=$true
Assert-Case 'wiederholter Lauf' (@(Get-DeclineReasons $u $monthly $cfg ([datetime]::UtcNow)).Count -eq 0)
foreach($p in 'C:\ProgramData\Beispiel','C:\ProgramData\Beispiel\data','C:\ProgramData\Beispiel-a\..\Beispiel','\\offline.invalid\unbenutzt','C:\'){
    $rejected=$false;try{$null=Get-RegularDirectory $p}catch{$rejected=$true}
    Assert-Case "Pfadschutz $p" $rejected
}
$main=$asts['Invoke-Wsus.ps1']
function Import-TestFunction($name){
    $f=$main.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true)
    if(!$f){throw "Testfunktion fehlt: $name"}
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
    $run.Error='Test <Fehler>'
    & $save
    Assert-Case 'Bericht atomar aktualisiert' ((Get-Content $jsonPath -Raw|ConvertFrom-Json).State -eq 'Failed')
    Assert-Case 'HTML kodiert Fehlertext' ((& $render -Html) -match '&lt;Fehler&gt;')
}finally{[IO.File]::Delete($jsonPath);[IO.File]::Delete($jsonPath+'.tmp')}

# Verify that a long report can be opened by a PDF reader using its byte offsets.
$pdfFile=[IO.Path]::ChangeExtension($jsonPath,'.pdf')
try{
    for($i=0;$i -lt 100;$i++){$steps.Add(@{Name="Pruefung ($i)";State='Completed'})}
    & (Import-TestFunction 'Export-PdfReport') $pdfFile
    $pdf=[Text.Encoding]::GetEncoding(1252).GetString([IO.File]::ReadAllBytes($pdfFile))
    Assert-Case 'PDF umfasst drei Seiten' ($pdf -match '/Type /Pages /Count 3\b')
    Assert-Case 'PDF Querverweis korrekt' ($pdf -match 'startxref\s+(\d+)' -and $pdf.Substring([int]$Matches[1],4) -eq 'xref')
    $offsets=[regex]::Matches($pdf,'(?m)^(\d{10}) 00000 n ')
    $ok=$true
    for($i=0;$i -lt $offsets.Count;$i++){
        $pos=[int]$offsets[$i].Groups[1].Value
        if(!$pdf.Substring($pos).StartsWith("$($i+1) 0 obj")){$ok=$false}
    }
    Assert-Case 'PDF Objektverzeichnis korrekt' ($offsets.Count -eq 9 -and $ok)
}finally{$steps.Clear();[IO.File]::Delete($pdfFile)}

# Exercise the actual routine dispatcher without site, SQL or changes.
$routine=Import-TestFunction 'Invoke-Routine'
function Step([string]$Name,[scriptblock]$Work){$sequence.Add($Name)}
foreach($period in 'First','Daily','Monthly','Quarterly'){
    $Mode=$period
    $sequence=[Collections.Generic.List[string]]::new()
    & $routine
    Assert-Case "Cleanup und Statistik $period" ('WSUS Cleanup Wizard' -in $sequence -and $sequence[-1] -eq 'Database metrics')
    Assert-Case "Backuptermin $period" (('SUSDB backup' -in $sequence) -eq ($period -ne 'Daily'))
    Assert-Case "Manueller Shrink $period" (('SQL file sizes' -in $sequence) -eq ($period -eq 'Monthly'))
    Assert-Case "Manuelle Orphan-Bereinigung $period" (('Orphaned data' -in $sequence) -eq ($period -eq 'Daily'))
}
foreach($Mode in 'Scheduled','Audit'){
    foreach($period in 'Daily','Monthly','Quarterly'){
        $sequence.Clear()
        & $routine
        Assert-Case "Monatlicher Shrink $Mode $period" (('SQL file sizes' -in $sequence) -eq ($period -ne 'Daily'))
        Assert-Case "Taegliche Orphan-Bereinigung $Mode $period" ('Orphaned data' -in $sequence)
    }
}

$write=$false
$det=[guid]::NewGuid()
$dbCalls=[Collections.Generic.List[string]]::new()
function Invoke-Db([string]$Sql,[hashtable]$Parameters=@{},[switch]$Rows){
    $dbCalls.Add($Sql)
    if(!$Rows){throw 'SQL-Schreibzugriff aus Vorschau'}
    if($Sql -like 'SELECT DISTINCT u.UpdateID*'){[pscustomobject]@{Id=$det}}
    else{[pscustomobject]@{N=1}}
}
$observed=Remove-TestDetectoids
Assert-Case 'Detectoid-Vorschau liest Kandidaten' ($observed.Before -eq 1 -and $observed.Remaining -eq 1 -and $dbCalls.Count -eq 2)
$callsBefore=$dbCalls.Count
$observed=Invoke-RowCleanup 'tbPrerequisiteDependency' 'p' $orphanWhere
Assert-Case 'Orphan-Vorschau loescht keine Zeilen' ($observed.Candidates -eq 1 -and $dbCalls.Count -eq $callsBefore+1)
& {
    $write=$true
    function Invoke-Db([string]$Sql,[hashtable]$Parameters=@{},[switch]$Rows){
        if($Sql -like 'SELECT COUNT_BIG*'){return [pscustomobject]@{N=10000005}}
        Assert-Case 'SQL Batch und Obergrenze' ($Parameters.batch -eq 4000 -and $Parameters.maximum -eq 10000000)
        Assert-Case 'Letzter Loeschblock begrenzt' ($Sql -match '@maximum-@removed' -and $Sql -match 'DELETE TOP \(@batchRows\)' -and $Sql -match 'SET @affected=@@ROWCOUNT')
        [pscustomobject]@{Removed=10000000}
    }
    $result=Invoke-RowCleanup 'tbPrerequisiteDependency' 'p' $orphanWhere -Maximum $cfg.OrphanMaxRows
    Assert-Case 'Limit und Istzahl im Bericht' ($result.Candidates -eq 10000005 -and $result.Planned -eq 10000000 -and $result.Removed -eq 10000000)
}
$specs=@(Get-WsusIndexDefinitions)
Assert-Case 'Sieben eindeutige Indexdefinitionen' ($specs.Count -eq 7 -and @($specs.Name|Sort-Object -Unique).Count -eq 7)
$complex=$specs|Where-Object Table -eq 'tbDeadDeployment'
Assert-Case 'Mehrspaltiger Schluessel und alle INCLUDE-Spalten' ($complex.Keys -eq 'TargetGroupTypeID,LastChangeNumber,UpdateType' -and $complex.Includes -eq 'TargetGroupID,UpdateID,RevisionNumber')
$sample=[pscustomobject]@{Run='Beispiel';Host='TESTSERVER';Mode='Daily';State='Completed';Steps=@(@{Name='Befund';State='Completed';Result=@(@{Wert='<Pruefung>'})})}
Assert-Case 'Sammelbericht enthaelt codierte Einzelwerte' ((Format-QueuedReport $sample -Html) -match '(?:&lt;|\\u003c)Pruefung(?:&gt;|\\u003e)')
& {
    $sid='S-1-5-20'
    $granted=Test-WsusAccess 'Testfreigabe' $sid Read 'D:(A;;FA;;;NS)'
    $denied=Test-WsusAccess 'Testfreigabe' $sid FullControl 'D:(D;;FA;;;NS)'
    Assert-Case 'Explizite Freigabe lesbar' ($granted.State -eq 'OK')
    Assert-Case 'Explizite Verweigerung gemeldet' ($denied.State -eq 'Warning')
}
$allTools=@(($main.ParamBlock.Parameters|Where-Object {$_.Name.VariablePath.UserPath -eq 'Tool'}).Attributes|Where-Object {$_.TypeName.Name -eq 'ValidateSet'}|ForEach-Object {$_.PositionalArguments|ForEach-Object Value})
$selector=$main.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-SelectedTool'},$true)
$cases=@($selector.Body.Find({param($n)$n -is [Management.Automation.Language.SwitchStatementAst]},$true).Clauses|ForEach-Object {$_.Item1.Value})
Assert-Case 'Alle Einzeloperationen erreichbar' (!(Compare-Object ($allTools|Sort-Object) ($cases|Sort-Object)))
# Intentionally fail a step and check that the journal contains the original message.
$stepBody=Import-TestFunction 'Step'
Set-Item Function:Save-Run -Value $save
$run.State='Running';$steps.Clear()
try{
    $failed=$false;try{& $stepBody 'Testfehler' {throw 'simulierter Datenbankfehler'}}catch{$failed=$true}
    $journal=Get-Content -Raw -LiteralPath $jsonPath|ConvertFrom-Json
    Assert-Case 'Fehler im Journal sichtbar' ($failed -and $journal.Steps[0].State -eq 'Failed' -and $journal.Steps[0].Error -eq 'simulierter Datenbankfehler')
}finally{[IO.File]::Delete($jsonPath);[IO.File]::Delete($jsonPath+'.tmp')}
function Invoke-Db([string]$Sql,[hashtable]$Parameters=@{},[switch]$Rows){
    if($Sql -match 'DBCC CHECKDB'){if($fakeCorrupt){[pscustomobject]@{MessageText='Konsistenzfehler'}};return}
    $dbCalls.Add($Sql)
}
$check=Import-TestFunction 'Test-SusDatabase'
$fakeCorrupt=$false
Assert-Case 'Leerer CHECKDB-Befund erfolgreich' ((& $check) -match 'ohne')
$fakeCorrupt=$true
$exception=$null
try{& $check}catch{$exception=$_.Exception.Message}
Assert-Case 'CHECKDB-Zeilen machen Lauf fehlerhaft' ($exception -match 'Konsistenzfehler')
$switchTrigger=Import-TestFunction 'Switch-OsLabelTrigger'
$script:verifiedBackup='nur fuer Simulation'
function Update-OsLabels {throw 'Trigger-Testfehler'}
$dbCalls.Clear()
try{& $switchTrigger}catch{$exception=$_.Exception.Message}
Assert-Case 'Fehlgeschlagene Triggeruebernahme rollt zurueck' ($dbCalls.Count -eq 3 -and $dbCalls[2] -match 'ROLLBACK' -and $exception -eq 'Trigger-Testfehler')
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
    Assert-Case 'Alle Laufzustaende inklusive Lesefehler' ($data.Count -eq 5 -and 'ReadError' -in $data.State)
    $preview=$data|Where-Object State -eq Preview
    Assert-Case 'Laufzeit und Warnung' ($preview.Seconds -eq 13 -and $preview.Warnings -contains 'IIS')
    Assert-Case 'Berichtsfehler sichtbar' (($data|Where-Object State -eq Failed).Error -eq 'Test SMTP')
    Assert-Case 'Lauf ohne Endzeit' ($null -eq ($data|Where-Object State -eq Running).Seconds)
    Assert-Case 'Problem filter' (@(& $reader -Path $testLogs -ProblemsOnly).Count -eq 4)
    Assert-Case 'Live filter retains unreadable journals' (@(& $reader -Path $testLogs -LiveOnly).Count -eq 2)
    Assert-Case 'Time filter retains unreadable journals' (@(& $reader -Path $testLogs -Since ([datetimeoffset]'2026-12-08T00:00:00Z')).Count -eq 1)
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
    Assert-Case 'W3C Datum und POST begrenzt' ($posts.Count -eq 2)
    Assert-Case 'W3C Spaltenwechsel und Belegzeile' ($posts[0].IP -eq '192.0.2.1' -and $posts[0].Line -eq 3 -and $posts[1].Line -eq 6 -and $posts[1].Status -eq '503' -and $posts[1].Sub -eq '2')
    Assert-Case 'W3C UTC' ($posts[0].UTC.Kind -eq 'Utc')
    '#Fields: date time'|Set-Content -LiteralPath $w3cFile -Encoding ASCII
    $invalid=$false
    try{$null=Read-WsusReportingPosts @((Get-Item $w3cFile)) ([datetime]'2026-12-07') ([datetime]'2026-12-08')}catch{$invalid=$_.Exception.Message -like '*W3C-Feld*'}
    Assert-Case 'W3C fehlendes Feld erkennbar' $invalid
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
foreach($file in $asts.Keys){Assert-Case "Author $file" ([IO.File]::ReadAllText((Join-Path $root $file)) -match '(?m)^# Author: Andreas Klaus\s*$')}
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
"OK: $tested offline checks, PowerShell $($PSVersionTable.PSVersion)"
