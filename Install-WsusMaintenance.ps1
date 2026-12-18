#requires -Version 5.1
# Author: Andreas K.
<#
.SYNOPSIS
Installs or upgrades the complete local WSUS Maintenance package.
.DESCRIPTION
Fresh interactive installs ask for site settings and explicit decline rules.
Use -ConfigPath for unattended installs. Upgrades preserve Maintenance.json unless
you explicitly supply a replacement. Task registration is opt-in.
.PARAMETER UpdateSchedules
Refresh existing standard SYSTEM schedules, including retry evidence for filtered approvals.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ConfigPath,
    [switch]$RegisterTask,
    [switch]$UpdateSchedules,
    [switch]$NonInteractive
)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'WsusOperations.ps1')
$root=Join-Path $env:ProgramFiles 'WSUS Maintenance'
$configFile=Join-Path $root 'Maintenance.json'
$package=(Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Package.psd1')).Files
# Releases before 1.8 used the last word of the installation directory for
# both JSON names. Identify the installed layout without loading its scripts.
function Find-PreviousSite {
    if(!(Test-Path -LiteralPath $env:ProgramFiles)){return}
    $sites=@(foreach($folder in Get-ChildItem -LiteralPath $env:ProgramFiles -Directory -Filter 'WSUS *' -Force){
        if($folder.FullName -ieq $root -or $folder.Name -notmatch '^WSUS ([a-z]+)$' -or ($folder.Attributes -band 1024)){continue}
        $stem=$Matches[1]
        $site=Join-Path $folder.FullName ($stem+'.json')
        if(!(Test-Path -LiteralPath $site -PathType Leaf) -or !(Test-Path -LiteralPath (Join-Path $folder.FullName 'Invoke-Wsus.ps1') -PathType Leaf)){continue}
        $versionFile=Join-Path $folder.FullName VERSION
        if(!(Test-Path -LiteralPath $versionFile -PathType Leaf) -or ((Get-Item -LiteralPath $versionFile -Force).Attributes -band 1024) -or
           ([IO.File]::ReadAllText($versionFile)).Trim() -notmatch '^1\.[567]\.\d+$'){throw 'Review the previous installation version'}
        if((Test-Path -LiteralPath (Join-Path $folder.FullName 'Maintenance.json')) -or
           (Test-Path -LiteralPath (Join-Path $folder.FullName 'Maintenance.example.json'))){throw 'Conflicting configuration files'}
        [pscustomobject]@{Directory=$folder.FullName;Name=$folder.Name;Config=$site;Example=($stem+'.example.json')}
    })
    if($sites.Count -gt 1 -or ($sites.Count -and (Test-Path -LiteralPath $root))){throw 'Multiple installation directories found. Resolve the conflict before installing.'}
    $sites
}

function Set-StandardSchedule([xml]$Xml,[bool]$Daily,[int]$Minute){
    $triggers=$Xml.Task.Triggers
    if($triggers.ChildNodes.Count -ne 1){throw 'Expected a single trigger'}
    if($Daily){
        if($triggers.CalendarTrigger.ScheduleByDay.DaysInterval -ne '1' -or $triggers.CalendarTrigger.Repetition){throw 'Expected daily maintenance'}
        $settings=$Xml.Task.Settings
        # Keep the original principal, trigger, battery policy and execution limit.
        foreach($node in @($settings.SelectNodes("*[local-name()='RestartOnFailure']"))){$null=$settings.RemoveChild($node)}
        $restart=$Xml.CreateElement('RestartOnFailure',$settings.NamespaceURI)
        foreach($key in 'Interval','Count'){
            $child=$Xml.CreateElement($key,$settings.NamespaceURI)
            $child.InnerText=if($key -eq 'Interval'){'PT10M'}else{'3'}
            $null=$restart.AppendChild($child)
        }
        $null=$settings.AppendChild($restart)
    }else{
        $trigger=$triggers.TimeTrigger
        if($trigger.Repetition.Interval -ne 'PT15M' -or $trigger.Repetition.Duration -or $trigger.EndBoundary){throw 'Expected continuous 15-minute approvals'}
        # Anchor the phase to the actual daily trigger, including non-hourly starts.
        $stamp=[string]$trigger.StartBoundary
        if($stamp -notmatch '^(\d{4}-\d\d-\d\dT\d\d:)(\d\d)(:\d\d.*)$'){throw 'Invalid approval boundary'}
        $offset=($Minute+5)%15
        $newMinute=15*[math]::Floor([int]$Matches[2]/15)+$offset
        $trigger.StartBoundary=[string]($Matches[1]+$newMinute.ToString('00')+$Matches[3])
        $action=$Xml.Task.Actions.Exec
        if($action.Arguments -notmatch ' -ReportRetries$'){$action.Arguments=[string]($action.Arguments+' -ReportRetries')}
    }
}

function Get-MigrationTasks($Site,[switch]$Refresh){
    $found=@(Get-ScheduledTask|Where-Object {
        $_.TaskName -in $Site.Name,'WSUS Maintenance' -or
        ($_.Actions.Arguments -join ' ').IndexOf($Site.Directory+'\',[StringComparison]::OrdinalIgnoreCase) -ge 0 -or
        $_.Actions.WorkingDirectory -contains $Site.Directory
    })
    foreach($task in $found){
        $daily=$task.TaskName -eq $Site.Name
        $entry=if($daily){'Invoke-Wsus.ps1'}else{'Invoke-WsusApprovals.ps1'}
        $act=$task.Actions[0]
        $oldScript=Join-Path $Site.Directory $entry
        $argumentPattern='^(?:-NoLogo )?-NoProfile -NonInteractive -File "'+[regex]::Escape($oldScript)+'" '
        $argumentPattern+=if($daily){'-Mode Scheduled -Apply$'}else{'-RuleIds "?[0-9,]+"? -SinceUtc "?[0-9T:Z-]+"? -Apply(?: -ReportRetries)?$'}
        if($act.Arguments -notmatch $argumentPattern -or $task.TaskPath -ne '\' -or (!$Refresh -and $task.TaskName -eq 'WSUS Maintenance') -or $task.Actions.Count -ne 1 -or
           $task.State -notin 'Ready','Disabled' -or $task.Principal.UserId -notin 'SYSTEM','S-1-5-18','NT AUTHORITY\SYSTEM' -or
           $act.Execute -ine "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -or
           $act.WorkingDirectory -ine $Site.Directory -or !$act.Arguments.Contains('"'+$oldScript+'"') -or
           (!$daily -and $task.TaskName -match [regex]::Escape($Site.Name))){throw "Review the task before migration: $($task.TaskName)"}
        $original=Export-ScheduledTask -TaskPath '\' -TaskName $task.TaskName
        $xml=[xml]$original
        $newName=if($daily){'WSUS Maintenance'}else{$task.TaskName}
        $xml.Task.RegistrationInfo.URI='\'+$newName
        $xml.Task.RegistrationInfo.Author='Andreas K.'
        $xml.Task.RegistrationInfo.Description=if($daily){'Local WSUS maintenance and verification'}else{'Approve eligible WSUS releases after synchronization'}
        $xml.Task.Actions.Exec.WorkingDirectory=[string]$root
        $xml.Task.Actions.Exec.Arguments=[string]$act.Arguments.Replace($oldScript,(Join-Path $root $entry))
        if($UpdateSchedules){
            if(!$daily -and $task.TaskName -ne 'WSUS Filtered Approvals'){throw 'Review custom approval tasks separately'}
            $minute=[int]$cfg.TaskTime.Split(':')[1]
            if($daily -and ([string]$xml.Task.Triggers.CalendarTrigger.StartBoundary -notlike ('*T'+$cfg.TaskTime+':*'))){throw 'Daily trigger differs from TaskTime'}
            Set-StandardSchedule $xml $daily $minute
        }
        [pscustomobject]@{Name=$task.TaskName;NewName=$newName;Original=$original;Updated=$xml.OuterXml;Enabled=[bool]$task.Settings.Enabled}
    }
}

function Set-SiteLayout($Site,[switch]$Restore){
    if($Restore){
        if(Test-Path -LiteralPath $configFile){[IO.File]::Move($configFile,(Join-Path $root ([IO.Path]::GetFileName($Site.Config))))}
        if(Test-Path -LiteralPath (Join-Path $root 'Maintenance.example.json')){
            [IO.File]::Move((Join-Path $root 'Maintenance.example.json'),(Join-Path $root $Site.Example))
        }
        [IO.Directory]::Move($root,$Site.Directory)
        return
    }
    [IO.Directory]::Move($Site.Directory,$root)
    try{
        [IO.File]::Move((Join-Path $root ([IO.Path]::GetFileName($Site.Config))),$configFile)
        $example=Join-Path $root $Site.Example
        if(Test-Path -LiteralPath $example){[IO.File]::Move($example,(Join-Path $root 'Maintenance.example.json'))}
    }catch{Set-SiteLayout $Site -Restore;throw}
}

function Read-Answer([string]$Prompt,[string]$Default){
    $answer=Read-Host "$Prompt [$Default]"
    if([string]::IsNullOrWhiteSpace($answer)){return $Default}
    $answer.Trim()
}
function New-SiteConfig {
    $cfg=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $PSScriptRoot 'Maintenance.example.json')|ConvertFrom-Json
    $cfg.HostName=$env:COMPUTERNAME
    $cfg.Fqdn=Read-Answer 'DNS name on the WSUS HTTPS certificate' ([Net.Dns]::GetHostEntry($env:COMPUTERNAME).HostName)
    $cfg.TlsPort=[int](Read-Answer 'WSUS HTTPS port' '8531')
    $cfg.BackupDirectory=Read-Answer 'Local WID backup directory' (Join-Path $env:SystemDrive 'WSUS Backups')
    $cfg.KeepBackups=[int](Read-Answer 'Verified backup generations to retain' '2')
    $cfg.TaskTime=Read-Answer 'Daily start time (local HH:mm)' $cfg.TaskTime
    $cfg.CalendarStartMonth=Read-Answer 'First calendar month to maintain (yyyy-MM)' (Get-Date -Format yyyy-MM)
    $keys=@($cfg.Filters.PSObject.Properties.Name)
    Write-Host ('Available custom decline rules: '+($keys -join ', '))
    $answer=Read-Answer 'Rules to enable (comma-separated exact names or none)' 'none'
    if($answer -ieq 'none'){$selected=@()}else{$selected=@($answer.Split(',')|ForEach-Object {$_.Trim()})}
    foreach($key in $selected){if($key -notin $keys){throw "Unknown decline rule: $key"}}
    foreach($key in $keys){$cfg.Filters.$key=$key -in $selected}
    $cfg.SupersededDays=[int](Read-Answer 'Minimum age in days for custom superseded update rules' '30')
    $cfg.SupersededDefinitionDays=$cfg.SupersededDays
    $cfg.SupersededUpgradeDays=$cfg.SupersededDays
    $cfg.RequireApprovedSuccessor=$true
    $cfg.ClientReportMaxAgeHours=[int](Read-Answer 'Warn after how many hours without a status report from a recently active client?' '72')
    $channel=Read-Answer 'Notification channel (EventLog or EventLog+SMTP)' 'EventLog'
    if($channel -eq 'EventLog+SMTP'){
        $cfg.Mail.Provider='SMTP'
        $cfg.Mail.Server=Read-Answer 'SMTP relay DNS name' ''
        $cfg.Mail.Port=[int](Read-Answer 'SMTP port with STARTTLS' '587')
        $cfg.Mail.From=([Net.Mail.MailAddress]::new((Read-Answer 'Sender address' ''))).Address
        $recipients=Read-Answer 'Report recipients (comma-separated addresses)' ''
        $cfg.Mail.To=@($recipients.Split(',')|ForEach-Object {([Net.Mail.MailAddress]::new($_.Trim())).Address})
        $cfg.Mail.Frequency=Read-Answer 'Report frequency (Daily or Weekly)' 'Weekly'
        if(!$cfg.Mail.Server -or $cfg.Mail.Port -lt 1 -or $cfg.Mail.Port -gt 65535 -or $cfg.Mail.Frequency -notin 'Daily','Weekly'){throw 'Invalid SMTP settings'}
    }elseif($channel -ne 'EventLog'){throw 'Choose EventLog or EventLog+SMTP'}
    Write-Host 'Application event 4102 reports failures. 4101 includes warnings. Configure monitoring recipients, repeats and missing-run alerts in your monitoring system.'
    $cfg
}
function Test-SiteConfig($site){
    $template=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Maintenance.example.json') -Encoding UTF8 -Raw|ConvertFrom-Json
    foreach($key in $template.PSObject.Properties.Name){
        if($key -in 'NativeDeclineExpired','NativeDeclineSuperseded','ProtectApprovedUpdates','FirstDriverCleanup'){continue}
        if(!$site.PSObject.Properties[$key]){throw "Configuration key missing: $key"}
    }
    if($site.HostName -ine $env:COMPUTERNAME -or [uri]::CheckHostName([string]$site.Fqdn) -ne 'Dns' -or
       $site.TlsPort -lt 1 -or $site.TlsPort -gt 65535 -or $site.KeepBackups -lt 1 -or
       $site.ClientReportMaxAgeHours -lt 1 -or $site.SupersededDays -lt 0){throw 'Check local host, TLS endpoint, retention and thresholds'}
    $null=[datetime]::ParseExact([string]$site.TaskTime,'HH:mm',[cultureinfo]::InvariantCulture)
    $null=[datetime]::ParseExact([string]$site.CalendarStartMonth,'yyyy-MM',[cultureinfo]::InvariantCulture)
    $backup=Get-RegularDirectory $site.BackupDirectory
    if($backup -ieq $root -or $backup.StartsWith($root+'\',[StringComparison]::OrdinalIgnoreCase) -or
       $root.StartsWith($backup+'\',[StringComparison]::OrdinalIgnoreCase)){throw 'Use a separate backup directory'}
}
if($PSVersionTable.PSEdition -ne 'Desktop' -or ![Environment]::Is64BitProcess){throw 'Use 64-bit Windows PowerShell 5.1'}
foreach($name in $package){
    $file=Get-Item -LiteralPath (Join-Path $PSScriptRoot $name)
    if($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw "Invalid package file: $name"}
}
$null=Get-RegularDirectory $root
$migration=Find-PreviousSite
$existing=$null -ne $migration -or (Test-Path -LiteralPath $configFile)
if((Test-Path -LiteralPath $root) -and !$existing){
    $unexpected=@(Get-ChildItem -LiteralPath $root -Force|Where-Object {
        $_.PSIsContainer -or ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        $_.Name -notmatch '^\d{8}-\d{6}-[a-f0-9]{32}\.(json|html|pdf|txt)$'
    })
    if($unexpected.Count){throw 'Destination contains existing files without a site configuration. Run setup from an extracted source directory outside Program Files.'}
}
if($ConfigPath -or $existing){
    $configSource=if($ConfigPath){$ConfigPath}elseif($migration){$migration.Config}else{$configFile}
    $item=Get-Item -LiteralPath $configSource
    if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Configuration is a link'}
    $configBytes=[IO.File]::ReadAllBytes($item.FullName)
    $cfg=Get-Content -LiteralPath $item.FullName -Encoding UTF8 -Raw|ConvertFrom-Json
}else{
    if($NonInteractive){throw 'Fresh unattended installations require -ConfigPath'}
    $cfg=New-SiteConfig
    $configBytes=[Text.UTF8Encoding]::new($false).GetBytes(($cfg|ConvertTo-Json -Depth 20))
}
Test-SiteConfig $cfg
if($UpdateSchedules -and (!$existing -or $RegisterTask -or $ConfigPath)){throw 'Use -UpdateSchedules with an existing installation and its saved settings only'}
$plan=[pscustomobject]@{Destination=$root;PreviousDirectory=$migration.Directory;Version=([IO.File]::ReadAllText((Join-Path $PSScriptRoot VERSION))).Trim()
    UpdateSchedules=[bool]$UpdateSchedules
    Server=$cfg.Fqdn;Backup=$cfg.BackupDirectory;Keep=$cfg.KeepBackups;Start=$cfg.TaskTime;RegisterTask=[bool]$RegisterTask
    PreserveConfig=($existing -and !$ConfigPath);CustomDeclines=@(foreach($rule in $cfg.Filters.PSObject.Properties){if($rule.Value){$rule.Name}})
    NativeExpired=($cfg.NativeDeclineExpired -ne $false);NativeSuperseded=($cfg.NativeDeclineSuperseded -ne $false)
    ProtectApproved=($cfg.ProtectApprovedUpdates -eq $true);FirstDriverCleanup=($cfg.FirstDriverCleanup -ne $false);Mail=$cfg.Mail.Provider}
$plan
if(!$PSCmdlet.ShouldProcess($root,'Install WSUS Maintenance and validate the site with Audit')){return}
$principal=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if(!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Start PowerShell as administrator'}
foreach($module in 'WebAdministration','UpdateServices','ScheduledTasks'){
    if(!(Get-Module -ListAvailable -Name $module)){throw "Missing prerequisite: $module"}
}
$setup=Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Update Services\Server\Setup'
if($setup.SqlDatabaseName -ine 'SUSDB' -or $setup.SqlServerName -notlike '*MICROSOFT##WID*'){throw 'Local WSUS with WID/SUSDB is required'}
$mutex=[Threading.Mutex]::new($false,'Global\WsusMaintenance.Run')
$locked=$false
$previous=@{}
$migratingTasks=@()
$movedSite=$false
$paused=[Collections.Generic.List[string]]::new()
$updatedTasks=[Collections.Generic.List[string]]::new()
$changed=[Collections.Generic.List[string]]::new()
$movedReports=[Collections.Generic.List[string]]::new()
# Only retire exact, unmodified helpers from the previous release.
$legacyHelpers=@{
    'Betrieb.ps1'=@('0FBB8DF1077FEE2390C330B52BA4C7FC5FC79E8A2A3B963EEBB023EE5F6D42E2','720B15F45D03AD423D0A3ABB31163CE58023315D5F68D337E9ACC7ECCA417339','754CFC9E8389408E4F30451251D5B8BCD35181846EA8110CA205626301656B5C','692EEDA3CBB01A9CE2D8EA7909B1B0840729FD3979FA98947813DCBF7580FCA6')
    'Datenbank.ps1'=@('401F381032F134AC0AFDE2D1B7F069EEE05F084707AFDB1B8C75B7638B01C222','03EFDEF21BFD6F642EC3A3D5A7554383C3AC2814AD9086D3844B2E157C8C2680','DAD19264C6E6CCDAE25C1D50C7F5EAB6DB1DA9A44AD933B7067E00ED03B645B3','E7616AF46879118F6DC38335BFC2C34C220374AD95194257DB7E3EEDB6503FE2')
    'Regeln.ps1'=@('7B03451F5D85A475438BB7F4EBE5FFD291740FB8B59208F3CFF5046D24B2766C','EF1682413FA2E2F2C67FE1439CBFD74DE97395B9C40F915ABB88A09B967B6B2B','6079C914E8CEBACDCD8D69D9DF76E5BB8F547CD7AF82FCF1770EF51E4B2AEE1C','77FDB1080623171F8997FDBEE271061E4490175E180741A8559B146D3F7F66F2')
    'Pruefen.ps1'=@('79B472EE9B2F6DFD1C42B88A40856451AF36608321B0AB5CA12A684B3C33EFAA','26A0DAB1E86AB26160D4B3371749BCA63A75729B3E5BA4C76F7FDEDA2303FA1A','6685991D29E159FD04D7A909B8BFCC8668DB4EBFF99A1E203423A7300E0D53EE','44BC0D8E78EA6CD9FFC27FCC789058C42458AA60C0E54A97C4228B26FA869B0B')
}
function Write-AtomicFile([string]$Path,[byte[]]$Bytes){
    $temp=$Path+'.'+[guid]::NewGuid().ToString('N')+'.tmp'
    try{
        [IO.File]::WriteAllBytes($temp,$Bytes)
        if([IO.File]::Exists($Path)){[IO.File]::Replace($temp,$Path,[System.Management.Automation.Language.NullString]::Value)}
        else{[IO.File]::Move($temp,$Path)}
    }finally{if([IO.File]::Exists($temp)){[IO.File]::Delete($temp)}}
}
try{
    try{$locked=$mutex.WaitOne(0)}catch [Threading.AbandonedMutexException]{$locked=$true}
    if(!$locked){throw 'Another maintenance or installation is running'}
    if($migration -or $UpdateSchedules){
        if($migration){
            $current=Find-PreviousSite
            if(!$current -or $current.Directory -ine $migration.Directory){throw 'Previous site changed during setup'}
            if($PSScriptRoot -ieq $migration.Directory -or $PSScriptRoot.StartsWith($migration.Directory+'\',[StringComparison]::OrdinalIgnoreCase)){throw 'Extract the new package outside the existing installation'}
            if(@(Get-ChildItem -LiteralPath $migration.Directory -Force|Where-Object {$_.Attributes -band 1024}).Count){throw 'Unexpected link in previous installation'}
            $migratingTasks=@(Get-MigrationTasks $migration)
        }else{
            $migratingTasks=@(Get-MigrationTasks ([pscustomobject]@{Name='WSUS Maintenance';Directory=$root}) -Refresh)
        }
        if($UpdateSchedules -and !@($migratingTasks|Where-Object NewName -eq 'WSUS Maintenance').Count){throw 'No standard daily task found'}
        if($RegisterTask -and @($migratingTasks|Where-Object NewName -eq 'WSUS Maintenance').Count){throw 'An existing task will migrate automatically. Omit -RegisterTask.'}
        foreach($task in $migratingTasks){
            if($task.Enabled){$null=Disable-ScheduledTask -TaskName $task.Name -TaskPath '\';$paused.Add($task.Name)}
            if((Get-ScheduledTask -TaskName $task.Name -TaskPath '\').State -ne 'Disabled'){throw 'Task became busy during migration'}
        }
        if($migration){
            Set-SiteLayout $migration
            $movedSite=$true
        }
    }
    $logs=Get-PrivateReportDirectory $root
    if(!$existing -and (Test-Path -LiteralPath $configFile)){throw 'Configuration appeared during setup. Retry to preserve it.'}
    foreach($name in @($package)+@('Maintenance.json')){
        $dest=Join-Path $root $name
        if(Test-Path -LiteralPath $dest){
            $f=Get-Item -LiteralPath $dest -Force
            if($f.PSIsContainer -or ($f.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw "Invalid destination: $name"}
        }
        if($name -eq 'Maintenance.json'){
            if($plan.PreserveConfig){
                if([Convert]::ToBase64String([IO.File]::ReadAllBytes($dest)) -cne [Convert]::ToBase64String($configBytes)){throw 'Site settings changed during setup; retry'}
                continue
            }
            $bytes=$configBytes
        }else{$bytes=[IO.File]::ReadAllBytes((Join-Path $PSScriptRoot $name))}
        if([IO.File]::Exists($dest)){$previous[$name]=[IO.File]::ReadAllBytes($dest)}
        Write-AtomicFile $dest $bytes
        $changed.Add($name)
        if([Convert]::ToBase64String([IO.File]::ReadAllBytes($dest)) -cne [Convert]::ToBase64String($bytes)){throw "Verification failed: $name"}
    }
    # Move existing run families together while the shared mutex excludes writers.
    # Audit needs the historical journals to select the correct calendar period.
    foreach($file in Get-ChildItem -LiteralPath $root -Force){
        if($file.Name -notmatch '^(?:history-import-v1\.json|\d{8}-\d{6}-[0-9a-f]{32}\.(?:json|html|pdf|txt|pending))$'){continue}
        if($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw "Invalid report: $($file.Name)"}
        [IO.File]::Move($file.FullName,(Join-Path $logs $file.Name))
        $movedReports.Add($file.Name)
    }
    foreach($name in $legacyHelpers.Keys){
        $dest=Join-Path $root $name
        if(!(Test-Path -LiteralPath $dest)){continue}
        $f=Get-Item -LiteralPath $dest -Force
        if($f.PSIsContainer -or ($f.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
           (Get-FileHash -LiteralPath $dest).Hash -notin $legacyHelpers[$name]){
            Write-Warning "Preserving locally modified legacy helper: $name"
            continue
        }
        $previous[$name]=[IO.File]::ReadAllBytes($dest)
        [IO.File]::Delete($dest)
        $changed.Add($name)
    }
    & (Join-Path $root 'Test-WsusMaintenance.ps1')
    $entry=Join-Path $root 'Invoke-Wsus.ps1'
    & $entry -Mode Audit
    if($RegisterTask){& $entry -Mode InstallTask -Apply -Confirm:$false}
    foreach($task in $migratingTasks){
        $null=Register-ScheduledTask -TaskName $task.NewName -TaskPath '\' -Xml $task.Updated -Force:($task.Name -eq $task.NewName)
        $updatedTasks.Add($task.NewName)
        $check=Get-ScheduledTask -TaskName $task.NewName -TaskPath '\'
        if($UpdateSchedules){
            if($task.NewName -eq 'WSUS Maintenance'){
                if($check.Settings.RestartCount -ne 3 -or $check.Settings.RestartInterval -ne 'PT10M'){throw 'Retry settings did not persist'}
            }elseif($check.Triggers.Repetition.Interval -ne 'PT15M' -or
                [datetimeoffset]::Parse($check.Triggers.StartBoundary) -ne [datetimeoffset]::Parse(([xml]$task.Updated).Task.Triggers.TimeTrigger.StartBoundary)){throw 'Approval schedule did not persist'}
        }
        if($check.Actions.WorkingDirectory -ine $root -or $check.Actions.Arguments -cne ([xml]$task.Updated).Task.Actions.Exec.Arguments -or
           [bool]$check.Settings.Enabled -ne $task.Enabled){throw 'Task readback failed'}
    }
    foreach($task in $migratingTasks){
        if($task.Name -ne $task.NewName){Unregister-ScheduledTask -TaskName $task.Name -TaskPath '\' -Confirm:$false}
    }
}catch{
    foreach($name in $movedReports){
        [IO.File]::Move((Join-Path $logs $name),(Join-Path $root $name))
    }
    foreach($name in $changed){
        $dest=Join-Path $root $name
        if($previous.ContainsKey($name)){Write-AtomicFile $dest $previous[$name]}
        elseif([IO.File]::Exists($dest)){[IO.File]::Delete($dest)}
    }
    if($movedSite){Set-SiteLayout $migration -Restore}
    foreach($task in $migratingTasks){
        if($task.NewName -in $updatedTasks){
            if($task.Name -ne $task.NewName){Unregister-ScheduledTask -TaskPath '\' -TaskName $task.NewName -Confirm:$false}
            $null=Register-ScheduledTask -TaskName $task.Name -TaskPath '\' -Xml $task.Original -Force
        }elseif($task.Name -in $paused){$null=Enable-ScheduledTask -TaskName $task.Name -TaskPath '\'}
    }
    throw
}finally{
    if($locked){$mutex.ReleaseMutex()}
    $mutex.Dispose()
}
