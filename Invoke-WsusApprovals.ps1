#requires -Version 5.1
# Author: Andreas K.
<#
.SYNOPSIS
Preview or approve new releases using disabled WSUS install rules as templates.
.DESCRIPTION
The first live run starts at the explicit UTC cutover. Further runs resume at the
last completed synchronization. Existing approvals and older revisions are left
alone. The optional task is independent of the daily cleanup schedule.
.PARAMETER RuleIds
Comma-separated IDs of install rules for all products, without deadlines.
.PARAMETER SinceUtc
Initial boundary, for example 2026-01-01T00:00:00Z. Keep this value fixed.
.PARAMETER Apply
Write approvals and advance the persistent synchronization cursor.
.PARAMETER ReportRetries
Include confirmed reporting retries in live journal summaries for monitoring.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^\d+(,\d+)*$')][string]$RuleIds,
    [Parameter(Mandatory)][ValidatePattern('^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$')][string]$SinceUtc,
    [switch]$Apply,
    [switch]$ReportRetries
)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'WsusOperations.ps1')
. (Join-Path $PSScriptRoot 'WsusRules.ps1')
$logRoot=Get-PrivateReportDirectory $PSScriptRoot
$cfg=Get-Content (Join-Path $PSScriptRoot 'Maintenance.json') -Raw -Encoding UTF8|ConvertFrom-Json
if($cfg.HostName -ine $env:COMPUTERNAME -or !$cfg.Fqdn){throw 'Wrong WSUS site'}
$ids=@($RuleIds.Split(',')|ForEach-Object {[int]$_}|Sort-Object -Unique)
$since=[DateTimeOffset]::Parse($SinceUtc).UtcDateTime
if($since -gt [datetime]::UtcNow){throw 'Future cutover'}
$runId=[guid]::NewGuid().ToString('N')
$log=Join-Path $logRoot ('Approvals-'+[datetime]::UtcNow.ToString('yyyy-MM')+'.jsonl')
$cursor=Join-Path $PSScriptRoot 'ApprovalState.json'
function Write-ApprovalRecord($Data){
    [IO.File]::AppendAllText($log,($Data|ConvertTo-Json -Depth 5 -Compress)+[Environment]::NewLine,[Text.UTF8Encoding]::new($false))
}
function Save-ApprovalState($Data){
    $tmp=$cursor+'.'+$runId
    try{
        [IO.File]::WriteAllText($tmp,($Data|ConvertTo-Json -Depth 6),[Text.UTF8Encoding]::new($false))
        if([IO.File]::Exists($cursor)){[IO.File]::Replace($tmp,$cursor,[System.Management.Automation.Language.NullString]::Value)}
        else{[IO.File]::Move($tmp,$cursor)}
    }finally{if([IO.File]::Exists($tmp)){[IO.File]::Delete($tmp)}}
}
$summary=[ordered]@{Run=$runId;Start=[datetime]::UtcNow.ToString('o');Apply=[bool]$Apply;RuleIds=$RuleIds;State='Started';New=0;Skipped=0;Excluded=0;Eligible=0;ApprovedGroups=0}
$mutex=[Threading.Mutex]::new($false,'Global\WsusMaintenance.Run')
$locked=$false
try{
    try{$locked=$mutex.WaitOne(0)}catch [Threading.AbandonedMutexException]{$locked=$true}
    if(!$locked){$summary.State='Busy';return}
    foreach($file in $log,$cursor){
        if((Test-Path -LiteralPath $file) -and ((Get-Item -LiteralPath $file -Force).Attributes -band 1024)){throw 'Unexpected link'}
    }
    Import-Module UpdateServices
    $server=Get-WsusServer -Name $cfg.Fqdn -PortNumber $cfg.TlsPort -UseSsl
    $server.PreferredCulture='en'
    if($server.Name.Split('.')[0] -ine $cfg.HostName -or $server.GetConfiguration().IsReplicaServer){throw 'Expected a standalone local server'}
    # Monitoring must never block approvals. Missing evidence keeps the alert actionable.
    if($ReportRetries -and $Apply){
        try{$summary.RecoveredCookies=@(Get-WsusRetryEvidence $server)}
        catch{$summary.EvidenceError=$_.Exception.Message;Write-Warning $summary.EvidenceError}
    }
    $sub=$server.GetSubscription()
    if($sub.GetSynchronizationStatus() -ne 'NotProcessing'){$summary.State='Synchronizing';return}
    $rules=@($server.GetInstallApprovalRules()|Where-Object Id -in $ids)
    if($rules.Count -ne $ids.Count){throw 'Missing rule template'}
    $byClass=@{}
    foreach($rule in $rules){
        if(($Apply -and $rule.Enabled) -or $rule.Action -ne 'Install' -or $null -ne $rule.Deadline -or $rule.GetCategories().Count){throw "Unsupported or still active rule $($rule.Id)"}
        $groups=@($rule.GetComputerTargetGroups())
        $types=@($rule.GetUpdateClassifications())
        if(!$types.Count -or !$groups.Count){throw 'Empty template'}
        foreach($type in $types){
            $key=[string]$type.Id
            if(!$byClass.ContainsKey($key)){$byClass[$key]=@{}}
            foreach($group in $groups){$byClass[$key][[string]$group.Id]=$group}
        }
    }
    $scopeKey=@(foreach($id in $byClass.Keys|Sort-Object){$id+'='+(@($byClass[$id].Keys|Sort-Object) -join ',')}) -join ';'
    $state=[pscustomobject]@{Cutover=$SinceUtc;Rules=$RuleIds;Scope=$scopeKey;Through=$since.ToString('o');Pending=$null}
    if(Test-Path -LiteralPath $cursor){
        $state=Get-Content -LiteralPath $cursor -Raw -Encoding UTF8|ConvertFrom-Json
        if($state.Cutover -ne $SinceUtc -or $state.Rules -ne $RuleIds -or $state.Scope -ne $scopeKey){throw 'Review changed approval scope or cutover'}
    }
    $from=[DateTimeOffset]::Parse($state.Through).UtcDateTime
    $last=$sub.GetLastSynchronizationInfo()
    if($last.Result -ne 'Succeeded'){throw 'Latest synchronization did not succeed'}
    $to=$last.EndTime.ToUniversalTime()
    $summary.From=$from.ToString('o')
    $summary.Through=$to.ToString('o')
    if($from -lt $since -or $from -gt [datetime]::UtcNow){throw 'Invalid cursor'}
    if($Apply -and !(Test-Path -LiteralPath $cursor)){Save-ApprovalState $state}
    if($to -le $from){$summary.State='Current';return}
    $scope=New-Object Microsoft.UpdateServices.Administration.UpdateScope
    $scope.FromArrivalDate=$from
    $scope.ToArrivalDate=$to
    $updates=@($server.GetUpdates($scope)|Where-Object {$_.ArrivalDate -gt $from -and $_.ArrivalDate -le $to})
    $summary.New=$updates.Count
    # Resume only the exact update revision that this task started approving.
    if($state.Pending){
        $pending=@($updates|Where-Object {$_.Id.UpdateId.ToString() -eq $state.Pending.Id -and $_.Id.RevisionNumber -eq $state.Pending.Revision})
        if($pending.Count -ne 1){throw 'Interrupted update changed. Review ApprovalState.json'}
        $updates=@($pending[0])+@($updates|Where-Object {$_.Id.UpdateId.ToString() -ne $state.Pending.Id})
    }
    foreach($u in $updates){
        $uid=$u.Id.UpdateId.ToString()
        $class=[string]$u.GetUpdateClassification().Id
        $resuming=$null -ne $state.Pending
        if(Test-WsusPrerelease $u){
            if($resuming){throw 'Interrupted release is now excluded'}
            $summary.Excluded++
            Write-ApprovalRecord @{Run=$runId;Id=$uid;Title=$u.Title;Action='Excluded'}
            continue
        }
        if(!$byClass.ContainsKey($class) -or $u.IsDeclined -or !$u.IsLatestRevision -or $u.HasEarlierRevision -or
           $u.PublicationState -ne 'Published' -or $u.IsWsusInfrastructureUpdate -or $u.RequiresLicenseAgreementAcceptance -or
           ($u.IsApproved -and !$resuming)){
            if($resuming){throw 'Interrupted approval is no longer eligible'}
            $summary.Skipped++
            continue
        }
        $existing=@($u.GetUpdateApprovals())
        if(!$resuming -and $existing.Count){$summary.Skipped++;continue}
        if($resuming -and @($existing|Where-Object {$_.Action -ne 'Install' -or !$byClass[$class].ContainsKey([string]$_.ComputerTargetGroupId)}).Count){throw 'Conflicting approvals'}
        $summary.Eligible++
        Write-ApprovalRecord @{Run=$runId;Id=$uid;Title=$u.Title;Action='Plan';Groups=@($byClass[$class].Keys)}
        if(!$Apply){continue}
        if($sub.GetSynchronizationStatus() -ne 'NotProcessing'){throw 'Synchronization restarted'}
        $state.Pending=@{Id=$uid;Revision=$u.Id.RevisionNumber}
        Save-ApprovalState $state
        foreach($g in $byClass[$class].Values){
            if($g.Id -in @($existing|ForEach-Object ComputerTargetGroupId)){continue}
            $approval=$u.Approve('Install',$g)
            if($approval.Action -ne 'Install' -or $approval.ComputerTargetGroupId -ne $g.Id){throw 'Approval verification failed'}
            $summary.ApprovedGroups++
            Write-ApprovalRecord @{Run=$runId;Id=$uid;Group=[string]$g.Id;Action='Approved'}
        }
        $state.Pending=$null
        Save-ApprovalState $state
    }
    if($Apply){$state.Through=$to.ToString('o');Save-ApprovalState $state}
    $summary.State=if($Apply){'Completed'}else{'Preview'}
}catch{
    $summary.State='Failed'
    $summary.Error=$_.Exception.Message
    if($Apply){
        $event=@{schema=1;run_id=$runId;mode='Approvals';period='AfterSync';state='Failed';error=$summary.Error}
        Write-EventLog -LogName Application -Source 'WSUS Maintenance' -EventId 4102 -EntryType Error -Message ($event|ConvertTo-Json -Compress)
    }
    throw
}finally{
    try{
        $summary.End=[datetime]::UtcNow.ToString('o')
        if($locked -and (!(Test-Path -LiteralPath $log) -or !((Get-Item -LiteralPath $log -Force).Attributes -band 1024))){Write-ApprovalRecord $summary}
        [pscustomobject]$summary
    }finally{if($locked){$mutex.ReleaseMutex()};$mutex.Dispose()}
}
