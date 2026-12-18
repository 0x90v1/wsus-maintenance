# Author: Andreas K.
# Shared helpers for filesystem permissions, IIS evidence and report delivery.
function Enter-WsusMaintenanceLock($Mutex,[bool]$Routine){
    $timeout=if($Routine){300000}else{0}
    try{return $Mutex.WaitOne($timeout)}catch [Threading.AbandonedMutexException]{return $true}
}

function Get-RegularDirectory([string]$Path,[switch]$Create) {
    if($Path -notmatch '^[A-Za-z]:\\' -or $Path -match '(^|\\)\.\.?($|\\)'){throw "An absolute local path is required: $Path"}
    $full=[IO.Path]::GetFullPath($Path).TrimEnd('\')
    if($full.Length -le 3 -or $full -ieq $env:ProgramData -or $full.StartsWith(($env:ProgramData.TrimEnd('\')+'\'),[StringComparison]::OrdinalIgnoreCase)){throw "Protected path: $Path"}
    $walk=[IO.Path]::GetPathRoot($full)
    foreach($leaf in $full.Substring($walk.Length).Split('\')){
        if(!$leaf -or $leaf -ne $leaf.TrimEnd([char[]]' .') -or $leaf.Contains(':') -or $leaf -match '~\d'){throw 'Invalid path'}
        $walk=Join-Path $walk $leaf
        if(Test-Path -LiteralPath $walk){
            $item=Get-Item -Force -LiteralPath $walk
            if(!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw "Not a regular directory: $walk"}
        }elseif($Create){$null=[IO.Directory]::CreateDirectory($walk)}
    }
    $full
}

function Get-LocalAdministratorSid {
    # Account names can be localized or renamed. Resolve RID 500 in the local SAM.
    $admin=@(Get-CimInstance Win32_UserAccount -Filter "LocalAccount=TRUE AND SID LIKE '%-500'" |
        Where-Object { $_.Domain -ieq $env:COMPUTERNAME -and $_.SID -match '^S-1-5-21-\d+-\d+-\d+-500$' })
    if($admin.Count -eq 1){$admin[0].SID}
}

function Get-PrivateReportDirectory([string]$Path){
    $target=Get-RegularDirectory $Path
    $install=Join-Path $env:ProgramFiles 'WSUS Maintenance'
    if($target -ine $install){throw "Expected maintenance directory: $install"}
    # Check the installation root before creating a private directory for reports.
    $logs=Get-RegularDirectory (Join-Path $target 'Logs')
    $directories=@($target,$logs)
    $adminSid=[Security.Principal.SecurityIdentifier]'S-1-5-32-544'
    $systemSid=[Security.Principal.SecurityIdentifier]'S-1-5-18'
    $trustedWriters=@($adminSid.Value,$systemSid.Value)+@(Get-LocalAdministratorSid)
    foreach($dir in $directories){
        if(![IO.Directory]::Exists($dir)){
            $acl=[Security.AccessControl.DirectorySecurity]::new()
            $acl.SetAccessRuleProtection($true,$false)
            $acl.SetOwner($adminSid)
            foreach($sid in $adminSid,$systemSid){
                $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid,'FullControl','ContainerInherit,ObjectInherit','None','Allow'))
            }
            [IO.DirectoryInfo]::new($dir).Create($acl)
        }
        $current=Get-Acl -LiteralPath $dir
        if($current.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $adminSid.Value,$systemSid.Value){throw "Untrusted report directory owner: $dir"}
        $mask=[int]([Security.AccessControl.FileSystemRights]'Write,Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership')
        foreach($rule in $current.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])){
            if($rule.AccessControlType -eq 'Allow' -and ([int]$rule.FileSystemRights -band $mask) -and $rule.IdentityReference.Value -notin $trustedWriters){throw "Unexpected writer in report directory: $dir"}
        }
    }
    return $logs
}
function Get-IisSite {
    $sites=@(Get-Website|Where-Object {($_.bindings.Collection|Where-Object {$_.protocol -eq 'https' -and ($_.bindingInformation -split ':')[-2] -eq [string]$cfg.TlsPort})})
    if($sites.Count -ne 1){throw 'The TLS port must identify exactly one WSUS site in IIS'}
    $sites[0]
}

function Read-WsusReportingPosts($Files,[datetime]$FromUTC,[datetime]$UntilUTC){
    foreach($file in $Files){
        if($file.Attributes -band [IO.FileAttributes]::ReparsePoint){throw "Log file is a link: $($file.Name)"}
        $stream=[IO.FileStream]::new($file.FullName,'Open','Read',([IO.FileShare]'ReadWrite,Delete'))
        $reader=[IO.StreamReader]::new($stream)
        $index=@{};$lineNumber=0
        try{
            while($null -ne ($line=$reader.ReadLine())){
                $lineNumber++
                if($line.StartsWith('#Fields: ')){
                    $fields=$line.Substring(9) -split '\s+';$index=@{}
                    for($i=0;$i -lt $fields.Count;$i++){$index[$fields[$i]]=$i}
                    foreach($key in 'date','time','c-ip','cs-method','cs-uri-stem','sc-status','sc-substatus','sc-win32-status','cs(User-Agent)'){
                        if(!$index.ContainsKey($key)){throw "Missing W3C field $key in $($file.Name)"}
                    }
                    continue
                }
                if(!$line -or $line.StartsWith('#')){continue}
                if(!$index.Count){throw "Missing W3C header in $($file.Name)"}
                if($line.IndexOf('/ReportingWebService/ReportingWebService.asmx',[StringComparison]::OrdinalIgnoreCase) -lt 0){continue}
                $v=$line.Split(' ')
                if($v.Count -ne $fields.Count){throw "Invalid W3C row $($file.Name):$lineNumber"}
                if($v[$index['cs-method']] -ne 'POST' -or $v[$index['cs-uri-stem']].TrimEnd('/') -ine '/ReportingWebService/ReportingWebService.asmx'){continue}
                $utc=[datetime]::ParseExact($v[$index.date]+' '+$v[$index.time],'yyyy-MM-dd HH:mm:ss',[cultureinfo]::InvariantCulture,([Globalization.DateTimeStyles]'AssumeUniversal,AdjustToUniversal'))
                if($utc -lt $FromUTC -or $utc -gt $UntilUTC){continue}
                [pscustomobject]@{UTC=$utc;IP=$v[$index['c-ip']];Agent=$v[$index['cs(User-Agent)']];Status=$v[$index['sc-status']];Sub=$v[$index['sc-substatus']];Win32=$v[$index['sc-win32-status']];File=$file.Name;Line=$lineNumber}
            }
        }finally{$reader.Dispose()}
    }
}

function Read-WsusCookieFaults([string]$Directory, [datetime]$FromUTC, [datetime]$UntilUTC) {
    # IIS records completion to the second. WSUS logs the SOAP fault just before it.
    foreach($name in 'SoftwareDistribution.log.old','SoftwareDistribution.log'){
        $path=Join-Path $Directory $name
        if(!(Test-Path -LiteralPath $path -PathType Leaf)){continue}
        $file=Get-Item -LiteralPath $path -Force
        if($file.Attributes -band [IO.FileAttributes]::ReparsePoint){throw "Service log is a link: $name"}
        if($file.LastWriteTimeUtc -lt $FromUTC.AddSeconds(-1)){continue}
        $stream=[IO.FileStream]::new($path,'Open','Read',([IO.FileShare]'ReadWrite,Delete'))
        $reader=[IO.StreamReader]::new($stream)
        try{
            $lineNumber=0
            while($null -ne ($line=$reader.ReadLine())){
                $lineNumber++
                if($line.IndexOf('/ReportingWebService/ReportingWebService.asmx',[StringComparison]::OrdinalIgnoreCase) -lt 0){continue}
                if($line -notmatch '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\.\d+ UTC\s+Warning\s+.*SoapUtilities\.CreateException\s+.*ErrorCode=CookieExpired,.*Client=([a-f0-9-]{36})\s*$'){continue}
                $utc=[datetime]::ParseExact($Matches[1],'yyyy-MM-dd HH:mm:ss',[cultureinfo]::InvariantCulture,([Globalization.DateTimeStyles]'AssumeUniversal,AdjustToUniversal'))
                if($utc -ge $FromUTC.AddSeconds(-1) -and $utc -le $UntilUTC){
                    $clientId=$Matches[2]
                    $key=if($line -match '^(\S+ \S+) UTC\s+Warning\s+(\S+)\s+SoapUtilities\.CreateException\s'){$Matches[1]+'|'+$Matches[2]}
                    [pscustomobject]@{UTC=$utc;ClientId=$clientId;Source="$name"+":$lineNumber";FaultKey=$key}
                }
            }
        }finally{$reader.Dispose()}
    }
}

function Resolve-WsusReportingRetries($Posts,$ByIp,$Faults) {
    # Require adjacent requests from the same agent and IP, an unambiguous WSUS
    # identity and a single matching service fault. Never reuse a fault or retry.
    $pending=@{}
    $used=@{}
    foreach($post in $Posts){
        $ip=$post.IP
        $previous=$pending[$ip]
        $pending.Remove($ip)
        if($post.Agent -like 'Windows-Update-Agent/*' -and $post.Status -eq '500' -and $post.Sub -eq '0' -and $post.Win32 -eq '0'){
            $pending[$ip]=$post
            continue
        }
        if(!$previous -or $post.Status -ne '200' -or $post.Sub -ne '0' -or $post.Win32 -ne '0'){continue}
        if($post.File -ne $previous.File -or $post.Line -le $previous.Line -or $post.Agent -cne $previous.Agent){continue}
        $delay=($post.UTC-$previous.UTC).TotalSeconds
        if($delay -lt 0 -or $delay -gt 5 -or @($ByIp[$ip]).Count -ne 1 -or !$ByIp[$ip]){continue}
        $client=$ByIp[$ip][0]
        $candidates=@($Faults | Where-Object {
            $_.ClientId -eq [string]$client.Id -and $_.UTC -ge $previous.UTC.AddSeconds(-1) -and $_.UTC -le $previous.UTC
        })
        if($candidates.Count -ne 1 -or $used[$candidates[0].Source]){continue}
        $used[$candidates[0].Source]=$true
        [pscustomobject]@{
            IP=$ip;Client=$client.FullDomainName;Reason='CookieExpired'
            FailedSource="$($previous.File):$($previous.Line)";FaultSource=$candidates[0].Source
            RetrySource="$($post.File):$($post.Line)";RetrySeconds=$delay;FaultKey=$candidates[0].FaultKey
        }
    }
}


function Get-WsusRetryEvidence($Server) {
    # Only send the service timestamp and process to monitoring. No client identifiers.
    $until=[datetime]::UtcNow
    $from=$until.AddMinutes(-40)
    $setup=Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Update Services\Server\Setup'
    $faults=@(Read-WsusCookieFaults (Get-RegularDirectory (Join-Path $setup.TargetDir 'LogFiles')) $from $until)
    if(!$faults.Count){return}
    Import-Module WebAdministration
    $site=Get-IisSite
    $dir=Get-RegularDirectory (Join-Path ([Environment]::ExpandEnvironmentVariables($site.logFile.directory)) ('W3SVC'+$site.Id))
    $files=@(Get-ChildItem -LiteralPath $dir -File -Filter '*.log' | Where-Object LastWriteTimeUtc -ge $from | Sort-Object LastWriteTimeUtc)
    $posts=@(Read-WsusReportingPosts $files $from $until)
    $byIp=@{}
    foreach($client in $Server.GetComputerTargets()){
        $ip=[string]$client.IPAddress
        if($ip){$byIp[$ip]=@($byIp[$ip]|Where-Object {$_})+@($client)}
    }
    foreach($retry in Resolve-WsusReportingRetries $posts $byIp $faults){
        if($retry.FaultKey){$retry.FaultKey}
    }
}

function Get-WsusReportingHealth {
    $now=[datetime]::UtcNow
    $from=$now.AddHours(-[double]$cfg.ClientContactHours)
    $stale=$now.AddHours(-[double]$cfg.ClientReportMaxAgeHours)
    $clients=@($wsus.GetComputerTargets())
    $byIp=@{};$recent=@{}
    foreach($client in $clients){
        $ip=[string]$client.IPAddress
        if($ip){$byIp[$ip]=@($byIp[$ip]|Where-Object {$_})+@($client)}
        # An address can be reused. Only a WSUS sync proves recent contact for a stale client.
        if($client.LastSyncTime.ToUniversalTime() -ge $from){$recent[[string]$client.Id]=$true}
    }
    try{
        $site=Get-IisSite
        Add-Type -Path "$env:windir\System32\inetsrv\Microsoft.Web.Administration.dll"
        $manager=[Microsoft.Web.Administration.ServerManager]::new()
        $iis=$manager.Sites[$site.Name]
        $config=$manager.GetWebConfiguration($site.Name,'/ReportingWebService')
        $modules=@($config.GetSection('system.webServer/modules').GetCollection()|ForEach-Object {$_['name']})
        $http=$config.GetSection('system.webServer/httpLogging')
        $dir=Get-RegularDirectory (Join-Path ([Environment]::ExpandEnvironmentVariables($iis.LogFile.Directory)) ('W3SVC'+$iis.Id))
        $enabled=$iis.LogFile.Enabled -and 'HttpLoggingModule' -in $modules -and !$http['dontLog'] -and [int]$http['selectiveLogging'] -eq 0 -and [string]$iis.LogFile.LogFormat -eq 'W3c' -and ([int]$iis.LogFile.LogTargetW3C -band 1) -and [int]$manager.GetApplicationHostConfiguration().GetSection('system.applicationHost/log')['centralLogFileMode'] -eq 0
        $files=@(if([IO.Directory]::Exists($dir)){Get-ChildItem -LiteralPath $dir -File -Filter '*.log'|Where-Object LastWriteTimeUtc -ge $from|Sort-Object LastWriteTimeUtc -Descending})
        [pscustomobject]@{Check='IISAccessLogging';State=if($enabled -and $files.Count){'OK'}else{'Warning'};Enabled=[bool]$enabled;Module=('HttpLoggingModule' -in $modules);Directory=$dir;LatestFile=if($files.Count){$files[0].Name};LatestWriteUTC=if($files.Count){$files[0].LastWriteTimeUtc.ToString('o')}}
        $groups=@{};$other=0;$success=0;$failed=0
        $posts=@(Read-WsusReportingPosts $files $from $now)
        foreach($post in $posts){
            if($post.Agent -like 'Windows-Update-Agent/*'){
                $ip=$post.IP
                if(!$groups.ContainsKey($ip)){
                    $names=@($byIp[$ip]|Where-Object {$_}|ForEach-Object FullDomainName)
                    $groups[$ip]=[ordered]@{IP=$ip;Clients=$names;Successful=0;Failed=0;LatestUTC=$null;LatestSource=$null;MatchedUTC=$null;ReportUTC=$null;DeltaSeconds=$null;LastError=$null}
                }
                $group=$groups[$ip]
                if(!$group.LatestUTC -or $post.UTC -gt [datetimeoffset]::Parse($group.LatestUTC).UtcDateTime){$group.LatestUTC=$post.UTC.ToString('o');$group.LatestSource="$($post.File):$($post.Line)"}
                if($post.Status -eq '200' -and $post.Sub -eq '0' -and $post.Win32 -eq '0'){
                    $group.Successful++;$success++
                    if($group.Clients.Count -eq 1){
                        $c=$byIp[$ip][0]
                        if($c.LastReportedStatusTime.Year -gt 1){
                            $report=$c.LastReportedStatusTime.ToUniversalTime()
                            $group.ReportUTC=$report.ToString('o')
                            $delta=($report-$post.UTC).TotalSeconds
                            if([math]::Abs($delta) -le $cfg.ReportCorrelationSeconds -and ($null -eq $group.DeltaSeconds -or [math]::Abs($delta) -lt [math]::Abs($group.DeltaSeconds))){
                                $group.MatchedUTC=$post.UTC.ToString('o');$group.DeltaSeconds=[math]::Round($delta,3);$group.MatchedSource="$($post.File):$($post.Line)"
                            }
                        }
                    }
                }else{
                    $group.Failed++
                    $failed++
                    if(!$group.LastErrorUTC -or $post.UTC -ge [datetimeoffset]::Parse($group.LastErrorUTC).UtcDateTime){
                        $group.LastErrorUTC=$post.UTC.ToString('o')
                        $group.LastError="$($post.Status)/$($post.Sub)/$($post.Win32) $($post.File):$($post.Line)"
                    }
                }
            }else{$other++}
        }
        $retries=@()
        $evidenceError=$null
        if($failed){
            try{
                $setup=Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Update Services\Server\Setup'
                $serviceLogs=Get-RegularDirectory (Join-Path $setup.TargetDir 'LogFiles')
                $faults=@(Read-WsusCookieFaults $serviceLogs $from $now)
                $retries=@(Resolve-WsusReportingRetries $posts $byIp $faults)
            }catch{
                # Missing evidence must never clear an IIS failure.
                $evidenceError=$_.Exception.Message
            }
        }
        $unresolved=$failed-$retries.Count
        $rows=@(foreach($ip in $groups.Keys|Sort-Object){[pscustomobject]$groups[$ip]})
        [pscustomobject]@{
            Check='ReportingWebService'
            State=if(!$success -or $unresolved){'Warning'}else{'OK'}
            FromUTC=$from.ToString('o');UntilUTC=$now.ToString('o')
            Successful=$success;Failed=$failed;Recovered=$retries.Count;Unresolved=$unresolved
            Retries=$retries;EvidenceError=$evidenceError;OtherAgentPosts=$other
            CorrelationSeconds=$cfg.ReportCorrelationSeconds
            UniqueMatches=@($rows|Where-Object MatchedUTC).Count
            AmbiguousIPs=@($rows|Where-Object {$_.Clients.Count -gt 1}|ForEach-Object IP)
            ByIP=$rows
        }
    }catch{[pscustomobject]@{Check='IISReportingEvidence';State='Warning';Error=$_.Exception.Message}}finally{if($manager){$manager.Dispose()}}
    $late=@(foreach($c in $clients|Sort-Object FullDomainName){
        if($recent.ContainsKey([string]$c.Id) -and $c.LastReportedStatusTime.ToUniversalTime() -lt $stale){
            [pscustomobject]@{Client=$c.FullDomainName;LastSyncResult=[string]$c.LastSyncResult;LastSyncUTC=$c.LastSyncTime.ToUniversalTime().ToString('o');LastReportUTC=$(if($c.LastReportedStatusTime.Year -gt 1){$c.LastReportedStatusTime.ToUniversalTime().ToString('o')}else{$null})}
        }
    })
    [pscustomobject]@{Check='RecentClientsWithStaleReport';State=if($late.Count){'Warning'}else{'OK'};Clients=$clients.Count;Recent=$recent.Count;ContactHours=$cfg.ClientContactHours;MaxReportAgeHours=$cfg.ClientReportMaxAgeHours;Count=$late.Count;Details=$late}
}

function Remove-OldIisLogs {
    $site=Get-IisSite
    $dir=Get-RegularDirectory (Join-Path ([Environment]::ExpandEnvironmentVariables($site.logFile.directory)) ("W3SVC"+$site.id))
    if(!(Test-Path -LiteralPath $dir)){return "Log directory missing: $dir"}
    $files=@(Get-ChildItem -LiteralPath $dir -File -Filter '*.log'|Where-Object {
        $_.Extension -ieq '.log' -and !$_.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint) -and $_.LastWriteTimeUtc -lt [datetime]::UtcNow.AddDays(-$cfg.IisLogDays)
    })
    foreach($f in $files){if($write){Remove-Item -LiteralPath $f.FullName}}
    [pscustomobject]@{Site=$site.Name;Directory=$dir;Files=$files.Count;Bytes=($files|Measure-Object Length -Sum).Sum}
}

$poolSettings=@{
    Memory='recycling.periodicRestart.privateMemory'; IdleTimeout='processModel.idleTimeout'
    LimitInterval='cpu.resetInterval'; QueueLength='queueLength'; AutoStart='autoStart'
    PingEnabled='processModel.pingingEnabled'; RegularTimeInterval='recycling.periodicRestart.time'
    LoadBalancerCapabilities='failure.loadBalancerCapabilities'; RapidFailProtection='failure.rapidFailProtection'
    FailureInterval='failure.rapidFailProtectionInterval'; MaximumFailures='failure.rapidFailProtectionMaxCrashes'
}
function Get-IisSetting([string]$Name,[string]$Value,[switch]$Set) {
    $pool='IIS:\AppPools\WsusPool'
    if($poolSettings.ContainsKey($Name)){
        $path=$poolSettings[$Name]
        if($Set -and $write){Set-ItemProperty -LiteralPath $pool -Name $path -Value $Value}
        $obj=Get-Item -LiteralPath $pool
        foreach($part in $path.Split('.')){$obj=$obj.$part}
        return [string]$obj
    }
    if($Name -eq 'StrongCrypto'){
        foreach($key in 'HKLM:\SOFTWARE\Microsoft\.NETFramework\v4.0.30319','HKLM:\SOFTWARE\WOW6432Node\Microsoft\.NETFramework\v4.0.30319'){
            if($Set -and $write){if($Value -notin '0','1'){throw 'StrongCrypto accepts 0 or 1'};New-ItemProperty -LiteralPath $key -Name SchUseStrongCrypto -PropertyType DWord -Value ([int]$Value) -Force|Out-Null}
            [pscustomobject]@{Path=$key;Value=(Get-ItemProperty -LiteralPath $key -ErrorAction Stop).SchUseStrongCrypto}
        }
        return
    }
    if($Name -eq 'MaxSimultaneousFileDownloads'){
        $settings=$wsus.GetConfiguration()
        if($Set -and $write){
            if([int]$Value -lt 1){throw 'The download limit must be positive'}
            $settings.MaxSimultaneousFileDownloads=[int]$Value
            $settings.Save()
        }
        return $wsus.GetConfiguration().MaxSimultaneousFileDownloads
    }
    $site=(Get-IisSite).Name
    $attr=switch($Name){'ExecutionTimeout'{'executionTimeout'} 'MaxRequestLength'{'maxRequestLength'} 'MaxInstalledPrerequisites'{'value'} 'MaxCachedUpdates'{'value'} default{throw "Unknown setting $Name"}}
    $section=if($attr -eq 'value'){"appSettings/add[@key='$($Name.Substring(0,1).ToLowerInvariant()+$Name.Substring(1))']"}else{'system.web/httpRuntime'}
    $location=if($attr -eq 'value'){"$site/ClientWebService"}else{$site}
    $argsIis=@{PSPath='MACHINE/WEBROOT/APPHOST';Location=$location;Filter=$section;Name=$attr}
    if($Set -and $write){Set-WebConfigurationProperty @argsIis -Value $Value}
    (Get-WebConfigurationProperty @argsIis).Value
}

function Set-WsusMime([string]$Ext,[string]$Mime,[string]$Action){
    if($Ext -notmatch '^\.[a-zA-Z0-9]{1,12}$'){throw 'Invalid file extension'}
    $site=(Get-IisSite).Name
    $argsIis=@{PSPath='MACHINE/WEBROOT/APPHOST';Location="$site/Content"}
    $path="system.webServer/staticContent/mimeMap[@fileExtension='$Ext']"
    $old=Get-WebConfiguration @argsIis -Filter $path
    if($write){
        if($Action -eq 'Remove'){if($old){Clear-WebConfiguration @argsIis -Filter $path}}
        else{
            if($Action -eq 'Reset'){$Mime='application/vnd.ms-cab-compressed';if($Ext -ne '.esd'){throw 'Reset is only available for .esd'}}
            if($Mime -notmatch '^[a-zA-Z0-9.+-]+/[a-zA-Z0-9.+-]+$'){throw 'Invalid MIME type'}
            if($old){Set-WebConfigurationProperty @argsIis -Filter $path -Name mimeType -Value $Mime}
            else{Add-WebConfigurationProperty @argsIis -Filter 'system.webServer/staticContent' -Name '.' -Value @{fileExtension=$Ext;mimeType=$Mime}}
        }
    }
    [pscustomobject]@{Extension=$Ext;Previous=$old.mimeType;Action=$Action;Desired=$Mime}
}

function Get-WsusAccessMask([byte[]]$AclBytes,[string]$Sid){
    if(!('WsusMaintenance.WsusAcl' -as [type])){
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.ComponentModel;
namespace WsusMaintenance {
 public static class WsusAcl {
  [StructLayout(LayoutKind.Sequential)] struct Trustee {
   public IntPtr multiple; public int operation, form, kind; public IntPtr sid;
  }
  [DllImport("advapi32.dll", EntryPoint="GetEffectiveRightsFromAclW")]
  static extern uint Rights(byte[] acl, ref Trustee trustee, out uint mask);
  public static uint Get(byte[] acl, byte[] sid) {
   var pin=GCHandle.Alloc(sid,GCHandleType.Pinned);
   try { var t=new Trustee {sid=pin.AddrOfPinnedObject()}; uint mask;
    uint rc=Rights(acl,ref t,out mask); if(rc!=0)throw new Win32Exception((int)rc);
    return mask;
   } finally {pin.Free();}
  }
 }
}
'@
    }
    $identity=[Security.Principal.SecurityIdentifier]$Sid
    $bytes=New-Object byte[] $identity.BinaryLength
    $identity.GetBinaryForm($bytes,0)
    [WsusMaintenance.WsusAcl]::Get($AclBytes,$bytes)
}
function Test-WsusAccess([string]$Path,[string]$Account,[string]$Permission,[string]$ShareDescriptor){
    $row=[ordered]@{Path=$Path;Account=$Account;Required=$Permission;Layer='NTFS';State='Unknown';Mask=$null;Reason=$null}
    try{
        $sid=if($Account -like 'S-1-*'){$Account}else{([Security.Principal.NTAccount]$Account).Translate([Security.Principal.SecurityIdentifier]).Value}
        if($ShareDescriptor){
            $row.Layer='SMB'
            $sd=[Security.AccessControl.RawSecurityDescriptor]::new($ShareDescriptor)
        }else{
            $acl=Get-Acl -LiteralPath $Path -ErrorAction Stop
            $sd=[Security.AccessControl.RawSecurityDescriptor]::new($acl.GetSecurityDescriptorBinaryForm(),0)
        }
        if($null -eq $sd.DiscretionaryAcl){$mask=0x1f01ff}else{
            $dacl=$sd.DiscretionaryAcl
            $raw=New-Object byte[] $dacl.BinaryLength
            $dacl.GetBinaryForm($raw,0)
            $mask=Get-WsusAccessMask $raw $sid
        }
        $needed=[int]([Security.AccessControl.FileSystemRights]$Permission)
        $row.Mask=('0x{0:X}' -f $mask)
        $row.State=if(($mask -band $needed) -eq $needed){'OK'}else{'Warning'}
    }catch{$row.Reason=$_.Exception.GetBaseException().Message}
    [pscustomobject]$row
}
function Get-WsusFolderPermissions($Content,$Pool,$SiteName){
    if($Content.StartsWith('\\')){
        [pscustomobject]@{Path=$Content;Layer='UNC';State='Unknown';Reason='Check NTFS and share groups on the file server'}
        return
    }
    $root=[IO.Path]::GetPathRoot($Content)
    $packages=Join-Path (Split-Path $Content) 'UpdateServicesPackages'
    $rootChecks=@(foreach($sid in 'S-1-5-20','S-1-5-32-545'){Test-WsusAccess $root $sid Read})
    [pscustomobject]@{Path=$root;Layer='NTFS';Required='Read (Network Service or Users)';State=if('OK' -in $rootChecks.State){'OK'}elseif('Unknown' -in $rootChecks.State){'Unknown'}else{'Warning'};Alternatives=$rootChecks}
    $poolAccount=switch([string]$Pool.processModel.identityType){
        'NetworkService' {'S-1-5-20'} 'LocalSystem' {'S-1-5-18'} 'LocalService' {'S-1-5-19'}
        'ApplicationPoolIdentity' {'IIS APPPOOL\'+$Pool.Name} default {[string]$Pool.processModel.userName}
    }
    foreach($path in $Content,$packages){
        foreach($account in 'S-1-5-20','S-1-5-32-544',"$env:COMPUTERNAME\WSUS Administrators"){
            Test-WsusAccess $path $account FullControl
        }
    }
    Test-WsusAccess $Content $poolAccount ReadAndExecute
    $location=$SiteName+'/Content'
    $filter='system.webServer/security/authentication/anonymousAuthentication'
    if((Get-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Location $location -Filter $filter -Name enabled).Value){
        $user=(Get-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Location $location -Filter $filter -Name userName).Value
        if($user -and $user -ne $poolAccount){Test-WsusAccess $Content $user ReadAndExecute}
    }
    foreach($share in Get-SmbShare -ErrorAction Stop|Where-Object {!$_.Special -and $_.Path -and ($Content.TrimEnd('\') -ieq $_.Path.TrimEnd('\') -or $Content.StartsWith($_.Path.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase) -or $packages -ieq $_.Path.TrimEnd('\'))}){
        foreach($account in 'S-1-5-20','S-1-5-32-544',"$env:COMPUTERNAME\WSUS Administrators"){
            if([string]::IsNullOrEmpty($share.SecurityDescriptor)){
                [pscustomobject]@{Path=$share.Name;Layer='SMB';Account=$account;State='Unknown';Reason='Cannot read the share DACL'}
            }else{Test-WsusAccess ('\\'+$env:COMPUTERNAME+'\'+$share.Name) $account FullControl $share.SecurityDescriptor}
        }
    }
}
function Get-Health {
    $site=Get-IisSite
    $binding=@($site.Bindings.Collection |Where-Object {$_.protocol -eq 'https' -and ($_.bindingInformation -split ':')[-2] -eq [string]$cfg.TlsPort})[0]
    $cert=$null
    if($binding.certificateHash){
        $thumb=if($binding.certificateHash -is [byte[]]){[BitConverter]::ToString($binding.certificateHash).Replace('-','')}else{[string]$binding.certificateHash}
        $cert=Get-Item -LiteralPath ("Cert:\LocalMachine\"+$binding.certificateStoreName+'\'+$thumb) -ErrorAction SilentlyContinue
    }
    $flags=$cfg.Notifications
    foreach($name in 'UpcomingLicenceCertificateExpiry','WAMUpdateCheck','NewSQLCMDVersionAvailable'){
        if($flags.$name){[pscustomobject]@{Check=$name;State='NotApplicable';Actual='Standalone package using ADO.NET'}}
    }
    function Check($Name,$Actual,$Expected,$Ok){
        if($flags.$Name){[pscustomobject]@{Check=$Name;Actual=$Actual;Expected=$Expected;State=if($null -eq $Ok){'Info'}elseif($Ok){'OK'}else{'Warning'}}}
    }
    Check SSLEnabled $binding.protocol 'https' ($binding.protocol -eq 'https')
    Check SSLExpiryWarning $cert.NotAfter 'more than 30 days' ($cert -and $cert.NotAfter -gt (Get-Date).AddDays(30))
    $pool=Get-Item 'IIS:\AppPools\WsusPool'
    $recommend=@{QueueLength=@('QueueLength',25000);PingEnabled=@('PingEnabled',$false);AutoStart=@('WsusPoolAutostart',$true);IdleTimeout=@('IdleTimeout','00:00:00');RegularTimeInterval=@('RegularTimeInterval','00:00:00');LimitInterval=@('LimitInterval','00:15:00');LoadBalancerCapabilities=@('LoadBalancerCapabilities','TcpLevel')}
    foreach($k in $recommend.Keys){
        $v=Get-IisSetting $k
        Check $recommend[$k][0] $v $recommend[$k][1] ($v -eq [string]$recommend[$k][1])
    }
    $mem=Get-IisSetting Memory
    Check ApplicationPoolMemory $mem '0 or at least 4194304 KB' ($null -ne $mem -and ([long]$mem -eq 0 -or [long]$mem -ge 4194304))
    $failSpan=Get-IisSetting FailureInterval
    $failCount=Get-IisSetting MaximumFailures
    Check FailureInterval $failSpan 'at least 30 minutes' ([timespan]::Parse($failSpan).TotalMinutes -ge 30)
    Check MaximumFailures $failCount 'at least 60' ([int]$failCount -ge 60)
    $limits=@{MaxCachedUpdates=30000;MaxInstalledPrerequisites=800;MaxRequestLength=204800;ExecutionTimeout=7200}
    foreach($k in $limits.Keys){
        $v=Get-IisSetting $k
        $number=0L
        if($null -ne $v -and ![long]::TryParse([string]$v,[ref]$number) -and $k -eq 'ExecutionTimeout'){
            $number=([timespan]::Parse([string]$v)).TotalSeconds
        }
        Check $k $v "at least $($limits[$k])" ($number -ge $limits[$k])
    }
    Check WsusPoolIdentity ([string]$pool.processModel.identityType) 'IIS application pool identity' $null
    foreach($r in Get-IisSetting StrongCrypto){Check SchUseStrongCrypto $r.Value "$($r.Path) = 1" ($r.Value -eq 1)}
    Check vCPUWarning ([Environment]::ProcessorCount) 'at least 2' ([Environment]::ProcessorCount -ge 2)
    Check WIDServiceNotRunning ([string](Get-Service 'MSSQL$MICROSOFT##WID').Status) 'Running' ((Get-Service 'MSSQL$MICROSOFT##WID').Status -eq 'Running')
    $db=Invoke-Db "SELECT recovery_model_desc AS Recovery,SUSER_SNAME(owner_sid) AS DbOwner FROM sys.databases WHERE database_id=DB_ID()" -Rows
    Check CheckSimpleRecoveryModel $db.Recovery SIMPLE ($db.Recovery -eq 'SIMPLE')
    Check DBOErrorDBMaintenance $db.DbOwner 'Resolvable SUSDB owner' ([bool]$db.DbOwner)
    $det=(Invoke-Db ("SELECT COUNT(DISTINCT u.UpdateID) AS N"+$detectoidFrom) -Rows).N
    Check EnableDetectoidCleanup $det "< $($cfg.DetectoidAlert)" ($det -lt $cfg.DetectoidAlert)
    if($flags.EnableCleanOrphanedData -and !$cfg.CleanOrphans){
        $n=(Invoke-Db "SELECT COUNT_BIG(*) AS N FROM (SELECT TOP (10000000) p.RevisionID FROM dbo.tbPrerequisiteDependency p WHERE $orphanWhere) s" -Rows).N
        Check EnableCleanOrphanedData $n '< 10000000' ($n -lt 10000000)
    }
    foreach($ext in '.wim','.msu'){
        $mime=Get-WebConfiguration -PSPath 'MACHINE/WEBROOT/APPHOST' -Location "$($site.Name)/Content" -Filter "system.webServer/staticContent/mimeMap[@fileExtension='$ext']"
        Check $(if($ext -eq '.wim'){'MissingWimMimetype'}else{'MissingMsuMimetype'}) $mime.mimeType 'MIME type configured' ([bool]$mime.mimeType)
    }
    $base=@{PSPath='MACHINE/WEBROOT/APPHOST';Name='enabled'}
    foreach($kind in 'anonymousAuthentication','windowsAuthentication'){
        $v=(Get-WebConfigurationProperty @base -Location "$($site.Name)/Content" -Filter "system.webServer/security/authentication/$kind").Value
        Check IISWsusContentAuthentication $v $kind $null
    }
    try{
        $vdirs=@(Get-WebVirtualDirectory -Site $site.Name -ErrorAction Stop | Where-Object Path -eq '/Selfupdate')
        $apps=@(Get-WebApplication -Site $site.Name -ErrorAction Stop | Where-Object Path -eq '/Selfupdate')
        $physical=Join-Path ([Environment]::ExpandEnvironmentVariables($site.physicalPath)) 'Selfupdate'
        $os=Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        if(!$vdirs.Count -and !$apps.Count -and !(Test-Path -LiteralPath $physical -ErrorAction Stop) -and
            $os.ProductName -like 'Windows Server 2025*' -and $os.CurrentBuild -eq '26100' -and [int]$os.UBR -ge 6584){
            $clients=@($wsus.GetComputerTargets())
            $legacy=@($clients|Where-Object {!$_.OSDescription -or $_.OSDescription -match '2012|Unknown|Unbekannt' -or [string]$_.OSInfo.Version -match '^6\.[23](\.|$)'})
            Check SelfUpdateDirectoryHardening ([ordered]@{Published=$false;Clients=$clients.Count;LegacyOrUnknown=@($legacy.FullDomainName|Where-Object {$_});Reference='KB5067349'}) 'No registered legacy clients require SelfUpdate' (!$legacy.Count)
        }else{
            $dirBrowsing=(Get-WebConfigurationProperty @base -Location "$($site.Name)/Selfupdate" -Filter 'system.webServer/directoryBrowse' -ErrorAction Stop).Value
            Check SelfUpdateDirectoryHardening $dirBrowsing 'SelfUpdate is present and directory browsing is disabled' (($vdirs.Count -or $apps.Count -or (Test-Path -LiteralPath $physical)) -and $null -ne $dirBrowsing -and !$dirBrowsing)
        }
    }catch{
        Check SelfUpdateDirectoryHardening $_.Exception.Message 'SelfUpdate configuration is readable and directory browsing is disabled' $false
    }
    $vdir=Get-WebVirtualDirectory -Site $site.Name -Name Content
    $content=[Environment]::ExpandEnvironmentVariables([string]$vdir.physicalPath)
    $setup=Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Update Services\Server\Setup'
    Check ContentDirectoriesMatch $content $setup.ContentDir ($content.TrimEnd('\') -in @($setup.ContentDir.TrimEnd('\'),(Join-Path $setup.ContentDir 'WsusContent')))
    if($flags.FolderPermissionChecks){
        try{$checks=@(Get-WsusFolderPermissions $content $pool $site.Name)
            Check FolderPermissionChecks $checks 'Permissions on the root, WSUS directories and existing local shares' (!@($checks|Where-Object State -ne 'OK').Count)
        }catch{Check FolderPermissionChecks $_.Exception.Message 'Permission checks can run' $false}
    }
    Check IISConfiguration $site.State 'Started' ($site.State -eq 'Started')
    Check PruneIISLogs $cfg.IisLogDays 'Retention in days' $null
    $policy=Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' -ErrorAction SilentlyContinue
    $au=Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' -ErrorAction SilentlyContinue
    if($au.UseWUServer -eq 1){Check WindowsUpdateConfigurationError $policy.WUServer 'Valid WSUS URL' ($policy.WUServer -match '^https?://[^/]+')}
    $user=[Security.Principal.WindowsIdentity]::GetCurrent()
    $planned=Get-TaskExact $taskName
    if($planned){
        $expected=[string]$planned.Principal.UserId
        $resolved=if($expected -match '^S-1-'){$expected}else{([Security.Principal.NTAccount]::new($expected)).Translate([Security.Principal.SecurityIdentifier]).Value}
        Check RunningUserMismatch $user.Name $expected ($Mode -ne 'Scheduled' -or $user.User.Value -eq $resolved)
    }
    $dev=@($wsus.GetUpdateCategories()|Where-Object Title -eq 'Windows Insider Dev Channel')
    Check WindowsInsiderDevChannelPresent $dev.Count 0 ($dev.Count -eq 0)
    if($cfg.Mail.Provider -eq 'Graph'){
        $gc=Get-Item ("Cert:\LocalMachine\My\"+$cfg.Mail.GraphCertThumbprint) -ErrorAction SilentlyContinue
        Check GraphAPICertificateExpiryWarning $gc.NotAfter 'more than 30 days' ($gc -and $gc.NotAfter -gt (Get-Date).AddDays(30))
    }
}

function Send-ReportMail([string]$Body,[string]$Subject,[string]$Attachment) {
    $m=$cfg.Mail
    if(!$m.Provider -or $m.Provider -eq 'Off'){throw 'Mail delivery is disabled.'}
    if(!$m.From -or !@($m.To).Count){throw 'Missing email addresses'}
    $html=$m.Format -eq 'HTML'
    if($Attachment){
        $attachmentName=[IO.Path]::GetFileName($Attachment)
        $attachmentType=if([IO.Path]::GetExtension($Attachment) -eq '.pdf'){'application/pdf'}else{'application/json'}
    }
    if($m.Provider -eq 'Graph'){
        Import-Module Microsoft.Graph.Authentication -ErrorAction Stop
        $cert=Get-Item ("Cert:\LocalMachine\My\"+$m.GraphCertThumbprint)
        $null=Connect-MgGraph -TenantId $m.GraphTenant -ClientId $m.GraphClientId -Certificate $cert -ContextScope Process -NoWelcome
        try{
            $message=@{subject=$Subject;body=@{contentType=if($html){'HTML'}else{'Text'};content=$Body};toRecipients=@($m.To|ForEach-Object {@{emailAddress=@{address=$_}}})}
            if($Attachment){$message.attachments=@(@{'@odata.type'='#microsoft.graph.fileAttachment';name=$attachmentName;contentType=$attachmentType;contentBytes=[Convert]::ToBase64String([IO.File]::ReadAllBytes($Attachment))})}
            Invoke-MgGraphRequest -Method POST -Uri ("https://graph.microsoft.com/v1.0/users/"+[uri]::EscapeDataString($m.From)+"/sendMail") -Body (@{message=$message}|ConvertTo-Json -Depth 8) -ContentType 'application/json'|Out-Null
        }finally{Disconnect-MgGraph|Out-Null}
        return
    }
    if($m.Provider -eq 'Gmail'){
        if(($Subject+$m.From+($m.To -join ',')) -match '[\r\n]'){throw 'Invalid mail header'}
        $cred=Import-Clixml -LiteralPath $m.GmailCredentialFile
        $secret=Import-Clixml -LiteralPath $m.GmailClientSecretFile
        try{
            $token=Invoke-RestMethod -Method Post -Uri 'https://oauth2.googleapis.com/token' -Body @{client_id=$m.GmailClientId;client_secret=$secret.GetNetworkCredential().Password;grant_type='refresh_token';refresh_token=$cred.GetNetworkCredential().Password}
            $boundary='WsusMaintenance'+[guid]::NewGuid().ToString('N')
            $mime=if($html){'text/html'}else{'text/plain'}
            $parts=@("From: $($m.From)","To: $($m.To -join ', ')",('Subject: =?utf-8?B?'+[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Subject))+'?='),'MIME-Version: 1.0',"Content-Type: multipart/mixed; boundary=$boundary",'',"--$boundary","Content-Type: $mime; charset=utf-8",'Content-Transfer-Encoding: base64','',[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Body),'InsertLineBreaks'))
            if($Attachment){$parts+=@("--$boundary","Content-Type: $attachmentType","Content-Disposition: attachment; filename=$attachmentName",'Content-Transfer-Encoding: base64','',[Convert]::ToBase64String([IO.File]::ReadAllBytes($Attachment),'InsertLineBreaks'))}
            $raw=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((($parts+("--$boundary--")) -join [Environment]::NewLine))).TrimEnd('=').Replace('/','_').Replace('+','-')
            $null=Invoke-RestMethod -Method Post -Uri 'https://gmail.googleapis.com/gmail/v1/users/me/messages/send' -Headers @{Authorization="Bearer $($token.access_token)"} -ContentType 'application/json' -Body (@{raw=$raw}|ConvertTo-Json -Compress)
        } finally {$cred.Password.Dispose();$secret.Password.Dispose()}
        return
    }
    if($m.Provider -eq 'MailKit'){
        Import-Module -Name $m.MailKitModule -ErrorAction Stop
        $msg=[MimeKit.MimeMessage]::new()
        $smtp=[MailKit.Net.Smtp.SmtpClient]::new()
        try{
            $msg.From.Add([MimeKit.MailboxAddress]::Parse($m.From))
            foreach($address in $m.To){$msg.To.Add([MimeKit.MailboxAddress]::Parse($address))}
            $msg.Subject=$Subject
            $builder=[MimeKit.BodyBuilder]::new()
            if($html){$builder.HtmlBody=$Body}else{$builder.TextBody=$Body}
            if($Attachment){$null=$builder.Attachments.Add($Attachment)}
            $msg.Body=$builder.ToMessageBody()
            $security=if($m.StartTls){[MailKit.Security.SecureSocketOptions]::StartTls}else{[MailKit.Security.SecureSocketOptions]::None}
            $smtp.Connect([string]$m.Server,[int]$m.Port,$security)
            if($m.CredentialFile){$cred=Import-Clixml -LiteralPath $m.CredentialFile;try{$smtp.Authenticate($cred.GetNetworkCredential())}finally{$cred.Password.Dispose()}}
            $null=$smtp.Send($msg)
            $smtp.Disconnect($true)
        }finally{$smtp.Dispose();$msg.Dispose()}
        return
    }
    if($m.Provider -ne 'SMTP'){throw "Unknown mail provider: $($m.Provider)"}
    $client=[Net.Mail.SmtpClient]::new($m.Server,[int]$m.Port)
    $msg=[Net.Mail.MailMessage]::new()
    try{
        $client.EnableSsl=[bool]$m.StartTls
        if($m.CredentialFile){$client.Credentials=(Import-Clixml -LiteralPath $m.CredentialFile).GetNetworkCredential()}
        $msg.From=$m.From
        foreach($to in $m.To){$msg.To.Add([string]$to)}
        $msg.Subject=$Subject;$msg.Body=$Body;$msg.IsBodyHtml=$html
        $msg.BodyEncoding=[Text.Encoding]::UTF8
        if($Attachment){$msg.Attachments.Add([Net.Mail.Attachment]::new($Attachment,$attachmentType))}
        $client.Send($msg)
    }finally{$msg.Dispose();$client.Dispose()}
}
# Each marker references a complete immutable run ID in the protected report directory.
function Add-ReportQueueItem([string]$Directory,[string]$Id){
    if($Id -notmatch '^\d{8}-\d{6}-[a-f0-9]{32}$'){throw 'Invalid run ID'}
    $path=Join-Path $Directory ($Id+'.pending')
    if(![IO.File]::Exists($path)){[IO.File]::Open($path,'CreateNew','Write','None').Dispose()}
}
function Get-QueuedReports([string]$Directory){
    foreach($marker in Get-ChildItem -LiteralPath $Directory -Filter '*.pending' -File|Sort-Object Name){
        if($marker.BaseName -notmatch '^\d{8}-\d{6}-[a-f0-9]{32}$' -or $marker.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)){throw 'Invalid report queue entry'}
        $f=Get-Item -LiteralPath (Join-Path $Directory ($marker.BaseName+'.json')) -ErrorAction Stop
        if($f.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)){throw 'Invalid report link'}
        $record=Get-Content -LiteralPath $f.FullName -Encoding UTF8 -Raw|ConvertFrom-Json
        if($record.Run -cne $marker.BaseName -or $record.Host -ine $cfg.HostName){throw 'Report identity mismatch'}
        $record
    }
}
function Format-QueuedReport($Record,[switch]$Html){
    $title="WSUS $($Record.Host) / $($Record.Mode) / $($Record.State) / $($Record.Run)"
    $details=foreach($step in $Record.Steps){
        "$($step.Name) [$($step.State)]"
        if($step.Error){$step.Error}
        foreach($entry in $step.Result){ConvertTo-Json -InputObject $entry -Compress -Depth 10}
    }
    $body=(@($details)+@($Record.Error,$Record.SyncError,$Record.MailError)|Where-Object {$_}) -join [Environment]::NewLine
    if($Html){return '<h2>'+[Net.WebUtility]::HtmlEncode($title)+'</h2><pre>'+[Net.WebUtility]::HtmlEncode($body)+'</pre>'}
    $title+[Environment]::NewLine+$body
}
function Send-QueuedReports([string]$Directory,[string]$Attachment){
    $queued=@(Get-QueuedReports $Directory)
    if(!$queued.Count){return 0}
    $html=$cfg.Mail.Format -eq 'HTML'
    $body=($queued|ForEach-Object {Format-QueuedReport $_ -Html:$html}) -join [Environment]::NewLine
    if($html){$body='<html><body>'+$body+'</body></html>'}
    Send-ReportMail $body "WSUS $($cfg.HostName) - $($queued.Count) maintenance report(s) - $($queued[-1].State)" $Attachment
    foreach($report in $queued){[IO.File]::Delete((Join-Path $Directory ($report.Run+'.pending')))}
    $queued.Count
}

function Initialize-GmailAuthorization {
    if(!$write){return 'Interactive desktop OAuth authorization with PKCE, a local callback and DPAPI CurrentUser'}
    $m=$cfg.Mail
    if(!$m.GmailClientId -or !$m.GmailClientSecretFile -or !$m.GmailCredentialFile){throw 'Configure the Gmail client ID and paths for the secret and refresh token'}
    $dest=$m.GmailCredentialFile
    if([IO.Path]::GetExtension($dest) -ine '.clixml' -or $dest -ieq $m.GmailClientSecretFile){throw 'A separate DPAPI destination is required'}
    $null=Get-RegularDirectory (Split-Path $dest) -Create
    if([IO.File]::Exists($dest) -and (Get-Item -LiteralPath $dest -Force).Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)){throw 'Invalid token destination'}
    $secret=Import-Clixml -LiteralPath $m.GmailClientSecretFile
    $listener=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
    $rng=[Security.Cryptography.RandomNumberGenerator]::Create()
    $sha=[Security.Cryptography.SHA256]::Create()
    $tmp=$dest+'.'+[guid]::NewGuid().ToString('N')+'.tmp'
    function Encode64([byte[]]$bytes){[Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+','-').Replace('/','_')}
    try{
        $bytes=New-Object byte[] 48
        $rng.GetBytes($bytes);$proof=Encode64 $bytes
        $rng.GetBytes($bytes);$state=Encode64 $bytes
        $challenge=Encode64 ($sha.ComputeHash([Text.Encoding]::ASCII.GetBytes($proof)))
        $listener.Start()
        $redirect='http://127.0.0.1:'+$listener.LocalEndpoint.Port+'/'
        $url='https://accounts.google.com/o/oauth2/v2/auth?response_type=code&access_type=offline&prompt=consent&scope=https%3A%2F%2Fwww.googleapis.com%2Fauth%2Fgmail.send&code_challenge_method=S256&code_challenge='+$challenge+'&state='+$state+'&redirect_uri='+[uri]::EscapeDataString($redirect)+'&client_id='+[uri]::EscapeDataString($m.GmailClientId)
        Start-Process -FilePath $url
        $deadline=[datetime]::UtcNow.AddMinutes(3)
        while(!$listener.Pending()){if([datetime]::UtcNow -gt $deadline){throw 'No local Google authorization received'};Start-Sleep -Milliseconds 200}
        $client=$listener.AcceptTcpClient()
        try{
            $client.ReceiveTimeout=4000
            $stream=$client.GetStream()
            $reader=[IO.StreamReader]::new($stream)
            $first=$reader.ReadLine()
            if($first -notmatch '^GET /\?([^ ]{1,8192}) HTTP/1\.[01]$'){throw 'Invalid callback'}
            Add-Type -AssemblyName System.Web
            $query=[Web.HttpUtility]::ParseQueryString($Matches[1])
            if($query['state'] -cne $state -or !$query['code']){throw 'Authorization canceled or callback mismatch'}
            $reply=[Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK"+[char]13+[char]10+"Connection: close"+[char]13+[char]10+[char]13+[char]10+"You can close this window.")
            $stream.Write($reply,0,$reply.Length)
        }finally{$client.Dispose()}
        $tokens=Invoke-RestMethod -Method Post -Uri 'https://oauth2.googleapis.com/token' -Body @{grant_type='authorization_code';code=$query['code'];redirect_uri=$redirect;code_verifier=$proof;client_id=$m.GmailClientId;client_secret=$secret.GetNetworkCredential().Password}
        if(!$tokens.refresh_token){throw 'Google did not return a refresh token'}
        $cred=[pscredential]::new('GmailRefreshToken',(ConvertTo-SecureString $tokens.refresh_token -AsPlainText -Force))
        try{$cred|Export-Clixml -LiteralPath $tmp}finally{$cred.Password.Dispose()}
        if([IO.File]::Exists($dest)){[IO.File]::Replace($tmp,$dest,[System.Management.Automation.Language.NullString]::Value)}else{[IO.File]::Move($tmp,$dest)}
        'Google authorization saved (DPAPI CurrentUser)'
    }finally{$listener.Stop();$secret.Password.Dispose();$rng.Dispose();$sha.Dispose();if([IO.File]::Exists($tmp)){[IO.File]::Delete($tmp)}}
}
