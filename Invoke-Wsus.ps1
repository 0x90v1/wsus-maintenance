#requires -Version 5.1
# Author: Andreas K.
<#
.SYNOPSIS
Audits or maintains the local WSUS server using its private site configuration.
.DESCRIPTION
Audit previews changes. Scheduled selects the next due period from the run
history in Logs. Live runs require -Apply. JSON and HTML share the same run ID.
.EXAMPLE
.\Invoke-Wsus.ps1 -Mode Audit
.EXAMPLE
.\Invoke-Wsus.ps1 -Mode Tools -Tool ClientReports
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Audit','First','Scheduled','Daily','Monthly','Quarterly','Tools','InstallTask','RemoveTask')]
    [string]$Mode='Audit',
    [ValidateSet('Health','Backup','Statistics','Reindex','Optimize','DuplicateIndexes','Detectoids','Orphans',
        'NonDssGroups','Shrink','CheckDB','RepairDB','Products','RemoveProduct','Computers','OsLabels','RemoveOsTrigger',
        'RemoveOwnIndexes','Cleanup','Declines','DeclinedFiles','Drivers','SyncHistory','IisLogs','GetSetting',
        'SetSetting','SetMime','RemoveMime','ResetEsd','TestMail','StartServices','StopSync','StartSync','TaskInfo',
        'OsData','ResetOsLabels','LegacyEsd','ObsoleteUpdates','CompressRevisions','BrokenRevisions','GmailAuthorize','GraphCertificate','SaveMailCredential','ListTools','CleanEsdFiles','Retire','FixNonDssUpdate','ClientReports','ResendReport')]
    [string]$Tool='Health',
    [string]$Setting,[string]$Value,[guid]$ProductId,[switch]$Apply,[switch]$TakeOver,[switch]$AllowDataLoss,
    [int]$RevisionId,[pscredential]$TaskCredential,[guid]$UpdateId,[string]$ReportId,[ValidateSet('Text','HTML','PDF')][string]$ExportFormat='HTML',
    [ValidateSet('Monthly','Quarterly')][string]$SimulateMissed
)
$ErrorActionPreference='Stop'
$version=[version]::Parse(([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'VERSION'))).Trim()).ToString()
$taskName='WSUS Maintenance'
$oldTask='WSUS Automated Maintenance'
$packageRoot=$PSScriptRoot
$cfg=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $packageRoot 'Maintenance.json')|ConvertFrom-Json
. (Join-Path $packageRoot 'WsusRules.ps1')
. (Join-Path $packageRoot 'WsusDatabase.ps1')
. (Join-Path $packageRoot 'WsusOperations.ps1')
if(!$cfg.HostName -or $cfg.HostName -ine $env:COMPUTERNAME){throw 'HostName in Maintenance.json must match the local server.'}
if(!$cfg.Fqdn -or !$cfg.CalendarStartMonth -or !$cfg.BackupDirectory){throw 'Set Fqdn, CalendarStartMonth and BackupDirectory in Maintenance.json.'}
if($PSVersionTable.PSEdition -eq 'Core' -or ![Environment]::Is64BitProcess){throw 'Use 64-bit Windows PowerShell 5.1.'}
if($cfg.MonthDay -notin (1..31) -or $cfg.KeepBackups -lt 1 -or $cfg.ShrinkPercent -notin (1..100) -or
    $cfg.OrphanFrequency -notin 'Daily','Monthly' -or $cfg.ShrinkFrequency -notin 'Monthly','Quarterly' -or [long]$cfg.OrphanMaxRows -lt 1 -or
    $cfg.ComputerDays -lt 1 -or $cfg.SyncHistoryDays -lt 1 -or $cfg.IisLogDays -lt 1 -or $cfg.OrphanBatchSize -lt 1){throw 'Invalid interval or batch size'}
$applyRequested=$Apply -and $Mode -ne 'Audit'
if($SimulateMissed -and ($Mode -ne 'Audit' -or $Apply)){throw 'Calendar simulation requires Audit mode without -Apply'}
$calendarStart=[datetime]::ParseExact([string]$cfg.CalendarStartMonth,'yyyy-MM',[Globalization.CultureInfo]::InvariantCulture)
if($cfg.ClientContactHours -lt 1 -or $cfg.ClientReportMaxAgeHours -lt 1 -or $cfg.ReportCorrelationSeconds -lt 1){throw 'Invalid reporting interval'}
$write=$false
if($applyRequested){$write=$PSCmdlet.ShouldProcess($env:COMPUTERNAME,"WSUS $Mode / $Tool")}
$reportRoot=Get-PrivateReportDirectory $packageRoot
$runId=(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+[guid]::NewGuid().ToString('N')
$jsonPath=Join-Path $reportRoot "$runId.json"
$steps=[Collections.Generic.List[object]]::new()
$run=[ordered]@{Author='Andreas K.';Version=$version;Host=$env:COMPUTERNAME;Actor=[Security.Principal.WindowsIdentity]::GetCurrent().Name
    Run=$runId;StartUTC=[datetime]::UtcNow.ToString('o');Mode=$Mode;Tool=$Tool;Apply=[bool]$write;State='Running';Steps=$steps;VerifiedBackup=$null;Mail='NotRequested'}
$connection=$null
$script:verifiedBackup=$null
$script:syncStopped=$false
function Save-Run {
    $text=$run|ConvertTo-Json -Depth 10
    $tmp=$jsonPath+'.tmp'
    [IO.File]::WriteAllText($tmp,$text,[Text.UTF8Encoding]::new($false))
    if([IO.File]::Exists($jsonPath)){[IO.File]::Replace($tmp,$jsonPath,[System.Management.Automation.Language.NullString]::Value)}else{[IO.File]::Move($tmp,$jsonPath)}
}
function Write-WsusEvent([int]$Id){
    $source='WSUS Maintenance'
    if(![Diagnostics.EventLog]::SourceExists($source)){New-EventLog -LogName Application -Source $source}
    if([Diagnostics.EventLog]::LogNameFromSourceName($source,'.') -ne 'Application'){throw 'The event source belongs to another channel'}
    $warnings=@(foreach($step in $steps){foreach($detail in $step.Result){
        if($detail.State -in 'Warning','Unknown'){if($detail.Check){$detail.Check}else{$step.Name}}
        if($detail.LastResult -in 'Failed','Canceled','Cancelled','SucceededWithErrors'){'Upstream: '+$detail.LastResult}
    }})
    $payload=[ordered]@{schema=1;run_id=$run.Run;mode=$Mode;period=$run.Period;state=$run.State;utc=[datetime]::UtcNow.ToString('o');mail=$run.Mail;warnings=@($warnings|Select-Object -Unique);failed_step=@($steps|Where-Object State -eq 'Failed'|ForEach-Object Name);error=(@($run.Error,$run.SyncError,$run.MailError,$run.FinalizationError)|Where-Object {$_}) -join ' | '}
    if($payload.error.Length -gt 2000){$payload.error=$payload.error.Substring(0,2000)}
    $type=if($Id -eq 4102){'Error'}elseif($warnings.Count -and $Id -eq 4101){'Warning'}else{'Information'}
    Write-EventLog -LogName Application -Source $source -EventId $Id -EntryType $type -Message ($payload|ConvertTo-Json -Compress -Depth 4)
}
function Step([string]$Name,[scriptblock]$Work){
    $s=[ordered]@{Name=$Name;StartUTC=[datetime]::UtcNow.ToString('o');State='Running';Result=$null}
    $steps.Add($s)
    Save-Run
    try{$s.Result=@(& $Work);$s.State=if($write){'Completed'}else{'Inspected'}}
    catch{$s.State='Failed';$s.Error=$_.Exception.Message;throw}
    finally{$s.EndUTC=[datetime]::UtcNow.ToString('o');$run.VerifiedBackup=$script:verifiedBackup;Save-Run}
}
function Get-TaskExact([string]$Name){
    @(Get-ScheduledTask -TaskPath '\' | Where-Object TaskName -eq $Name)|Select-Object -First 1
}
function Initialize-BackupLocation {
    $path=Get-RegularDirectory $cfg.BackupDirectory
    if(!$write){return}
    $service=Get-CimInstance Win32_Service -Filter 'Name="MSSQL$MICROSOFT##WID"'
    if(!$service.StartName){throw 'Missing WID service account'}
    $sid=([Security.Principal.NTAccount]::new($service.StartName)).Translate([Security.Principal.SecurityIdentifier])
    if(Test-Path -LiteralPath $path){return}
    $null=Get-RegularDirectory $path -Create
    $acl=[Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true,$false)
    foreach($id in @('S-1-5-18','S-1-5-32-544',$sid.Value)|Select-Object -Unique){
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]$id,'FullControl','ContainerInherit,ObjectInherit','None','Allow'))
    }
    Set-Acl -LiteralPath $path -AclObject $acl
}
function Register-Maintenance {
    $dest=$packageRoot
    $old=Get-TaskExact $oldTask
    if(!$write){return [pscustomobject]@{Directory=$dest;Time=$cfg.TaskTime;PreviousTaskEnabled=($old -and $old.Settings.Enabled);TakeOver=[bool]$TakeOver}}
    if($old -and $old.State -eq 'Running'){throw 'The previous maintenance task is running. Wait for it to finish before taking over.'}
    if($old -and $old.Settings.Enabled -and !$TakeOver){throw 'Specify -TakeOver to replace the enabled task.'}
    $dest=Get-RegularDirectory $dest -Create
    # A scheduled SYSTEM task may only load code from an administrator-controlled tree.
    $trusted=@('S-1-5-18','S-1-5-32-544','S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    $acl=Get-Acl -LiteralPath $dest
    if($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trusted){throw "The installation directory has a non-administrative owner: $dest"}
    $trustedWriters=$trusted+@('S-1-3-0')+@(Get-LocalAdministratorSid)
    $writeMask=[int]([Security.AccessControl.FileSystemRights]'Write,Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership')
    foreach($ace in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])){
        if($ace.AccessControlType -eq 'Allow' -and ([int]$ace.FileSystemRights -band $writeMask) -and $ace.IdentityReference.Value -notin $trustedWriters){
            throw "$($ace.IdentityReference) has write access to the installation directory $dest"
        }
    }
    $entry=Join-Path $dest 'Invoke-Wsus.ps1'
    $action=New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -WorkingDirectory $dest -Argument ('-NoProfile -NonInteractive -File "'+$entry+'" -Mode Scheduled -Apply')
    $trigger=New-ScheduledTaskTrigger -Daily -At ([datetime]::ParseExact($cfg.TaskTime,'HH:mm',[Globalization.CultureInfo]::InvariantCulture))
    $settings=New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -ExecutionTimeLimit ([timespan]::Zero) -RestartCount 3 -RestartInterval ([timespan]::FromMinutes(10))
    $principal=if($TaskCredential){New-ScheduledTaskPrincipal -UserId $TaskCredential.UserName -LogonType Password -RunLevel Highest}
               else{New-ScheduledTaskPrincipal -UserId SYSTEM -LogonType ServiceAccount -RunLevel Highest}
    $task=New-ScheduledTask -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description 'Local WSUS maintenance and verification'
    $task.Author='Andreas K.'
    $disabled=$false
    try{
        Initialize-BackupLocation
        if($old -and $old.Settings.Enabled){
            $null=Disable-ScheduledTask -InputObject $old
            $disabled=$true
            if((Get-TaskExact $oldTask).State -eq 'Running'){throw 'The previous task started during setup'}
        }
        if($TaskCredential){
            $null=Register-ScheduledTask -TaskName $taskName -TaskPath '\' -InputObject $task -User $TaskCredential.UserName -Password $TaskCredential.GetNetworkCredential().Password -Force
        }else{$null=Register-ScheduledTask -TaskName $taskName -TaskPath '\' -InputObject $task -Force}
    }catch{if($disabled){$null=Enable-ScheduledTask -InputObject $old};throw}
    [pscustomobject]@{Path=$dest;Task=$taskName;Time=$cfg.TaskTime;PreviousDisabled=$disabled}
}

function Invoke-Declines {
    $rules=@(Get-DeclineRules $cfg $period)
    $now=[datetime]::UtcNow
    foreach($u in $wsus.GetUpdates()){
        $why=@(Get-DeclineReasons $u $rules $cfg $now)
        if(!$why.Count){continue}
        $wasApproved=$u.IsApproved
        if($write){$u.Decline()}
        [pscustomobject]@{Id=$u.Id.UpdateId;Title=$u.Title;WasApproved=$wasApproved;Classification=$u.UpdateClassificationTitle;LegacyName=$u.LegacyName;Products=@($u.ProductTitles);ProductFamilies=@($u.ProductFamilyTitles);Reasons=$why}
    }
}
function Remove-Declined([switch]$DriversOnly,[switch]$AllDrivers){
    $scope=New-Object Microsoft.UpdateServices.Administration.UpdateScope
    if(!$AllDrivers){$scope.ApprovedStates='Declined'}
    foreach($u in $wsus.GetUpdates($scope)){
        if(!$u.IsDeclined -and !$AllDrivers){continue}
        if(($DriversOnly -or $AllDrivers) -and $u.UpdateClassificationTitle -ne 'Drivers'){continue}
        if($cfg.ExcludeUpgradesFromDelete -and $u.UpdateClassificationTitle -eq 'Upgrades'){continue}
        if(@($u.KnowledgebaseArticles|Where-Object {($_ -replace '^KB','') -in $cfg.ProtectedKB}).Count){continue}
        $wasApproved=$u.IsApproved
        if($write){
            try{$wsus.DeleteUpdate($u.Id.UpdateId)}
            catch{
                $message=$_.Exception.ToString()
                if($message -notmatch '(?i)delete revisionid:\s*(\d+)\s+failed to get UpdateID'){throw}
                Repair-DriverRevision ([int]$Matches[1]) $u.Id.UpdateId
                $wsus.DeleteUpdate($u.Id.UpdateId)
            }
        }
        [pscustomobject]@{Id=$u.Id.UpdateId;Title=$u.Title;WasApproved=$wasApproved;Classification=$u.UpdateClassificationTitle}
    }
}
function Remove-InactiveComputer {
    $scope=New-Object Microsoft.UpdateServices.Administration.ComputerTargetScope
    $scope.ToLastSyncTime=[datetime]::UtcNow.AddDays(-$cfg.ComputerDays)
    $scope.IncludeDownstreamComputerTargets=$cfg.IncludeDownstream
    foreach($t in $wsus.GetComputerTargets($scope)){
        $row=[pscustomobject]@{Name=$t.FullDomainName;Id=$t.Id;LastSync=$t.LastSyncTime;LastReport=$t.LastReportedStatusTime}
        if($write){$t.Delete()}
        $row
    }
}
function Invoke-Wizard([string]$Only) {
    $actions=switch($Only){
        'ObsoleteUpdates' {'CleanupObsoleteUpdates'}
        'CompressRevisions' {'CompressUpdates'}
        default {'DeclineSupersededUpdates','DeclineExpiredUpdates','CleanupObsoleteUpdates','CompressUpdates','CleanupUnneededContentFiles'}
    }
    foreach($action in $actions){
        if(($action -eq 'DeclineExpiredUpdates' -and $cfg.NativeDeclineExpired -eq $false) -or
           ($action -eq 'DeclineSupersededUpdates' -and $cfg.NativeDeclineSuperseded -eq $false)){continue}
        if(!$write){"Planned WSUS cleanup step: $action";continue}
        # Each native web request has its own timeout. Re-evaluate the current
        # catalog on every call so committed work survives a later retry.
        $scope=New-Object Microsoft.UpdateServices.Administration.CleanupScope
        foreach($option in 'DeclineSupersededUpdates','DeclineExpiredUpdates','CleanupObsoleteUpdates','CompressUpdates','CleanupUnneededContentFiles','CleanupObsoleteComputers'){
            $scope.$option=($option -eq $action)
        }
        Step "WSUS Cleanup: $action" {
            $wsus.GetCleanupManager().PerformCleanup($scope)|Select-Object SupersededUpdatesDeclined,ExpiredUpdatesDeclined,ObsoleteUpdatesDeleted,UpdatesCompressed,ObsoleteComputersDeleted,DiskSpaceFreed
        }
    }
}
function Get-NewCategories {
    $now=[datetime]::UtcNow
    $from=$now.AddDays(-$cfg.CategoryDays)
    @($wsus.GetUpdateCategories($from,$now)) + @($wsus.GetUpdateClassifications($from,$now))|Select-Object Title,Id,ArrivalDate
}
function Get-Stats {
    Invoke-Db @'
SELECT (SELECT COUNT_BIG(*) FROM PUBLIC_VIEWS.vUpdate) AS Updates,
 (SELECT COUNT_BIG(*) FROM PUBLIC_VIEWS.vComputerTarget) AS Computers,
 (SELECT SUM(CONVERT(bigint,size))*8/1024 FROM sys.database_files) AS AllocatedMB,
 (SELECT COUNT_BIG(*) FROM dbo.tbRevision) AS Revisions
'@ -Rows
}
function Get-SyncAndStorage {
    $wsusConfig=$wsus.GetConfiguration()
    $latest=$subscription.GetLastSynchronizationInfo()
    $upstream=if($wsusConfig.SyncFromMicrosoftUpdate){'Microsoft Update'}else{$wsusConfig.UpstreamWsusServerName}
    [pscustomobject]@{Upstream=$upstream;Active=[string]$subscription.GetSynchronizationStatus();LastResult=[string]$latest.Result;LastStart=$latest.StartTime;LastEnd=$latest.EndTime}
    Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3'|Select-Object DeviceID,Size,FreeSpace
}
function Remove-SyncHistory{
    $before=[datetime]::Now.AddDays(-$cfg.SyncHistoryDays)
    $where='EventNamespaceID=2 AND EventID IN (381,382,384,386,387,389) AND TimeAtServer < @cut'
    $n=(Invoke-Db "SELECT COUNT_BIG(*) AS N FROM dbo.tbEventInstance WHERE $where" @{cut=$before} -Rows).N
    if($write -and $n){Invoke-Db "DELETE FROM dbo.tbEventInstance WHERE $where" @{cut=$before}}
    [pscustomobject]@{Candidates=$n;Cutoff=$before}
}
function Remove-ProductById {
    if($ProductId -eq [guid]::Empty){throw '-ProductId is required'}
    $category=@($wsus.GetUpdateCategories()|Where-Object {$_.Id -eq $ProductId -and [string]$_.Type -eq 'Product'})
    if($category.Count -ne 1){throw 'Expected exactly one product category for this GUID'}
    if($write){
        $sql=@'
SET XACT_ABORT ON;
BEGIN TRANSACTION;
DECLARE @c int;
SELECT @c=c.CategoryID FROM dbo.tbCategory c JOIN dbo.tbUpdate u ON c.CategoryID=u.LocalUpdateID WHERE u.UpdateID=@id;
IF @c IS NULL THROW 51000,'Product is no longer present',1;
DELETE dbo.tbPrecomputedCategoryLocalizedProperty WHERE CategoryID=@c;
DELETE dbo.tbCategoryInSubscription WHERE CategoryID=@c;
DELETE dbo.tbImplicitCategory WHERE CategoryID=@c;
DELETE dbo.tbFlattenedRevisionInCategory WHERE CategoryID=@c;
DELETE dbo.tbRevisionInCategory WHERE CategoryID=@c;
DELETE dbo.tbCategory WHERE CategoryID=@c;
COMMIT;
'@
        Invoke-Db $sql @{id=$ProductId}
    }
    $category|Select-Object Id,Title
}
function Invoke-SelectedTool {
    switch($Tool){
        'ClientReports' {
            $wsus.GetComputerTargets() | Sort-Object FullDomainName | Select-Object FullDomainName,OSDescription,LastSyncTime,LastReportedStatusTime
        }
        'ResendReport' {
            if($ReportId -notmatch '^\d{8}-\d{6}-[a-f0-9]{32}$'){throw '-ReportId must identify an existing run'}
            $file=Get-Item -LiteralPath (Join-Path $reportRoot ($ReportId+'.json'))
            if($file.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)){throw 'Invalid report file'}
            $original=Get-Content -LiteralPath $file.FullName -Encoding UTF8 -Raw|ConvertFrom-Json
            if($original.Host -ine $cfg.HostName -or $original.Run -ne $ReportId){throw 'The report does not match the server or run ID'}
            if($write){
                $body=Format-QueuedReport $original -Html:($cfg.Mail.Format -eq 'HTML')
                $attach=if($cfg.Mail.AttachReport){if($cfg.Mail.AttachmentFormat -eq 'PDF'){
                    $originalPdf=[IO.Path]::ChangeExtension($file.FullName,'.pdf')
                    & { $run=$original;$steps=$original.Steps;Export-PdfReport $originalPdf }
                    $originalPdf
                }else{$file.FullName}}
                Send-ReportMail $body "WSUS $($original.Host) $ReportId $($original.State)" $attach
                [IO.File]::Delete((Join-Path $reportRoot ($ReportId+'.pending')))
            }
            [pscustomobject]@{OriginalRun=$ReportId;Sent=[bool]$write}
        }
        'ListTools' {(Get-Command $PSCommandPath).Parameters['Tool'].Attributes|Where-Object {$_ -is [Management.Automation.ValidateSetAttribute]}|ForEach-Object ValidValues}
        'Retire' {
            if($write){
                Invoke-Db 'DROP TRIGGER IF EXISTS dbo.WsusMaintenance_WsusOsLabel;'
                Remove-WsusIndexes
                if(Get-TaskExact $taskName){Unregister-ScheduledTask -TaskPath '\' -TaskName $taskName -Confirm:$false}
            }
            'Remove the maintenance task, trigger and custom indexes. Keep reports and backups.'
        }
        'CleanEsdFiles' {
            $sql="SELECT f.FileDigest INTO #unused FROM dbo.tbFile f WHERE f.FileName LIKE '%.esd%' AND NOT EXISTS (SELECT 1 FROM dbo.tbFileForRevision l WHERE l.FileDigest=f.FileDigest);"
            if($write){
                Invoke-Db ("SET XACT_ABORT ON; SET TRANSACTION ISOLATION LEVEL SERIALIZABLE; BEGIN TRAN; "+$sql+"DELETE s FROM dbo.tbFileOnServer s JOIN #unused d ON s.FileDigest=d.FileDigest; DELETE f FROM dbo.tbFile f JOIN #unused d ON f.FileDigest=d.FileDigest; SELECT COUNT_BIG(*) AS Removed FROM #unused; COMMIT; DROP TABLE #unused; SET TRANSACTION ISOLATION LEVEL READ COMMITTED;") -Rows
            }else{Invoke-Db ($sql+'SELECT COUNT_BIG(*) AS Candidates FROM #unused; DROP TABLE #unused;') -Rows}
        }
        'FixNonDssUpdate' {
            if($UpdateId -eq [guid]::Empty){throw 'Specify the affected update GUID with -UpdateId'}
            if(!$write){return (Invoke-Db 'SELECT u.UpdateID,r.RevisionNumber FROM dbo.tbUpdate u JOIN dbo.tbRevision r ON r.LocalUpdateID=u.LocalUpdateID AND r.IsLatestRevision=1 WHERE u.UpdateID=@id' @{id=$UpdateId} -Rows)}
            Invoke-Db @'
SET NOCOUNT ON;
DECLARE @idLocal int, @revision int, @rc int, @matched bit=0, @msg nvarchar(2048);
SELECT @idLocal=u.LocalUpdateID,@revision=r.RevisionNumber FROM dbo.tbUpdate u
JOIN dbo.tbRevision r ON r.LocalUpdateID=u.LocalUpdateID AND r.IsLatestRevision=1 WHERE u.UpdateID=@id;
IF @revision IS NULL THROW 51000,'No latest revision for this update',1;
CREATE TABLE #obsolete (Id int);
INSERT #obsolete EXEC dbo.spGetObsoleteUpdatesToCleanup;
IF NOT EXISTS(SELECT 1 FROM #obsolete WHERE Id=@idLocal) THROW 51000,'Not an obsolete update',1;
BEGIN TRANSACTION;
BEGIN TRY
 EXEC @rc=dbo.spDeleteUpdate @idLocal;
 ROLLBACK;
END TRY
BEGIN CATCH
 SET @msg=ERROR_MESSAGE();
 IF @@TRANCOUNT>0 ROLLBACK;
 IF @msg LIKE '%still deployed to a Non DSS Target Group%' SET @matched=1;
 ELSE THROW;
END CATCH;
IF @matched=1 AND @apply=1
BEGIN
 DECLARE @actor nvarchar(256)=ORIGINAL_LOGIN();
 EXEC @rc=dbo.spDeployUpdate @updateID=@id,@revisionNumber=@revision,@actionID=3,
 @targetGroupID='B73CA6ED-5727-47F3-84DE-015E03F6A88A',@adminName=@actor,
 @isAssigned=1,@downloadPriority=1,@failIfReplica=1,@isReplica=0;
 IF @rc<>0 THROW 51000,'Block deployment failed',1;
END;
SELECT @id AS UpdateId,@matched AS NonDssFailure,@apply AS RequestedWrite;
'@ @{id=$UpdateId;apply=[int]$write} -Rows
        }
        'GmailAuthorize' {Initialize-GmailAuthorization}
        'GraphCertificate' {
            if($write){
                New-SelfSignedCertificate -Subject 'CN=WSUS Maintenance Report' -CertStoreLocation 'Cert:\LocalMachine\My' -KeyAlgorithm RSA -KeyLength 3072 -KeyExportPolicy NonExportable -KeyUsage DigitalSignature -NotAfter (Get-Date).AddYears(1)|Select-Object Subject,Thumbprint,NotAfter
            }else{'Create a local Graph certificate. Register the public key in your application.'}
        }
        'SaveMailCredential' {
            $dest=switch($Setting){'SMTP'{$cfg.Mail.CredentialFile} 'GmailRefreshToken'{$cfg.Mail.GmailCredentialFile} 'GmailClientSecret'{$cfg.Mail.GmailClientSecretFile} default{throw 'Set -Setting to SMTP, GmailRefreshToken or GmailClientSecret'}}
            if(!$dest -or [IO.Path]::GetExtension($dest) -ine '.clixml'){throw 'Configure a local CredentialFile path ending in .clixml'}
            $null=Get-RegularDirectory (Split-Path $dest -Parent) -Create:$write
            if($write){$cred=Get-Credential -Message 'Enter the mail account password or token in the password field (DPAPI, current user)';if(!$cred){throw 'Canceled'};try{$cred|Export-Clixml -LiteralPath $dest -NoClobber}finally{$cred.Password.Dispose()}}
            'DPAPI CurrentUser requires the same identity to send mail.'
        }
        'ObsoleteUpdates' {Invoke-Wizard $Tool}
        'CompressRevisions' {Invoke-Wizard $Tool}
        'OsData' {Invoke-Db 'SELECT c.FullDomainName,d.OSDescription,d.OSMajorVersion,d.OSMinorVersion,d.OSBuildNumber,d.OldProductType,d.NewProductType FROM dbo.tbComputerTarget c JOIN dbo.tbComputerTargetDetail d ON c.TargetID=d.TargetID' -Rows}
        'ResetOsLabels' {
            if($write){Invoke-Db 'SET XACT_ABORT ON; BEGIN TRAN; DROP TRIGGER IF EXISTS dbo.WsusMaintenance_WsusOsLabel; UPDATE dbo.tbComputerTargetDetail SET OSDescription=NULL WHERE OSDescription IS NOT NULL; COMMIT;'}
            'Clear OS descriptions and remove the maintenance trigger'
        }
        'LegacyEsd' {
            Invoke-Db "SELECT u.UpdateID,r.RevisionID,f.FileName,f.IsEncrypted,CASE WHEN f.IsEncrypted=1 THEN 'EncryptedWithoutKey' ELSE 'LegacyBuildWithoutKey' END AS Finding FROM dbo.tbFile f JOIN dbo.tbFileForRevision l ON l.FileDigest=f.FileDigest JOIN dbo.tbRevision r ON r.RevisionID=l.RevisionID JOIN dbo.tbUpdate u ON u.LocalUpdateID=r.LocalUpdateID JOIN dbo.tbProperty p ON p.RevisionID=r.RevisionID WHERE p.PublicationState=0 AND f.DecryptionKey IS NULL AND (f.IsEncrypted=1 OR f.FileName LIKE '%14393%.esd' OR f.FileName LIKE '%15063%.esd' OR f.FileName LIKE '%16299%.esd')" -Rows
        }
        'BrokenRevisions' {
            if($write){
                if($RevisionId -le 0 -or $UpdateId -eq [guid]::Empty){throw 'Targeted repair requires -RevisionId and -UpdateId'}
                Repair-DriverRevision $RevisionId $UpdateId
            }
            Invoke-Db "SELECT r.RevisionID,u.UpdateID,u.UpdateTypeID FROM dbo.tbRevision r JOIN dbo.tbUpdate u ON u.LocalUpdateID=r.LocalUpdateID WHERE NOT EXISTS(SELECT 1 FROM dbo.tbProperty p WHERE p.RevisionID=r.RevisionID)" -Rows
        }
        'Health' {Get-Health}
        'Backup' {Backup-SusDatabase}
        'Statistics' {Get-Stats}
        'Reindex' {Update-SqlIndexes}
        'Optimize' {Install-SqlOptimization}
        'DuplicateIndexes' {Find-DuplicateIndexes}
        'Detectoids' {Remove-TestDetectoids}
        'Orphans' {Invoke-RowCleanup 'tbPrerequisiteDependency' 'p' $orphanWhere -Maximum $cfg.OrphanMaxRows}
        'NonDssGroups' {Invoke-RowCleanup 'tbDeployment' 'd' $groupWhere}
        'Shrink' {Resize-SusDatabase}
        'CheckDB' {Test-SusDatabase}
        'RepairDB' {Repair-SusDatabase}
        'Products' {Get-NewCategories}
        'RemoveProduct' {Remove-ProductById}
        'Computers' {Remove-InactiveComputer}
        'OsLabels' {
            if($write -and $TakeOver){Switch-OsLabelTrigger}else{Update-OsLabels}
        }
        'RemoveOsTrigger' {if($write){Invoke-Db "DROP TRIGGER IF EXISTS dbo.WsusMaintenance_WsusOsLabel"};'dbo.WsusMaintenance_WsusOsLabel'}
        'RemoveOwnIndexes' {Remove-WsusIndexes}
        'Cleanup' {Invoke-Wizard}
        'Declines' {Invoke-Declines}
        'DeclinedFiles' {Remove-Declined}
        'Drivers' {Remove-Declined -DriversOnly}
        'SyncHistory' {Remove-SyncHistory}
        'IisLogs' {Remove-OldIisLogs}
        'GetSetting' {Get-IisSetting $Setting}
        'SetSetting' {Get-IisSetting $Setting $Value -Set}
        'SetMime' {Set-WsusMime $Setting $Value Set}
        'RemoveMime' {Set-WsusMime $Setting '' Remove}
        'ResetEsd' {Set-WsusMime '.esd' '' Reset}
        'TestMail' {if($write){Send-ReportMail "Test message from $env:COMPUTERNAME." 'WSUS Maintenance mail test' ''};"Mail provider: $($cfg.Mail.Provider)"}
        'StartServices' {
            if($write){Start-Service 'MSSQL$MICROSOFT##WID';Start-Service WsusService;if((Get-WebAppPoolState WsusPool).Value -ne 'Started'){Start-WebAppPool WsusPool}}
            Get-Service 'MSSQL$MICROSOFT##WID',WsusService|Select-Object Name,Status
        }
        'StartSync' {if($write){$subscription.StartSynchronization()};[string]$subscription.GetSynchronizationStatus()}
        'StopSync' {if($write){$subscription.StopSynchronization()};[string]$subscription.GetSynchronizationStatus()}
        'TaskInfo' {$t=Get-TaskExact $taskName;if($t){$t|Get-ScheduledTaskInfo|Select-Object LastRunTime,LastTaskResult,NextRunTime}}
    }
}

function Test-SusDatabase {
    $errorsFound=@(Invoke-Db 'DBCC CHECKDB(SUSDB) WITH TABLERESULTS,NO_INFOMSGS,ALL_ERRORMSGS' -Rows)
    if($errorsFound.Count){throw ("DBCC CHECKDB returned {0} findings. First finding: {1}" -f $errorsFound.Count,($errorsFound[0]|ConvertTo-Json -Compress))}
    'DBCC CHECKDB reported no consistency errors'
}
function Repair-SusDatabase {
    $level=if($AllowDataLoss){'REPAIR_ALLOW_DATA_LOSS'}else{'REPAIR_REBUILD'}
    if(!$write){return "Manual DBCC repair mode $level will terminate existing SUSDB connections."}
    if(!$script:verifiedBackup){throw 'A verified backup is required'}
    # Separate connection in master; release single-user mode even on DBCC failure.
    $builder=[Data.SqlClient.SqlConnectionStringBuilder]::new($connection.ConnectionString)
    $builder.InitialCatalog='master'
    $admin=[Data.SqlClient.SqlConnection]::new($builder.ConnectionString)
    try{
        $admin.Open()
        $cmd=$admin.CreateCommand()
        $cmd.CommandTimeout=$cfg.SqlTimeoutSeconds
        try{
            $cmd.CommandText="ALTER DATABASE SUSDB SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DBCC CHECKDB(SUSDB,$level) WITH NO_INFOMSGS,ALL_ERRORMSGS;"
            $null=$cmd.ExecuteNonQuery()
        }finally{
            $cmd.CommandText='ALTER DATABASE SUSDB SET MULTI_USER WITH ROLLBACK IMMEDIATE'
            try{$null=$cmd.ExecuteNonQuery()}finally{$cmd.Dispose()}
        }
        $connection.Close()
        $connection.Open()
        Test-SusDatabase
    }finally{$admin.Dispose()}
}
function Switch-OsLabelTrigger {
    if(!$script:verifiedBackup){throw 'A verified backup is required'}
    Invoke-Db 'SET XACT_ABORT ON; BEGIN TRANSACTION;'
    try{
        Invoke-Db "IF EXISTS(SELECT 1 FROM sys.triggers WHERE name=N'AJTek_trOnUpdatingComputerTarget' AND parent_id=OBJECT_ID('dbo.tbComputerTargetDetail') AND is_disabled=0) DISABLE TRIGGER dbo.AJTek_trOnUpdatingComputerTarget ON dbo.tbComputerTargetDetail;"
        Update-OsLabels
        Invoke-Db 'COMMIT TRANSACTION;'
    }catch{Invoke-Db 'IF @@TRANCOUNT>0 ROLLBACK TRANSACTION;';throw}
}
function Invoke-Routine {
    $monthly=$period -in 'First','Monthly','Quarterly'
    $quarter=$period -eq 'Quarterly'
    if($monthly){Step 'SUSDB backup' {Backup-SusDatabase}}
    if($period -eq 'First'){Step 'SQL optimizations' {Install-SqlOptimization}}
    if($monthly){Step 'Duplicate indexes' {Find-DuplicateIndexes}}
    if($period -eq 'First' -and $cfg.FirstDriverCleanup -ne $false){Step 'Initial driver cleanup' {Remove-Declined -AllDrivers}}
    if($quarter){
        Step 'Declined drivers' {Remove-Declined -DriversOnly}
        Step 'Declined updates' {Remove-Declined}
    }
    Step 'Decline updates' {Invoke-Declines}
    Step 'Synchronization history' {Remove-SyncHistory}
    Step 'Computer registrations' {Remove-InactiveComputer}
    if($cfg.RenameComputers){Step 'OS labels' {
        if($period -eq 'First' -and $write -and $TakeOver){Switch-OsLabelTrigger}else{Update-OsLabels}
    }}
    $calendar=$Mode -in 'Scheduled','Audit'
    $orphansDue=if($cfg.OrphanFrequency -eq 'Daily'){$calendar -or $period -eq 'Daily'}else{$period -in 'Monthly','Quarterly'}
    if($cfg.CleanOrphans -and $orphansDue){Step 'Orphaned data' {Invoke-RowCleanup 'tbPrerequisiteDependency' 'p' $orphanWhere -Maximum $cfg.OrphanMaxRows}}
    if($monthly){
        Step 'New products and classifications' {Get-NewCategories}
        Step 'IIS log retention' {Remove-OldIisLogs}
    }
    Step 'WSUS Cleanup Wizard' {Invoke-Wizard}
    $shrinkDue=$period -eq $cfg.ShrinkFrequency -or ($calendar -and $quarter -and $cfg.ShrinkFrequency -eq 'Monthly')
    if($shrinkDue){Step 'SQL file sizes' {Resize-SusDatabase}}
    Step 'Index maintenance and statistics' {Update-SqlIndexes}
    Step 'Database metrics' {Get-Stats}
}

function Open-SusConnection {
    $setup=Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Update Services\Server\Setup'
    if($setup.SqlDatabaseName -ine 'SUSDB' -or $setup.SqlServerName -notlike '*MICROSOFT##WID*'){throw 'The configuration requires a local WID instance with SUSDB'}
    $s=[Data.SqlClient.SqlConnection]::new('Server=np:\\.\pipe\MICROSOFT##WID\tsql\query;Database=SUSDB;Integrated Security=true;Connect Timeout=15;Application Name=WSUS Maintenance')
    try{$s.Open();return $s}catch{$s.Dispose();throw}
}
function Render-Report([switch]$Html){
    $rows=@($steps|ForEach-Object {[pscustomobject]@{Step=$_.Name;Status=$_.State;Details=if($_.Error){$_.Error}else{($_.Result|ConvertTo-Json -Compress -Depth 6)}}})
    if($run.Error){$rows+= [pscustomobject]@{Step='Run';Status='Failed';Details=$run.Error}}
    if($run.SyncError){$rows+= [pscustomobject]@{Step='Resume synchronization';Status='Failed';Details=$run.SyncError}}
    if($run.MailError){$rows+= [pscustomobject]@{Step='Mail';Status='Failed';Details=$run.MailError}}
    if($Html){return (($rows|ConvertTo-Html -Title "WSUS $($run.Host) $($run.State)" -PreContent "<h1>WSUS $($run.Host) $($run.State)</h1>") -join [Environment]::NewLine)}
    return (($rows|ForEach-Object {"$($_.Step) [$($_.Status)] $($_.Details)"}) -join [Environment]::NewLine)
}

function Export-PdfReport([string]$File){
    # Use WinAnsi for the built-in Courier font in the multi-page PDF.
    $enc=[Text.Encoding]::GetEncoding(1252)
    $rows=@(
        "WSUS Maintenance - $($run.Host)"
        $run.StartUTC
        "Status: $($run.State)"
        "Report: $($run.Run)"
        foreach($s in $steps){
            "$($s.State) - $($s.Name)"
            if($s.Error){"Error: $($s.Error)"}
            foreach($item in $s.Result){ConvertTo-Json -InputObject $item -Depth 10 -Compress}
        }
        $run.Error
        $run.MailError
        $run.SyncError
    )|Where-Object {$_}
    $lines=@(foreach($row in $rows){$clean=([string]$row -replace '[\x00-\x1f]',' ');for($i=0;$i -lt $clean.Length;$i+=82){$clean.Substring($i,[Math]::Min(82,$clean.Length-$i))}})
    $objects=[Collections.Generic.List[string]]::new()
    $objects.Add('<< /Type /Catalog /Pages 2 0 R >>')
    $pages=[int][Math]::Ceiling($lines.Count/48.0)
    $refs=@(for($i=0;$i -lt $pages;$i++){"$(4+2*$i) 0 R"})
    $objects.Add("<< /Type /Pages /Count $pages /Kids [ $($refs -join ' ') ] >>")
    $objects.Add('<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /WinAnsiEncoding >>')
    for($i=0;$i -lt $pages;$i++){
        $objects.Add("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /Font << /F1 3 0 R >> >> /Contents $(5+2*$i) 0 R >>")
        $body=[Text.StringBuilder]::new('BT /F1 10 Tf 48 790 Td 15 TL ')
        foreach($line in $lines[($i*48)..([Math]::Min($lines.Count-1,$i*48+47))]){
            $literal=$line.Replace('\','\\').Replace('(','\(').Replace(')','\)')
            $null=$body.Append("($literal) Tj T* ")
        }
        $null=$body.Append('ET')
        $objects.Add("<< /Length $($enc.GetByteCount($body.ToString())) >>"+[char]10+'stream'+[char]10+$body.ToString()+[char]10+'endstream')
    }
    $stream=[IO.File]::Open($File,'Create','Write','None')
    try{
        $offsets=[Collections.Generic.List[long]]::new()
        function Put([string]$s){$bytes=$enc.GetBytes($s+[char]10);$stream.Write($bytes,0,$bytes.Length)}
        Put '%PDF-1.4'
        for($i=0;$i -lt $objects.Count;$i++){$offsets.Add($stream.Position);Put "$($i+1) 0 obj";Put $objects[$i];Put 'endobj'}
        $start=$stream.Position
        Put 'xref';Put "0 $($objects.Count+1)";Put '0000000000 65535 f '
        foreach($off in $offsets){Put ($off.ToString('0000000000')+' 00000 n ')}
        Put "trailer << /Size $($objects.Count+1) /Root 1 0 R >>";Put 'startxref';Put "$start";Put '%%EOF'
    }finally{$stream.Dispose()}
}

$mutex=[Threading.Mutex]::new($false,'Global\WsusMaintenance.Run')
$locked=$false
try{
    # A short approval pass can start just before a scheduled run. Keep one writer.
    $timer=[Diagnostics.Stopwatch]::StartNew()
    $locked=Enter-WsusMaintenanceLock $mutex ($write -and $Mode -in 'Scheduled','First','Daily','Monthly','Quarterly')
    $run.LockWaitMilliseconds=$timer.ElapsedMilliseconds
    if(!$locked){throw 'Another WSUS maintenance instance is running'}
    if($write -and $Mode -in 'First','Daily','Monthly','Quarterly','Scheduled'){Write-WsusEvent 4100}
    $period=Get-RunPeriod $cfg (Get-Date) $Mode
    if($Mode -in 'Scheduled','Audit'){
        $today=Get-Date
        $first=$calendarStart
        if($SimulateMissed){
            $first=$today.Date.AddDays(1-$today.Day).AddMonths(1)
            for($i=0;$i -lt 12;$i++){
                $due=$first.AddDays([math]::Min([int]$cfg.MonthDay,[datetime]::DaysInMonth($first.Year,$first.Month))-1)
                if((Get-RunPeriod $cfg $due Scheduled) -eq $SimulateMissed){break}
                $first=$first.AddMonths(1)
            }
            if($i -eq 12){throw 'No matching period in the calendar'}
            $today=$due.AddDays(1)
            $history=@()
        }else{$history=@(Read-WsusCalendarHistory $reportRoot $first)}
        $plan=Get-WsusCalendarPlan $cfg $today $first $history
        $period=$plan.Period
        $run.CalendarDue=$plan.DueMonth
        Step 'Maintenance calendar' {
            $plan
            if($SimulateMissed){
                $record=[ordered]@{Host=$cfg.HostName;Mode='Scheduled';Period=$plan.Period;Apply=$true;StartUTC=$today.ToUniversalTime();EndUTC=$today.ToUniversalTime();CalendarDue=$plan.DueMonth;State='Failed'}
                $retry=Get-WsusCalendarPlan $cfg $today $first @([pscustomobject]$record)
                $record.State='Completed'
                $next=Get-WsusCalendarPlan $cfg $today $first @([pscustomobject]$record)
                [pscustomobject]@{Simulation=$true;SimulatedDate=$today.ToString('yyyy-MM-dd');AfterFailure=$retry.Period;AfterSuccess=$next.Period}
            }
        }
    }
    if($Mode -eq 'Tools'){$period='Monthly'}
    $run.Period=$period
    if($Mode -eq 'InstallTask'){Step 'Register scheduled task' {Register-Maintenance}}
    elseif($Mode -eq 'RemoveTask'){
        Step 'Remove maintenance task' {if($write -and (Get-TaskExact $taskName)){Unregister-ScheduledTask -TaskName $taskName -TaskPath '\' -Confirm:$false};$taskName}
    }else{
        Import-Module WebAdministration -ErrorAction Stop
        $old=Get-TaskExact $oldTask
        $changesWsus=$Mode -ne 'Tools' -or $Tool -notin 'GetSetting','Health','Statistics','CheckDB','LegacyEsd','BrokenRevisions','OsData','Products','TaskInfo','ListTools','TestMail','GmailAuthorize','GraphCertificate','SaveMailCredential','ClientReports','ResendReport'
        $backupOnly=$Mode -eq 'Tools' -and $Tool -eq 'Backup'
        if($write -and $changesWsus -and $old -and ($old.State -eq 'Running' -or ($old.Settings.Enabled -and !$backupOnly))){throw 'An existing WSUS maintenance task is active. Complete the takeover first.'}
        if($write -and $Mode -in 'First','Daily','Monthly','Quarterly','Scheduled'){
            Step 'WID and WsusPool' {
                $wid=Get-Service 'MSSQL$MICROSOFT##WID'
                if($wid.Status -ne 'Running'){Start-Service -InputObject $wid}
                if((Get-WebAppPoolState WsusPool).Value -ne 'Started'){Start-WebAppPool WsusPool}
                'WID and the application pool are available'
            }
        }
        if($Mode -eq 'Tools' -and $Tool -in 'StartServices','TestMail','TaskInfo','SetMime','RemoveMime','ResetEsd','ListTools','GmailAuthorize','GraphCertificate','SaveMailCredential','ResendReport'){
            Step $Tool {Invoke-SelectedTool}
        }else{
            $connection=Open-SusConnection
            $identity=Invoke-Db "SELECT CONVERT(nvarchar(128),SERVERPROPERTY('MachineName')) AS HostName,DB_NAME() AS DbName" -Rows
            if($identity.HostName -ine $cfg.HostName -or $identity.DbName -ne 'SUSDB'){throw 'Unexpected SQL target'}
            $databaseOnly=$Mode -eq 'Tools' -and $Tool -in 'Backup','Statistics','Reindex','Optimize','DuplicateIndexes','Detectoids','Orphans','NonDssGroups','Shrink','CheckDB','RepairDB','OsLabels','RemoveOsTrigger','RemoveOwnIndexes','SyncHistory','LegacyEsd','BrokenRevisions','OsData','ResetOsLabels','CleanEsdFiles','Retire'
            if(!$databaseOnly){
                Import-Module UpdateServices -ErrorAction Stop
                $wsus=Get-WsusServer -Name $cfg.Fqdn -PortNumber $cfg.TlsPort -UseSsl
                $wsus.PreferredCulture='en'
                if($wsus.Name.Split('.')[0] -ine $cfg.HostName){throw 'Unexpected WSUS target'}
                $subscription=$wsus.GetSubscription()
                if($write -and $wsus.GetConfiguration().IsReplicaServer){throw 'Write mode requires a standalone server'}
            }
            if($Mode -eq 'Tools'){
                if($write -and ($Tool -in 'Optimize','DuplicateIndexes','BrokenRevisions','Detectoids','Orphans','NonDssGroups','FixNonDssUpdate','RepairDB','RemoveProduct','RemoveOwnIndexes','RemoveOsTrigger','ResetOsLabels','Drivers','DeclinedFiles','Shrink','CleanEsdFiles','Retire' -or ($Tool -eq 'OsLabels' -and $TakeOver))){Step 'Backup before tool operation' {Backup-SusDatabase}}
                Step $Tool {Invoke-SelectedTool}
            }else{
                Step 'System health' {Get-Health}
                Step 'Client reports and IIS access logs' {Get-WsusReportingHealth}
                Step 'Last upstream synchronization and free disk space' {Get-SyncAndStorage}
                if($write -and $cfg.RenameComputers -and !($period -eq 'First' -and $TakeOver)){
                    $legacyTrigger=Invoke-Db "SELECT name FROM sys.triggers WHERE parent_id=OBJECT_ID('dbo.tbComputerTargetDetail') AND is_disabled=0 AND name LIKE N'AJTek%'" -Rows
                    if($legacyTrigger){throw 'A previous OS trigger is active. Run -Mode Tools -Tool OsLabels -Apply -TakeOver first.'}
                }
                if($write -and [string]$subscription.GetSynchronizationStatus() -ne 'NotProcessing'){
                    $subscription.StopSynchronization()
                    $script:syncStopped=$true
                    $deadline=(Get-Date).AddSeconds(90)
                    while([string]$subscription.GetSynchronizationStatus() -ne 'NotProcessing'){
                        if((Get-Date) -gt $deadline){throw 'Synchronization is still active'}
                        Start-Sleep -Seconds 2
                    }
                }
                Invoke-Routine
            }
        }
    }
    $run.State=if($write){'Completed'}else{'Preview'}
}catch{$run.State='Failed';$run.Error=$_.Exception.Message}
finally{
    try{
        if($script:syncStopped){try{$subscription.StartSynchronization();$run.SyncResumed=$true}catch{$run.State='Failed';$run.SyncError=$_.Exception.Message}}
        if($connection){$connection.Dispose()}
        $run.EndUTC=[datetime]::UtcNow.ToString('o')
        if($write -and $run.State -eq 'Completed' -and $Mode -in 'Scheduled','Monthly','Quarterly' -and $period -in 'Monthly','Quarterly'){$run.MaintenanceCompletedUTC=$run.EndUTC}
        Save-Run
        $htmlPath=[IO.Path]::ChangeExtension($jsonPath,'.html')
        [IO.File]::WriteAllText($htmlPath,(Render-Report -Html),[Text.UTF8Encoding]::new($false))
        $pdfPath=[IO.Path]::ChangeExtension($jsonPath,'.pdf')
        if($ExportFormat -eq 'Text'){[IO.File]::WriteAllText([IO.Path]::ChangeExtension($jsonPath,'.txt'),(Render-Report),[Text.UTF8Encoding]::new($false))}
        if($ExportFormat -eq 'PDF' -or ($cfg.Mail.AttachReport -and $cfg.Mail.AttachmentFormat -eq 'PDF')){Export-PdfReport $pdfPath}
        if($write -and $Mode -in 'Scheduled','Daily','Monthly','Quarterly','First' -and $cfg.Mail.Provider -ne 'Off'){
            Add-ReportQueueItem $reportRoot $run.Run
            if($cfg.Mail.Frequency -ne 'Weekly' -or (Get-Date).DayOfWeek -eq $cfg.Mail.WeeklyDay -or $run.State -eq 'Failed'){
                try{
                    $attachment=if($cfg.Mail.AttachReport){if($cfg.Mail.AttachmentFormat -eq 'PDF'){$pdfPath}else{$jsonPath}}
                    $run.DeliveredReports=Send-QueuedReports $reportRoot $attachment
                    $run.Mail='AcceptedByProvider'
                }catch{$run.Mail='Failed';$run.MailError=$_.Exception.Message;if($run.State -ne 'Failed'){$run.State='MailFailed'}}
            }else{$run.Mail='WeeklySchedule'}
        }
        Save-Run
        [IO.File]::WriteAllText($htmlPath,(Render-Report -Html),[Text.UTF8Encoding]::new($false))
        if($run.Mail -eq 'Failed'){
            if($ExportFormat -eq 'Text'){[IO.File]::WriteAllText([IO.Path]::ChangeExtension($jsonPath,'.txt'),(Render-Report))}
            if([IO.File]::Exists($pdfPath)){Export-PdfReport $pdfPath}
        }
        if($write -and $Mode -in 'First','Daily','Monthly','Quarterly','Scheduled'){
            $eventId=if($run.State -eq 'Completed'){4101}else{4102}
            Write-WsusEvent $eventId
        }
        Write-Output "$($run.State): $jsonPath"
    }catch{
        $run.State='Failed'
        $run.FinalizationError=$_.Exception.Message
        if($write -and $Mode -in 'First','Daily','Monthly','Quarterly','Scheduled'){Write-WsusEvent 4102}
        Save-Run
        throw
    }finally{if($locked){$mutex.ReleaseMutex()};$mutex.Dispose()}
}
if($run.State -in 'Failed','MailFailed'){throw "WSUS maintenance: $($run.Error) $($run.MailError) $($run.SyncError) | $jsonPath"}
