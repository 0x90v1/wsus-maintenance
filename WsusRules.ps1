# Author: Andreas K.
# The calendar uses local due dates and completed live runs. Decline rules use
# the site configuration. Both groups of functions are also used by offline tests.
function Get-RunPeriod($Settings, [datetime]$Date, [string]$Mode) {
    $monthly = $Date.Day -eq [Math]::Min([int]$Settings.MonthDay,[datetime]::DaysInMonth($Date.Year,$Date.Month))
    switch ($Mode) {
        'Scheduled' { if ($monthly -and $Date.Month -in $Settings.QuarterMonths) {return 'Quarterly'}; if ($monthly) {return 'Monthly'}; return 'Daily' }
        'Audit' { return Get-RunPeriod $Settings $Date 'Scheduled' }
        default { return $Mode }
    }
}

function Get-WsusCalendarPlan($Settings,[datetime]$Today,[datetime]$FirstMonth,[object[]]$History){
    $done=@{}
    foreach($j in $History){
        if($j.Host -ine $Settings.HostName -or $j.Apply -ne $true -or
            $j.Mode -notin 'Monthly','Quarterly','Scheduled' -or $j.Period -notin 'Monthly','Quarterly'){continue}
        if(!$j.EndUTC -or ($j.State -ne 'Completed' -and !($j.MaintenanceCompletedUTC -and $j.State -in 'MailFailed','Failed'))){continue}
        $localStart=([datetimeoffset]$j.StartUTC).LocalDateTime
        $key=$j.CalendarDue
        if(!$key){
            # Older and manually requested production runs cover only their own calendar month.
            $day=[math]::Min([int]$Settings.MonthDay,[datetime]::DaysInMonth($localStart.Year,$localStart.Month))
            if($localStart.Day -lt $day){continue}
            $key=$localStart.ToString('yyyy-MM')
        }
        if($done[$key] -ne 'Quarterly'){$done[$key]=$j.Period}
    }
    for($month=$FirstMonth.Date.AddDays(1-$FirstMonth.Day);$month -le $Today.Date;$month=$month.AddMonths(1)){
        $day=[math]::Min([int]$Settings.MonthDay,[datetime]::DaysInMonth($month.Year,$month.Month))
        $due=$month.AddDays($day-1)
        if($due -gt $Today.Date){break}
        $key=$month.ToString('yyyy-MM')
        $period=Get-RunPeriod $Settings $due Scheduled
        if($done[$key] -eq 'Quarterly' -or $done[$key] -eq $period){continue}
        return [pscustomobject]@{Period=$period;DueMonth=$key;DueDate=$due.ToString('yyyy-MM-dd');CatchUp=($due -lt $Today.Date)}
    }
    [pscustomobject]@{Period='Daily';DueMonth=$null;DueDate=$null;CatchUp=$false}
}

function Read-WsusCalendarHistory([string]$Directory,[datetime]$FirstMonth){
    $first=$FirstMonth.ToString('yyyyMM')
    foreach($file in Get-ChildItem -LiteralPath $Directory -Filter '*.json' -File){
        if($file.Name -notmatch '^\d{8}-\d{6}-[0-9a-f]{32}\.json$' -or $file.Name.Substring(0,6) -lt $first){continue}
        if($file.Attributes -band [IO.FileAttributes]::ReparsePoint){throw "Journal path is a link: $($file.Name)"}
        $j=Get-Content -Raw -Encoding UTF8 -LiteralPath $file.FullName|ConvertFrom-Json -ErrorAction Stop
        if($j.Run -ne $file.BaseName -or !$j.State -or !$j.StartUTC){throw "Invalid journal header: $($file.Name)"}
        if($j.Apply -and $j.Period -in 'Monthly','Quarterly' -and $j.Mode -in 'Monthly','Quarterly','Scheduled'){
            $j|Select-Object Host,Run,Mode,Period,StartUTC,EndUTC,State,Apply,CalendarDue,MaintenanceCompletedUTC
        }
    }
}

function Get-DeclineRules($Settings, [string]$Period) {
    $patterns = @{
        Preview='preview'; Beta='^(?!Microsoft Edge-Beta Channel).*beta'
        Itanium='\b(?:ia64|itanium)\b'; Embedded='\bWindows Embedded\b'; WinXP='\bWindows XP\b'
        ARM64='\barm64\b'; ComputerUpdates32bit='\bx86\b|\b32.bit'; SharepointUpdates='\bSharePoint\b'
        Windows7='\bWindows 7\b'; LanguagePacks='\bLanguage\s*Pack\b|\bSprachpaket\b'
        SecurityOnly='\bsecurity.only\b'; EdgeLegacy='\bMicrosoft Edge Legacy\b'
    }
    foreach ($property in $Settings.Filters.PSObject.Properties) {
        $name=$property.Name
        if (!$property.Value -or ($Period -eq 'Daily' -and $Settings.Frequency.$name -eq 'Monthly')) {continue}
        $pattern=$patterns[$name]
        $kind='Pattern'
        switch -Regex ($name) {
            '^IE(7|8|9|10)$' { $pattern='\bInternet Explorer '+$Matches[1]+'\b' }
            '^Win(10|11)_(.+)$' { $pattern='\bWindows '+$Matches[1]+'(?:,?\s+(?:Version\s+)?)'+[regex]::Escape($Matches[2])+'\b(?!\s+(?:and later|and newer|und (?:hoeher|neuer)))' }
            '^Server_(.+)$' { $pattern='\bWindows Server '+($Matches[1] -replace '_',' ')+'\b' }
            '^Win10_22H2$' { $pattern='\bWindows 10 Version 22H2\b' }
            '^Win10_(.+)$' { $pattern='Windows 10 Version '+[regex]::Escape($Matches[1])+'\b' }
            '^Win11_21H2$' { $pattern='for Windows 11 for' }
            '^Win11_(22H2|23H2|26H2)$' { $pattern='Windows 11,? version '+$Matches[1]+'\b' }
            '^Win11_(24H2|25H2)$' { $pattern='\bWindows 11,? version '+$Matches[1]+'\b' }
            '^EdgeWebView2Runtime_(x86|ARM64|x64)$' { $pattern='(?=.*Edge-WebView2)(?=.*\b'+$Matches[1]+' based\b)' }
            '^(Superseded.*|Expired|ThirdParty)$' { $kind=$name }
            '^SpecificLanguageUpdates$' {
                $langs=@($Settings.Languages.PSObject.Properties | Where-Object Value | ForEach-Object {[regex]::Escape($_.Name)})
                if (!$langs.Count) {continue}
                $pattern='(?<![a-z0-9])(?:'+($langs -join '|')+')(?![a-z0-9])'
            }
            '^(Microsoft_Office|Microsoft_Edge|\.NET)$' {
                $group=switch ($name) {'Microsoft_Office' {$Settings.Office} 'Microsoft_Edge' {$Settings.Edge} '.NET' {$Settings.DotNet}}
                foreach ($part in $group.PSObject.Properties) {
                    $v=$part.Value
                    if (!$v.Enabled -or ($Period -eq 'Daily' -and $v.Frequency -ne 'Daily')) {continue}
                    $arches=@(if ($v.x32){'x86|32.bit'};if ($v.x64){'x64|64.bit|amd64'};if ($v.ARM64){'arm64'})
                    if (!$arches.Count){continue}
                    $label=[regex]::Escape($part.Name)
                    if ($name -eq 'Microsoft_Edge') {
                        $label='Microsoft Edge[\s-]+'+$label+'\b'
                    } elseif ($name -eq 'Microsoft_Office') {
                        $label=switch($part.Name){
                            'Office 2002/XP' {'Office (?:2002|XP)'}
                            'Office 2003, Office 2007' {'Office 2003, Office 2007'}
                            'Microsoft 365 Apps/Office 365 Client' {'Microsoft 365 Apps|Office 365 Client'}
                            default {$label+'\b'}
                        }
                    }
                    [pscustomobject]@{Name="$name/$($part.Name)";Kind='Subfilter';Regex=[regex]::new($label,'IgnoreCase');Arch=[regex]::new('\b(?:'+($arches -join '|')+')\b','IgnoreCase');Options=$v;Group=$name}
                }
                $kind='Group'
            }
        }
        if ($kind -eq 'Group' -or ($name -eq 'SpecificLanguageUpdates' -and !$pattern)) {continue}
        if ($kind -eq 'Pattern' -and !$pattern){throw "Unknown enabled filter: $name"}
        [pscustomobject]@{Name=$name;Kind=$kind;Regex=if($pattern){[regex]::new($pattern,'IgnoreCase')};Arch=$null;Options=$null;Group=$null}
    }
}

function Get-DeclineReasons($Update, $Rules, $Settings, [datetime]$UtcNow) {
    if ($Update.IsDeclined) {return}
    if ($Settings.ProtectApprovedUpdates -eq $true -and $Update.IsApproved) {return}
    $title=[string]$Update.Title
    $products=@($Update.ProductTitles) -join ' | '
    $text="$title | $products | $($Update.LegacyName)"
    $class=[string]$Update.UpdateClassificationTitle
    $categories=@($Update.ProductTitles|Where-Object {$_})
    $edge=$title -like '*Edge-WebView2*' -or $title -like 'Microsoft Edge-* Channel*' -or $products -match 'Microsoft Edge'
    $productSets=@{
        Windows7=@('Windows 7','Windows Embedded Standard 7')
        Server_2012_R2=@('Windows Server 2012 R2','Windows Server 2012 R2 Language Packs','Windows Server 2012 R2 Drivers','Windows Server 2012 R2 and later drivers','Windows Server 2012 R2  and later drivers','Azure File Sync agent updates for Windows Server 2012 R2')
        Server_2016=@('Windows Server 2016','Windows Server 2016 and Later Servicing Drivers','Azure File Sync agent updates for Windows Server 2016')
        Server_2019=@('Windows Server 2019','Windows Server 2019 Datacenter: Azure Edition Hotpatch','Windows Server 2019 and later, Servicing Drivers','Windows Server 2019 and later, Upgrade & Servicing Drivers','Azure File Sync agent updates for Windows Server 2019')
        Server_2022=@('Microsoft Server operating system-21H2','Azure File Sync agent updates for Windows Server 2022','Windows - Server, version 21H2 and later, Servicing Drivers','Windows - Server, version 21H2 and later, Upgrade & Servicing Drivers')
        Server_2025=@('Microsoft Server operating system-24H2','Azure File Sync agent updates for Windows Server 2025','Windows - Server, version 24H2 and later, Servicing Drivers','Windows - Server, version 24H2 and later, Upgrade & Servicing Drivers')
    }
    foreach ($rule in $Rules) {
        $match=switch ($rule.Kind) {
            'Pattern' {
                if($productSets.ContainsKey($rule.Name)){
                    $allowed=$productSets[$rule.Name]
                    $exact=$categories.Count -gt 0 -and !@($categories|Where-Object {$_ -notin $allowed}).Count
                    $exact -or ($rule.Name -eq 'Server_2022' -and $title -match 'for Microsoft server operating system version 21H2') -or
                      ($rule.Name -eq 'Server_2025' -and $title -match 'for Microsoft server operating system version 24H2')
                }
                elseif($rule.Name -eq 'ComputerUpdates32bit'){!$edge -and 'Office' -notin @($Update.ProductFamilyTitles) -and ($Update.LegacyName -match 'x86' -or $title -match 'x86-based Systems')}
                elseif($rule.Name -eq 'ARM64'){!$edge -and $title -match 'ARM64-based|for ARM64| arm64$|version [\w\d]+? arm64 '}
                elseif($rule.Name -eq 'Itanium'){$Update.LegacyName -match 'ia64|itanium'}
                elseif($rule.Name -eq 'WinXP'){$Update.LegacyName -match ' XP' -or $products -match ' XP'}
                elseif($rule.Name -eq 'EdgeLegacy'){'Microsoft Edge' -in $categories -and @($categories -like 'Windows 10*').Count -gt 0 -and $title -match 'The new Microsoft Edge'}
                elseif($rule.Name -in 'Embedded','SharepointUpdates','LanguagePacks','SecurityOnly' -or $rule.Name -match '^IE\d+$'){$rule.Regex.IsMatch($title)}
                elseif ($rule.Name -in 'Beta','Preview','SpecificLanguageUpdates' -or $rule.Name -match '^(Win(10|11)_|EdgeWebView2Runtime_)') {$rule.Regex.IsMatch($title)}
                else {$rule.Regex.IsMatch($text)}
            }
            'Subfilter' {
                if($rule.Group -eq 'Microsoft_Office'){
                    $part=$rule.Name.Substring('Microsoft_Office/'.Length)
                    $matchesProduct=switch($part){
                        'Office 2019' {($products -match 'Microsoft 365 Apps/Office 2019/Office LTSC|Office 2019') -and $title -match 'Office 2019'}
                        'Office LTSC' {($products -match 'Microsoft 365 Apps/Office 2019/Office LTSC') -and $title -match 'Office LTSC '}
                        'Microsoft 365 Apps/Office 365 Client' {($products -match 'Microsoft 365 Apps/Office 2019/Office LTSC|Office 365 Client') -and $title -match 'Microsoft 365 Apps|Office 365 Client'}
                        default {$products -match [regex]::Escape($part)}
                    }
                    $matchesProduct -and (($rule.Options.x64 -and $rule.Options.x32) -or
                      ($rule.Options.x64 -and $title -match ' (x64|64-Bit)') -or ($rule.Options.x32 -and $title -match ' (x32|32-Bit|x86 based)'))
                    break
                }
                if($rule.Group -eq 'Microsoft_Edge'){
                    $channel=$rule.Name.Substring('Microsoft_Edge/'.Length)
                    $title -like "Microsoft Edge-$channel Channel*" -and $title -match ' for (x86|x64|ARM64) based' -and
                      (($Matches[1] -eq 'x86' -and $rule.Options.x32) -or ($Matches[1] -eq 'x64' -and $rule.Options.x64) -or ($Matches[1] -eq 'ARM64' -and $rule.Options.ARM64))
                    break
                }
                if($rule.Group -eq '.NET'){
                    $cpu=$title -match ' for (x86|x64|ARM64) '
                    $archOK=$cpu -and (($Matches[1] -eq 'x86' -and $rule.Options.x32) -or ($Matches[1] -eq 'x64' -and $rule.Options.x64) -or ($Matches[1] -eq 'ARM64' -and $rule.Options.ARM64))
                    $targetOK=($rule.Options.Server -and $title -match ' Server \(KB') -or ($rule.Options.Client -and $title -match ' Client \(KB')
                    $archOK -and $targetOK -and $rule.Regex.IsMatch($products)
                    break
                }
                throw "Unknown filter group $($rule.Group)"
            }
            'Expired' { [string]$Update.PublicationState -eq 'Expired' }
            'ThirdParty' { $null -ne $Update.UpdateSource -and [string]$Update.UpdateSource -ne 'MicrosoftUpdate' }
            default {
                if (!$Update.IsSuperseded){$false;break}
                $kind='Superseded';$delay=$Settings.SupersededDays
                if ($class -eq 'Upgrades') {$kind='SupersededUpgrades';$delay=$Settings.SupersededUpgradeDays}
                if ($class -eq 'Definition Updates') {$kind='SupersededDefinitionUpdates';$delay=$Settings.SupersededDefinitionDays}
                $ok=$kind -eq $rule.Kind -and $Update.CreationDate.ToUniversalTime() -le $UtcNow.AddDays(-[double]$delay)
                if ($ok -and $kind -eq 'SupersededUpgrades' -and $Settings.RequireApprovedSuccessor){
                    $ok=@($Update.GetRelatedUpdates('UpdatesThatSupersedeThisUpdate')|Where-Object IsApproved).Count -gt 0
                }
                $ok
            }
        }
        if ($match){$rule.Name}
    }
}

# The optional approval task screens English titles before granting any group access.
function Test-WsusPrerelease($Update) {
    if([string]::IsNullOrWhiteSpace([string]$Update.Title)){throw 'Missing title'}
    return ($Update.IsBeta -eq $true -or $Update.Title -match '(?i)(?<![a-z])(?:preview|beta)(?![a-z])')
}
