#requires -Version 5.1
# Author: Andreas K.
<#
.SYNOPSIS
Reads WSUS maintenance journals and summarizes run status, warnings and errors.
.PARAMETER Path
Directory containing run-ID JSON files. Defaults to Logs beside this script.
.PARAMETER Since
Include runs starting at or after this time. Unreadable journals stay visible.
.PARAMETER Mode
Match the recorded maintenance mode, for example Scheduled or Audit.
.PARAMETER ProblemsOnly
Show incomplete or failed runs, unreadable journals and runs with warnings.
.PARAMETER LiveOnly
Select runs that applied changes. Unreadable journals stay visible.
.EXAMPLE
.\Get-WsusLog.ps1 -LiveOnly -Mode Scheduled -ProblemsOnly
#>
[CmdletBinding()]
param(
    [string]$Path=(Join-Path $PSScriptRoot 'Logs'),
    [datetimeoffset]$Since=[datetimeoffset]::MinValue,
    [string]$Mode,
    [switch]$ProblemsOnly,
    [switch]$LiveOnly
)
$ErrorActionPreference='Stop'
$files=Get-ChildItem -LiteralPath $Path -File -Filter '*.json' |
    Where-Object Name -match '^\d{8}-\d{6}-[0-9a-f]{32}\.json$' | Sort-Object Name -Descending
foreach($file in $files){
    $row=[ordered]@{Run=$file.BaseName;StartUTC=$null;EndUTC=$null;Seconds=$null;Mode=$null;Period=$null;Tool=$null;Apply=$null;State='ReadError';Mail=$null;WarningCount=0;Warnings=@();Error=$null;Path=$file.FullName}
    try{
        if($file.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Journal is a file link'}
        $j=Get-Content -Raw -Encoding UTF8 -LiteralPath $file.FullName | ConvertFrom-Json
        if($j.Run -ne $file.BaseName -or !$j.StartUTC -or !$j.State){throw 'Invalid journal header'}
        $start=[datetimeoffset]$j.StartUTC
        if($start -lt $Since -or ($Mode -and $j.Mode -ne $Mode) -or ($LiveOnly -and !$j.Apply)){continue}
        $row.StartUTC=$start.UtcDateTime
        if($j.EndUTC){
            $end=[datetimeoffset]$j.EndUTC
            $row.EndUTC=$end.UtcDateTime
            $row.Seconds=[math]::Round(($end-$start).TotalSeconds,2)
        }
        foreach($key in 'Mode','Period','Tool','Apply','Mail'){ $row[$key]=$j.$key }
        $warnings=@(
            if(!$j.EndUTC -and $j.State -in 'Completed','Preview'){'Missing end time'}
            if($j.EndUTC -and $end -lt $start){'End time precedes start time'}
            foreach($step in $j.Steps){
                if($step.State -in 'Failed','Running'){"$($step.State) step: $($step.Name)"}
                foreach($detail in $step.Result){
                    if($detail.State -in 'Warning','Unknown'){if($detail.Check){$detail.Check}else{$step.Name}}
                    if($detail.LastResult -in 'Failed','Canceled','Cancelled','SucceededWithErrors'){"Upstream: $($detail.LastResult)"}
                }
            }
        )
        $row.Warnings=@($warnings | Select-Object -Unique)
        $row.WarningCount=$row.Warnings.Count
        $row.Error=(@($j.Error;$j.SyncError;$j.MailError;$j.FinalizationError;foreach($step in $j.Steps){if($step.State -eq 'Failed'){$step.Error}}) | Where-Object {$_} | Select-Object -Unique) -join ' | '
        $row.State=$j.State
    }catch{$row.Error=$_.Exception.Message}
    if(!$ProblemsOnly -or $row.State -notin 'Preview','Completed' -or $row.WarningCount -or $row.Error){[pscustomobject]$row}
}
