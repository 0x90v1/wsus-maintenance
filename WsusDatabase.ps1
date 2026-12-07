# Author: Andreas Klaus
# Database helpers use integrated authentication against the verified local SUSDB.
# The maintenance entry point supplies the connection and the preview/apply setting.
function Invoke-Db([string]$Sql,[hashtable]$Parameters=@{},[switch]$Rows) {
    $command=$connection.CreateCommand()
    try {
        $command.CommandTimeout=$cfg.SqlTimeoutSeconds
        $command.CommandText=$Sql
        foreach($key in $Parameters.Keys){$null=$command.Parameters.AddWithValue("@$key",$Parameters[$key])}
        if ($Rows) {
            $reader=$command.ExecuteReader()
            try {
                do { while($reader.Read()){
                    $row=[ordered]@{}
                    for($i=0;$i -lt $reader.FieldCount;$i++){
                        $row[$reader.GetName($i)]=if(!$reader.IsDBNull($i)){$reader.GetValue($i)}
                    }
                    [pscustomobject]$row
                } } while($reader.NextResult())
            } finally {$reader.Dispose()}
        } else { $null=$command.ExecuteNonQuery() }
    } finally {$command.Dispose()}
}

$detectoidFrom=@'
 FROM dbo.tbUpdate u
 JOIN dbo.tbRevision r ON r.LocalUpdateID=u.LocalUpdateID AND r.IsLatestRevision=1
 JOIN dbo.tbProperty p ON p.RevisionID=r.RevisionID
 JOIN dbo.tbLocalizedPropertyForRevision l ON l.RevisionID=r.RevisionID AND l.LanguageID=p.DefaultPropertiesLanguageID
 JOIN dbo.tbLocalizedProperty t ON t.LocalizedPropertyID=l.LocalizedPropertyID
 WHERE p.UpdateType='Detectoid' AND t.Title LIKE N'Product Detectoid for ProductName TestProduct%'
'@
$orphanWhere='NOT EXISTS (SELECT 1 FROM dbo.tbRevision r WHERE r.RevisionID=p.RevisionID)'
$groupWhere='d.TargetGroupTypeID=0 AND d.ActionID NOT IN (2,4) AND d.TargetGroupID IS NOT NULL AND NOT EXISTS(SELECT 1 FROM dbo.tbTargetGroup g WHERE g.TargetGroupID=d.TargetGroupID)'

function Backup-SusDatabase {
    Initialize-BackupLocation
    $dir=Get-RegularDirectory $cfg.BackupDirectory -Create:$write
    if(!$write){return "Geplant: COPY_ONLY / CHECKSUM / VERIFYONLY nach $dir"}
    $path=Join-Path $dir ("WsusMaintenance-SUSDB-{0}-{1}.bak" -f (Get-Date -Format yyyyMMdd-HHmmss),[guid]::NewGuid().ToString('N'))
    Invoke-Db 'BACKUP DATABASE SUSDB TO DISK=@path WITH COPY_ONLY,CHECKSUM,STOP_ON_ERROR' @{path=$path}
    Invoke-Db 'RESTORE VERIFYONLY FROM DISK=@path WITH CHECKSUM,STOP_ON_ERROR' @{path=$path}
    $script:verifiedBackup=$path
    $old=@(Get-ChildItem -LiteralPath $dir -File | Where-Object {
        $_.Name -cmatch '^WsusMaintenance-SUSDB-\d{8}-\d{6}-[a-f0-9]{32}\.bak$' -and $_.FullName -ne $path -and !($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
    } |Sort-Object LastWriteTimeUtc -Descending)
    foreach($entry in @($old | Select-Object -Skip ([int]$cfg.KeepBackups-1))){
        Remove-Item -LiteralPath $entry.FullName -ErrorAction Stop
    }
    [pscustomobject]@{Verified=$path;Bytes=(Get-Item -LiteralPath $path).Length}
}

function Update-SqlIndexes {
    $rows=@(Invoke-Db @'
SELECT QUOTENAME(s.name)+'.'+QUOTENAME(t.name) AS Tbl, QUOTENAME(i.name) AS Idx,
       MAX(p.avg_fragmentation_in_percent) AS Frag
FROM sys.dm_db_index_physical_stats(DB_ID(),NULL,NULL,NULL,'LIMITED') p
JOIN sys.tables t ON p.object_id=t.object_id JOIN sys.schemas s ON t.schema_id=s.schema_id
JOIN sys.indexes i ON i.object_id=p.object_id AND i.index_id=p.index_id
WHERE p.page_count>=100 AND p.index_level=0 AND i.type IN (1,2) AND i.is_disabled=0 AND p.avg_fragmentation_in_percent>=5
GROUP BY s.name,t.name,i.name ORDER BY Tbl,Idx
'@ -Rows)
    if($write){
        foreach($r in $rows){
            $verb=if($r.Frag -ge 30){'REBUILD'}else{'REORGANIZE'}
            Invoke-Db "ALTER INDEX $($r.Idx) ON $($r.Tbl) $verb"
        }
        Invoke-Db 'EXEC sys.sp_updatestats'
    }
    [pscustomobject]@{Candidates=$rows.Count;Indexes=$rows}
}

function Get-WsusIndexDefinitions {
    @(
        @{Table='tbDeadDeployment';Name='WsusMaintenance_DeadDeployment';Keys='TargetGroupTypeID,LastChangeNumber,UpdateType';Includes='TargetGroupID,UpdateID,RevisionNumber'}
        @{Table='tbDeployment';Name='WsusMaintenance_DeploymentStatus';Keys='RevisionID,ActionID,DeploymentStatus';Includes='UpdateType';Fill=90}
        @{Table='tbFileOnServer';Name='WsusMaintenance_FileState';Keys='ActualState';Fill=90}
        @{Table='tbLocalizedProperty';Name='WsusMaintenance_LocalizedProperty';Keys='LocalizedPropertyID'}
        @{Table='tbLocalizedPropertyForRevision';Name='WsusMaintenance_LocalizedPropertyID';Keys='LocalizedPropertyID'}
        @{Table='tbRevision';Name='WsusMaintenance_RevisionRow';Keys='RowID,RevisionID';Fill=90}
        @{Table='tbRevisionSupersedesUpdate';Name='WsusMaintenance_SupersededUpdateID';Keys='SupersededUpdateID';Fill=90}
    )
}
function Remove-WsusIndexes {
    foreach($spec in Get-WsusIndexDefinitions){
        if($write){Invoke-Db "DROP INDEX IF EXISTS [$($spec.Name)] ON dbo.[$($spec.Table)]"}
        $spec.Name
    }
}
function Install-SqlOptimization {
    foreach($spec in Get-WsusIndexDefinitions){
        $columns=@(Invoke-Db @'
SELECT i.name AS IndexName,c.name AS Col,ic.key_ordinal AS Ord,ic.is_descending_key AS Descending
FROM sys.indexes i JOIN sys.index_columns ic ON ic.object_id=i.object_id AND ic.index_id=i.index_id
JOIN sys.columns c ON c.object_id=ic.object_id AND c.column_id=ic.column_id
WHERE i.object_id=OBJECT_ID(@tbl) AND i.type IN(1,2) AND i.is_disabled=0 AND i.is_hypothetical=0 AND i.has_filter=0
'@ @{tbl=('dbo.'+$spec.Table)} -Rows)
        $covered=foreach($g in $columns|Group-Object IndexName){
            $keys=@($g.Group|Where-Object Ord -gt 0|Sort-Object Ord|ForEach-Object {if($_.Descending){'-'+$_.Col}else{$_.Col}})
            $missing=@(if($spec.Includes){$spec.Includes.Split(',')|Where-Object {$_ -notin $g.Group.Col}})
            if((($keys -join ',')+',').StartsWith($spec.Keys+',') -and !$missing.Count){$g.Name;break}
        }
        if(!$covered -and $write){
            $sql="CREATE NONCLUSTERED INDEX [$($spec.Name)] ON dbo.[$($spec.Table)] ($($spec.Keys))"
            if($spec.Includes){$sql+=" INCLUDE ($($spec.Includes))"}
            if($spec.Fill){$sql+=" WITH (FILLFACTOR=$($spec.Fill))"}
            Invoke-Db $sql
        }
        [pscustomobject]@{Table=$spec.Table;Index=$spec.Name;Keys=$spec.Keys;Includes=$spec.Includes;AlreadyCovered=[bool]$covered;Existing=$covered;Created=(!$covered -and $write)}
    }
    foreach($name in 'spDeleteUpdate','spDeleteRevision'){
        $def=[string](Invoke-Db 'SELECT OBJECT_DEFINITION(OBJECT_ID(@n)) AS Definition' @{n="dbo.$name"} -Rows).Definition
        if(!$def){throw "Definition von $name nicht lesbar"}
        $rx=if($name -eq 'spDeleteUpdate'){'(?i)(DECLARE\s+@revisionList\s+TABLE\s*\(\s*RevisionID\s+INT)\s*\)'}else{"(?i)RAISERROR\(\s*'@errorMessage'\s*,"}
        $replace=if($name -eq 'spDeleteUpdate'){'$1 PRIMARY KEY)'}else{'RAISERROR(@errorMessage,'}
        $hits=[regex]::Matches($def,$rx).Count
        if($hits -gt 1){throw "Mehrdeutiges Muster in $name"}
        if($hits -and $write){
            $header="(?im)^\s*CREATE\s+(?:OR\s+ALTER\s+)?PROC(?:EDURE)?\s+(?:\[?dbo\]?\.)?\[?$name\]?(?=\s)"
            if([regex]::Matches($def,$header).Count -ne 1){throw "Unerwarteter Prozedurkopf: $name"}
            $new=[regex]::Replace([regex]::Replace($def,$rx,$replace),$header,"ALTER PROCEDURE dbo.$name")
            Invoke-Db $new
        }
        [pscustomobject]@{Procedure=$name;PatchMatches=$hits}
    }
}

function Find-DuplicateIndexes {
    # Compare key direction, included columns, storage location and index options.
    # The optional duplicate-removal policy can also act on groups with a known index definition.
    $rows=@(Invoke-Db @'
SELECT s.name AS S,t.name AS T,i.name AS I,i.index_id AS Id,i.data_space_id AS SpaceId,
 i.ignore_dup_key AS IgnoreDup,i.fill_factor AS [FillFactor],i.is_padded AS Padded,i.allow_page_locks AS PageLocks,i.allow_row_locks AS RowLocks,
 (SELECT CONCAT('/',c.column_id,':',c.key_ordinal,':',c.is_descending_key,':',c.is_included_column)
 FROM sys.index_columns c WHERE c.object_id=i.object_id AND c.index_id=i.index_id
 ORDER BY c.is_included_column,c.key_ordinal,c.column_id FOR XML PATH('')) AS Sig,
 (SELECT CONCAT('/',p.partition_number,':',p.data_compression) FROM sys.partitions p
 WHERE p.object_id=i.object_id AND p.index_id=i.index_id ORDER BY p.partition_number FOR XML PATH('')) AS Compression
FROM sys.indexes i JOIN sys.tables t ON t.object_id=i.object_id JOIN sys.schemas s ON s.schema_id=t.schema_id
WHERE i.type=2 AND i.is_unique=0 AND i.is_primary_key=0 AND i.is_unique_constraint=0 AND t.is_memory_optimized=0
AND NOT EXISTS(SELECT 1 FROM sys.index_columns part WHERE part.object_id=i.object_id AND part.index_id=i.index_id AND part.partition_ordinal>0)
AND NOT EXISTS(SELECT 1 FROM sys.fulltext_indexes ft WHERE ft.object_id=i.object_id AND ft.unique_index_id=i.index_id)
AND NOT EXISTS(SELECT 1 FROM sys.stats st WHERE st.object_id=i.object_id AND st.stats_id=i.index_id AND (st.no_recompute=1 OR st.is_incremental=1)) AND i.is_disabled=0 AND i.is_hypothetical=0 AND i.has_filter=0
'@ -Rows)
    $definitions=@(Get-WsusIndexDefinitions)
    foreach($g in @($rows|Group-Object S,T,SpaceId,IgnoreDup,FillFactor,Padded,PageLocks,RowLocks,Sig,Compression|Where-Object Count -gt 1)){
        $indexes=@($g.Group|Sort-Object @{Expression={$_.I -like 'WsusMaintenance_*'}},Id)
        $reference=@($definitions|Where-Object {$_.Table -ceq $indexes[0].T -and $_.Name -cin $indexes.I})
        foreach($r in $indexes|Select-Object -Skip 1){
            $owned=@(Get-WsusIndexDefinitions|Where-Object {$_.Table -ceq $r.T -and $_.Name -ceq $r.I}).Count -gt 0
            if(($owned -or ($cfg.AutoRemoveDuplicateIndexes -and $reference.Count -gt 0)) -and $write){
                $quote={param($n) '['+$n.Replace(']',']]')+']'}
                Invoke-Db ("DROP INDEX {0} ON {1}.{2}" -f (&$quote $r.I),(&$quote $r.S),(&$quote $r.T))
            }
            [pscustomobject]@{Table=$r.T;Retained=$indexes[0].I;Duplicate=$r.I;Owned=$owned;Removed=($write -and ($owned -or ($cfg.AutoRemoveDuplicateIndexes -and $reference.Count -gt 0)))}
        }
    }
}

function Remove-TestDetectoids {
    $ids=@(Invoke-Db ("SELECT DISTINCT u.UpdateID AS Id"+$detectoidFrom) -Rows)
    foreach($item in $ids){
        if($write){
            $sql="IF EXISTS(SELECT 1 $detectoidFrom AND u.UpdateID=@id) BEGIN DECLARE @rc int; EXEC @rc=dbo.spDeleteUpdateByUpdateID @id; IF @rc<>0 THROW 51000,'Detectoid deletion failed',1; END"
            Invoke-Db $sql @{id=[guid]$item.Id}
        }
    }
    $left=(Invoke-Db ("SELECT COUNT(DISTINCT u.UpdateID) AS N"+$detectoidFrom) -Rows).N
    if($write -and $left){throw "Verbleibende Test-Detectoids: $left"}
    [pscustomobject]@{Before=$ids.Count;Remaining=$left}
}

function Invoke-RowCleanup([string]$Table,[string]$Alias,[string]$Predicate,[long]$Maximum=[long]::MaxValue){
    $before=(Invoke-Db "SELECT COUNT_BIG(*) AS N FROM dbo.$Table $Alias WHERE $Predicate" -Rows).N
    $removed=0L
    if($write -and $before){
        $sql=@"
SET NOCOUNT ON;
DECLARE @removed bigint=0, @batchRows int, @affected int;
WHILE @removed < @maximum
BEGIN
    SET @batchRows=CASE WHEN @maximum-@removed < @batch THEN @maximum-@removed ELSE @batch END;
    DELETE TOP (@batchRows) $Alias FROM dbo.$Table $Alias WHERE $Predicate;
    SET @affected=@@ROWCOUNT;
    SET @removed+=@affected;
    IF @affected=0 BREAK;
END;
SELECT @removed AS Removed;
"@
        $removed=(Invoke-Db $sql @{batch=[int]$cfg.OrphanBatchSize;maximum=$Maximum} -Rows).Removed
    }
    [pscustomobject]@{Table=$Table;Candidates=$before;Planned=[math]::Min([long]$before,$Maximum);Removed=$removed;Maximum=$Maximum}
}

function Get-OsLabelModel {
    # Windows release-health build numbers. A server and a client may share a build.
    # Only a known build and SKU produce a replacement for the client's description.
    @'
SELECT d.TargetID, CASE WHEN platform.Family IS NOT NULL AND sku.Edition IS NOT NULL THEN
 CONCAT(platform.Family, CASE WHEN sku.Edition='' THEN '' ELSE ' '+sku.Edition END,
        CASE WHEN d.OldProductType=1 AND d.OSMajorVersion=10 THEN ' '+release.Tag ELSE '' END,
        CASE WHEN d.NewProductType IN(72,79,80,84,129,130,159,160) THEN ' (Evaluation)' ELSE '' END)
 END AS Label
FROM dbo.tbComputerTargetDetail d
OUTER APPLY (SELECT b.Tag FROM (VALUES
 (10240,'1507 RTM'),(10586,'1511'),(14393,'1607'),(15063,'1703'),(16299,'1709'),
 (17134,'1803'),(17763,'1809'),(18362,'1903'),(18363,'1909'),(19041,'2004'),
 (19042,'20H2'),(19043,'21H1'),(19044,'21H2'),(19045,'22H2'),(22000,'21H2'),
 (22621,'22H2'),(22631,'23H2'),(26100,'24H2'),(26200,'25H2'),(26300,'26H2'),(28000,'26H1')
 ) b(Build,Tag) WHERE b.Build=d.OSBuildNumber) release
CROSS APPLY (SELECT CASE
 WHEN d.OldProductType IN(2,3) THEN CASE
  WHEN d.OSMajorVersion=6 THEN CASE d.OSMinorVersion WHEN 0 THEN 'Windows Server 2008'
   WHEN 1 THEN 'Windows Server 2008 R2' WHEN 2 THEN 'Windows Server 2012' WHEN 3 THEN 'Windows Server 2012 R2' END
  WHEN d.OSMajorVersion=10 THEN CASE d.OSBuildNumber WHEN 14393 THEN 'Windows Server 2016'
   WHEN 17763 THEN 'Windows Server 2019' WHEN 20348 THEN 'Windows Server 2022' WHEN 26100 THEN 'Windows Server 2025'
   WHEN 16299 THEN 'Windows Server, version 1709' WHEN 17134 THEN 'Windows Server, version 1803'
   WHEN 18362 THEN 'Windows Server, version 1903' WHEN 18363 THEN 'Windows Server, version 1909'
   WHEN 19041 THEN 'Windows Server, version 2004' WHEN 19042 THEN 'Windows Server, version 20H2'
   WHEN 25398 THEN 'Windows Server, version 23H2' END END
 WHEN d.OldProductType=1 THEN CASE
  WHEN d.OSMajorVersion=10 AND release.Tag IS NOT NULL THEN CASE WHEN d.OSBuildNumber>=22000 THEN 'Windows 11' ELSE 'Windows 10' END
  WHEN d.OSMajorVersion=6 THEN CASE d.OSMinorVersion WHEN 0 THEN 'Windows Vista' WHEN 1 THEN 'Windows 7'
   WHEN 2 THEN 'Windows 8' WHEN 3 THEN 'Windows 8.1' END
  WHEN d.OSMajorVersion=5 THEN CASE d.OSMinorVersion WHEN 1 THEN 'Windows XP' WHEN 2 THEN 'Windows XP (x64)' END END END AS Family
 ) base
CROSS APPLY (SELECT CASE WHEN base.Family IS NULL THEN NULL
 WHEN d.OldProductType IN(2,3) AND d.NewProductType=42 THEN REPLACE(base.Family,'Windows Server','Microsoft Hyper-V Server')
 WHEN d.NewProductType IN(135,136) AND d.OSBuildNumber>17763 AND d.OldProductType=1 THEN 'Windows'
 ELSE base.Family END AS Family) platform
CROSS APPLY (SELECT CASE d.NewProductType
 WHEN 1 THEN 'Ultimate' WHEN 2 THEN 'Home Basic' WHEN 3 THEN 'Home Premium' WHEN 4 THEN 'Enterprise'
 WHEN 5 THEN 'Home Basic N' WHEN 7 THEN 'Standard' WHEN 8 THEN 'Datacenter' WHEN 9 THEN 'Small Business'
 WHEN 12 THEN 'Datacenter Core' WHEN 13 THEN 'Standard Core' WHEN 14 THEN 'Enterprise' WHEN 27 THEN 'Enterprise N'
 WHEN 33 THEN 'Foundation' WHEN 42 THEN '' WHEN 48 THEN 'Pro' WHEN 49 THEN 'Pro N' WHEN 50 THEN 'Essentials'
 WHEN 72 THEN 'Enterprise' WHEN 79 THEN 'Standard' WHEN 80 THEN 'Datacenter' WHEN 84 THEN 'Enterprise N'
 WHEN 98 THEN 'Home N' WHEN 99 THEN 'Home China' WHEN 100 THEN 'Home Single Language' WHEN 101 THEN 'Home'
 WHEN 111 THEN 'Home' WHEN 119 THEN 'Team' WHEN 121 THEN 'Education' WHEN 122 THEN 'Education N' WHEN 123 THEN 'IoT Core'
 WHEN 125 THEN CASE WHEN d.OSBuildNumber IN(10240,14393) THEN 'Enterprise LTSB' ELSE 'Enterprise LTSC' END
 WHEN 126 THEN CASE WHEN d.OSBuildNumber IN(10240,14393) THEN 'Enterprise N LTSB' ELSE 'Enterprise N LTSC' END
 WHEN 129 THEN CASE WHEN d.OSBuildNumber IN(10240,14393) THEN 'Enterprise LTSB' ELSE 'Enterprise LTSC' END
 WHEN 130 THEN CASE WHEN d.OSBuildNumber IN(10240,14393) THEN 'Enterprise LTSB N' ELSE 'Enterprise LTSC N' END
 WHEN 131 THEN 'IoT Core Commercial' WHEN 135 THEN 'Holographic' WHEN 136 THEN 'Holographic Business'
 WHEN 138 THEN 'Pro Single Language' WHEN 139 THEN 'Pro China' WHEN 159 THEN 'Datacenter Core' WHEN 160 THEN 'Standard Core'
 WHEN 161 THEN 'Pro for Workstations' WHEN 162 THEN 'Pro N for Workstations' WHEN 164 THEN 'Pro Education'
 WHEN 165 THEN 'Pro Education N' WHEN 171 THEN 'Enterprise G' WHEN 172 THEN 'Enterprise G N' WHEN 178 THEN 'S'
 WHEN 179 THEN 'S N' WHEN 188 THEN 'IoT Enterprise' WHEN 191 THEN 'IoT Enterprise LTSC' WHEN 202 THEN 'SE N'
 WHEN 203 THEN 'SE' END AS Edition) sku
'@
}

function Update-OsLabels {
    $other=Invoke-Db "SELECT name FROM sys.triggers WHERE parent_id=OBJECT_ID('dbo.tbComputerTargetDetail') AND is_disabled=0 AND name LIKE N'AJTek%'" -Rows
    if($other -and $write){throw 'Bestehender OS-Trigger aktiv. Fuer die einmalige Abloesung First -Apply -TakeOver nach Aufgabenuebernahme verwenden.'}
    $model=Get-OsLabelModel
    $delta=" FROM dbo.tbComputerTargetDetail t JOIN ($model) v ON v.TargetID=t.TargetID WHERE v.Label IS NOT NULL AND ISNULL(t.OSDescription,'')<>v.Label"
    $details='t.TargetID, t.OSBuildNumber AS Build, t.OSDescription AS OldDescription, v.Label AS NewDescription'
    $changes=@()
    if(!$write){$changes=@(Invoke-Db "SELECT (SELECT c.FullDomainName FROM dbo.tbComputerTarget c WHERE c.TargetID=t.TargetID) AS FullDomainName,$details $delta ORDER BY t.TargetID" -Rows)}
    if($write){
      $ownTransaction=((Invoke-Db 'SELECT @@TRANCOUNT AS N' -Rows).N -eq 0)
      if($ownTransaction){Invoke-Db 'SET XACT_ABORT ON; BEGIN TRANSACTION;'}
      try{
        if($cfg.InstallOsTrigger){
            $existing=Invoke-Db "SELECT parent_id AS ParentId, OBJECT_ID('dbo.tbComputerTargetDetail') AS ExpectedParent FROM sys.triggers WHERE object_id=OBJECT_ID('dbo.WsusMaintenance_WsusOsLabel')" -Rows
            if($existing -and $existing.ParentId -ne $existing.ExpectedParent){throw 'OS-Trigger gehoert zu einer anderen Tabelle'}
            $verb=if($existing){'ALTER'}else{'CREATE'}
            $occupied=Invoke-Db "SELECT name FROM sys.triggers WHERE parent_id=OBJECT_ID('dbo.tbComputerTargetDetail') AND name<>N'WsusMaintenance_WsusOsLabel' AND OBJECTPROPERTY(object_id,'ExecIsLastUpdateTrigger')=1" -Rows
            if($occupied){throw "Letzter UPDATE-Trigger bereits belegt: $($occupied.name)"}
            $trigger="$verb TRIGGER dbo.WsusMaintenance_WsusOsLabel ON dbo.tbComputerTargetDetail AFTER INSERT,UPDATE AS BEGIN IF ROWCOUNT_BIG()=0 OR TRIGGER_NESTLEVEL(OBJECT_ID('dbo.WsusMaintenance_WsusOsLabel'),'AFTER','DML')>1 RETURN; SET NOCOUNT ON; UPDATE t SET OSDescription=v.Label $delta AND EXISTS(SELECT 1 FROM inserted i WHERE i.TargetID=t.TargetID); END"
            Invoke-Db $trigger
            Invoke-Db "ENABLE TRIGGER dbo.WsusMaintenance_WsusOsLabel ON dbo.tbComputerTargetDetail; EXEC sys.sp_settriggerorder @triggername=N'dbo.WsusMaintenance_WsusOsLabel',@order=N'Last',@stmttype=N'UPDATE';"
        }
        # OUTPUT INTO is required on a table with an enabled DML trigger.
        $changes=@(Invoke-Db "DECLARE @changed TABLE(TargetID int,Build int,OldDescription nvarchar(256),NewDescription nvarchar(256));
          UPDATE t SET OSDescription=v.Label OUTPUT inserted.TargetID,inserted.OSBuildNumber,deleted.OSDescription,inserted.OSDescription INTO @changed $delta;
          SELECT a.*,c.FullDomainName FROM @changed a LEFT JOIN dbo.tbComputerTarget c ON c.TargetID=a.TargetID ORDER BY c.FullDomainName" -Rows)
        if($ownTransaction){Invoke-Db 'COMMIT TRANSACTION;'}
      }catch{
        if($ownTransaction){Invoke-Db 'IF @@TRANCOUNT>0 ROLLBACK TRANSACTION;'}
        throw
      }
    }
    [pscustomobject]@{Candidates=$changes.Count;Changes=$changes;TriggerRequested=$cfg.InstallOsTrigger;ExistingVendorTriggers=@($other|ForEach-Object name)}
}

function Resize-SusDatabase {
    $rows=@(Invoke-Db "SELECT file_id AS Id,name AS LogicalName,type_desc AS Kind,size/128.0 AS MB,FILEPROPERTY(name,'SpaceUsed')/128.0 AS UsedMB FROM sys.database_files" -Rows)
    foreach($r in $rows){
        $before=$r.MB
        $iterations=0
        $target=$null
        while($null -ne $r.UsedMB -and $r.MB -gt $r.UsedMB){
            $target=[int][Math]::Ceiling($r.MB-($r.MB-$r.UsedMB)*$cfg.ShrinkPercent/100)
            if(!$write -or $target -lt 1 -or $target -ge $r.MB){break}
            $previous=$r.MB
            Invoke-Db ("DBCC SHRINKFILE ({0},{1}) WITH NO_INFOMSGS" -f [int]$r.Id,$target)
            $iterations++
            $r=Invoke-Db "SELECT file_id AS Id,name AS LogicalName,size/128.0 AS MB,FILEPROPERTY(name,'SpaceUsed')/128.0 AS UsedMB FROM sys.database_files WHERE file_id=@id" @{id=[int]$r.Id} -Rows
            if(!$r -or $r.MB -ge $previous){break}
            Start-Sleep -Seconds 1
        }
        [pscustomobject]@{File=$r.LogicalName;BeforeMB=$before;LastTargetMB=$target;AfterMB=$r.MB;Iterations=$iterations}
    }
}

function Repair-DriverRevision([int]$Revision,[guid]$Id) {
    # Transaction-scoped helper in SUSDB preserves the server's own dependency checks.
    if(!$write -or !$script:verifiedBackup){throw 'Treiberrevision: verifizierte Sicherung erforderlich'}
    $def=(Invoke-Db "SELECT OBJECT_DEFINITION(OBJECT_ID('dbo.spDeleteRevision')) AS D" -Rows).D
    $header='(?im)^\s*CREATE\s+(?:OR\s+ALTER\s+)?PROC(?:EDURE)?\s+(?:\[dbo\]|dbo)\.(?:\[spDeleteRevision\]|spDeleteRevision)\s+@revisionID\s+INT\s+AS\b'
    $join='(?i)\bINNER\s+JOIN\s+dbo\.tbProperty\s+ON\s+dbo\.tbRevision\.RevisionID\s*=\s*dbo\.tbProperty\.RevisionID\b'
    if([regex]::Matches($def,$header).Count -ne 1 -or [regex]::Matches($def,$join).Count -ne 1){throw 'Unbekannte Definition von spDeleteRevision. Keine automatische Aenderung.'}
    $temp=[regex]::Replace([regex]::Replace($def,$join,'LEFT JOIN dbo.tbProperty ON dbo.tbRevision.RevisionID=dbo.tbProperty.RevisionID'),$header,'CREATE PROCEDURE dbo.WsusMaintenance_RepairOneDriverRevision @revisionID INT AS')
    $typeAssignment='(?i)(@updateType\s*=\s*)dbo\.tbProperty\.UpdateType\b'
    if([regex]::Matches($temp,$typeAssignment).Count -ne 1){throw 'Unbekannte Typzuweisung der Treiberrevision'}
    $temp=[regex]::Replace($temp,$typeAssignment,{param($m) $m.Groups[1].Value+"CONVERT(uniqueidentifier,'D2CB599A-FA9F-4AE9-B346-94AD54EE0629')"})
    Invoke-Db @'
SET XACT_ABORT ON;
BEGIN TRY
BEGIN TRAN;
IF NOT EXISTS(SELECT 1 FROM dbo.tbRevision r WITH(UPDLOCK,HOLDLOCK)
 JOIN dbo.tbUpdate u WITH(UPDLOCK,HOLDLOCK) ON u.LocalUpdateID=r.LocalUpdateID
 WHERE r.RevisionID=@rev AND u.UpdateID=@id AND u.UpdateTypeID='D2CB599A-FA9F-4AE9-B346-94AD54EE0629'
 AND NOT EXISTS(SELECT 1 FROM dbo.tbProperty p WITH(HOLDLOCK) WHERE p.RevisionID=r.RevisionID))
 THROW 51000,'No matching broken driver revision',1;
IF OBJECT_ID('dbo.WsusMaintenance_RepairOneDriverRevision') IS NOT NULL THROW 51000,'Helper already exists',1;
EXEC sys.sp_executesql @definition;
DECLARE @rc int; EXEC @rc=dbo.WsusMaintenance_RepairOneDriverRevision @revisionID=@rev;
IF @rc<>0 OR EXISTS(SELECT 1 FROM dbo.tbRevision WHERE RevisionID=@rev) THROW 51000,'Revision repair incomplete',1;
DROP PROCEDURE dbo.WsusMaintenance_RepairOneDriverRevision;
COMMIT;
END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; THROW; END CATCH;
'@ @{rev=$Revision;id=$Id;definition=$temp}
}
