# WSUS Maintenance

A PowerShell toolkit for maintaining a standalone, HTTPS-enabled Windows Server Update Services server backed by a local Windows Internal Database (WID). One scheduled task handles daily work and catches up missed monthly and quarterly maintenance. Every run leaves a machine-readable journal and a human-readable report.

[Quick start](#quick-start) · [Maintenance modes](#maintenance-modes) · [Tool reference](#tool-reference) · [Reports and monitoring](#reports-and-monitoring) · [Source map](#source-map)

## Quick start

Use **64-bit Windows PowerShell 5.1** on the WSUS server. The server needs the WSUS administration API and `UpdateServices` module, IIS with `WebAdministration`, and the local WID instance hosting `SUSDB`. The execution identity needs WSUS, IIS, WID, filesystem and task registration rights for the operations it runs.

1. Place the package files directly in **`%ProgramFiles%\WSUS Wartung`**. Scripts, the private configuration and reports share this flat directory. Set the owner to local Administrators or SYSTEM, restrict access to those identities, and give them full control. Keep the backup directory separate and writable by the WID service account.
2. On first installation, copy `Wartung.example.json` to `Wartung.json`. Set `HostName` to the local computer name, `Fqdn` to the WSUS HTTPS certificate name, `CalendarStartMonth` to the first month to maintain (`yyyy-MM`), and `BackupDirectory` to a local path. Review decline filters, protected KBs, languages and retention against your environment. The example contains active decline rules.
3. Run the offline checks and preview the maintenance. Inspect the generated report before registering the live task.

```powershell
Set-Location (Join-Path $env:ProgramFiles 'WSUS Wartung')
.\Pruefen.ps1
.\Invoke-Wsus.ps1 -Mode Audit
.\Get-WsusLog.ps1 | Select-Object -First 1 StartUTC, Period, State, Warnings, Path

# Inspect the task definition, then register it after reviewing the audit.
.\Invoke-Wsus.ps1 -Mode InstallTask
.\Invoke-Wsus.ps1 -Mode InstallTask -Apply
.\Invoke-Wsus.ps1 -Mode Tools -Tool TaskInfo
```

The installed task runs `Invoke-Wsus.ps1 -Mode Scheduled -Apply` as SYSTEM by default. It uses the installation directory as its working directory, starts when available after a missed trigger, and ignores an overlapping start. A named mutex also protects direct executions. On upgrades, preserve `Wartung.json` and the existing journals used by the calendar.

## Maintenance modes

Run `.\Invoke-Wsus.ps1 -Mode <mode>`. The default mode is `Audit`. An invocation without `-Apply` previews planned changes and still writes its own reports. `-WhatIf` also suppresses requested maintenance changes. The native cleanup wizard can report actual removal counts only when applied.

| Mode | What the command does | Main helper or entry point |
|---|---|---|
| `Audit` | Preview the period the calendar would select today. Add `-SimulateMissed Monthly` or `Quarterly` to exercise catch-up and retry decisions with simulated history. | `Get-WsusCalendarPlan`, `Invoke-Routine` |
| `First` | Run the common and monthly steps, apply SQL optimizations and perform first-time driver cleanup. **This can delete eligible driver updates that are still approved.** Review the preview before applying. | `Invoke-Routine`, `Install-SqlOptimization`, `Remove-Declined` |
| `Daily` | Run common maintenance and daily decline rules directly. | `Invoke-Routine` |
| `Monthly` | Add a verified backup, duplicate-index checks, monthly decline rules, new category inventory and IIS log retention. Perform shrink when due. | `Invoke-Routine`, `Backup-SusDatabase`, `Find-DuplicateIndexes` |
| `Quarterly` | Include the monthly scope and delete eligible declined drivers and updates. Direct invocations follow the configured shrink frequency. | `Invoke-Routine`, `Remove-Declined` |
| `Scheduled` | Select the earliest outstanding monthly or quarterly obligation, otherwise run daily maintenance. One invocation catches up at most one period. A completed quarter covers that month. | `Read-WsusCalendarHistory`, `Get-WsusCalendarPlan`, `Invoke-Routine` |
| `Tools` | Execute one tool from the reference below. Defaults to `Health`. | `Invoke-SelectedTool` |
| `InstallTask` | Inspect or register the daily task. `-TaskCredential` selects an alternate identity. `-TakeOver` permits disabling the recognized predecessor task during migration. | `Register-Maintenance` |
| `RemoveTask` | Inspect or unregister the maintenance task. | `Get-TaskExact`, `Unregister-ScheduledTask` |

### What a routine run covers

- **Service and synchronization health.** Check WID, the WSUS application pool, the last upstream synchronization and local disk space. A live run starts WID or the pool if required, pauses an active synchronization and requests its restart on exit.
- **Update catalog.** Apply the configured rules for supersedence, expiry, previews, beta, legacy products, OS versions, architectures, languages, Edge, Office, .NET and third-party updates. Matches include the rule reason in the journal. The native cleanup wizard separately handles superseded updates, expired updates, obsolete updates, revision compression and unneeded content files.
- **Clients and status reporting.** Prune inactive registrations using their last sync. Maintain OS labels for recognized build, role and edition combinations. Compare recent client contacts with status reports, parse IIS W3C ReportingWebService POSTs, distinguish failed requests, and correlate successful requests by IP and time. Ambiguous IP assignments are reported. No endpoint login is required.
- **Database and retention.** Reorganize or rebuild qualifying indexes, update SQL statistics, record catalog size and counts, prune selected sync history and process configured orphan cleanup. Monthly and quarterly steps add backup verification, duplicate detection and IIS log retention. First-time setup checks seven maintenance index definitions and two WSUS stored procedures.
- **IIS and content.** Inspect the HTTPS certificate and binding, application pool limits, rapid-fail protection, HTTP runtime limits, site logging, MIME mappings, SelfUpdate exposure, content directories, local share and NTFS permissions, and pool identity. Health findings are recorded individually. Use the specific tools below to change supported settings.
- **Calendar and evidence.** The configured start month, monthly due day, quarter months and successful journals determine the next scheduled period. Failed maintenance remains due. A separately recorded mail failure after completed maintenance can be distinguished from a failed catalog operation.

## Tool reference

Each first-column entry completes **`.\Invoke-Wsus.ps1 -Mode Tools -Tool`**. Replace variables with your selected identifiers or values. Commands that change data require `-Apply`. The implementation column points to the package function, PowerShell cmdlet or WSUS API method responsible for the operation. Use the entry script to obtain the connection checks, journaling and locking.

For a tool preview, run the same command without `-Apply`. Standalone `Declines` uses the monthly rule set. Use `-Mode Daily` without `-Apply` to inspect the daily set. For `CheckDB`, even a preview performs the read-only consistency check, which can take time on a large database.

```powershell
.\Invoke-Wsus.ps1 -Mode Tools -Tool ClientReports
.\Invoke-Wsus.ps1 -Mode Tools -Tool GetSetting -Setting QueueLength
.\Invoke-Wsus.ps1 -Mode Tools -Tool Backup -Apply
.\Invoke-Wsus.ps1 -Mode Audit -SimulateMissed Quarterly
```

### Server health and clients

| `-Tool` and arguments | Effect | Implementation |
|---|---|---|
| `Health` | Check IIS bindings and TLS expiry, WSUS services and pool settings, content paths, NTFS/share access, client policy and database health indicators. Full routine runs also perform the reporting-log correlation. | `Get-Health` |
| `ClientReports` | List computer names, reported OS descriptions, last synchronization and last status report. | `WSUS GetComputerTargets` |
| `Computers` | List or delete registrations whose last synchronization exceeds ComputerDays. IncludeDownstream controls the scope. | `Remove-InactiveComputer` |
| `OsData` | Read reported OS version, build, role and current description. | `Invoke-Db` |
| `OsLabels` | Preview or update recognized OS descriptions. Use `-TakeOver` with `-Apply` for the supported legacy trigger transition. | `Update-OsLabels`, `Switch-OsLabelTrigger` |
| `RemoveOsTrigger` | Drop the package’s OS-label trigger. | `Invoke-Db` |
| `ResetOsLabels` | Drop that trigger and clear existing OS descriptions across the target detail table. | `Invoke-Db` |
| `StartServices` | Start WID, the WSUS service and the WSUS application pool when applied. Return service status. | `Start-Service`, `Start-WebAppPool` |
| `StartSync` | Start upstream synchronization and return its state. | `StartSynchronization` |
| `StopSync` | Request a stop and return the synchronization state. | `StopSynchronization` |
| `TaskInfo` | Read last run time, task result and next scheduled run for the maintenance task. | `Get-TaskExact` |
| `ListTools` | List the tool names accepted by the installed entry point. | `Get-Command` |

### Catalog, cleanup and repairs

| `-Tool` and arguments | Effect | Implementation |
|---|---|---|
| `Products` | List products and classifications arriving within CategoryDays. | `Get-NewCategories` |
| `RemoveProduct -ProductId $productId` | Remove the selected product category and its related category records by GUID. | `Remove-ProductById` |
| `Declines` | Preview matching updates and reasons, or decline them using the configured rules. | `Invoke-Declines`, `Get-DeclineReasons` |
| `Cleanup` | Run each of the five native cleanup operations separately. Each operation records its result. | `Invoke-Wizard` |
| `ObsoleteUpdates` | Run only the obsolete-update cleanup operation. | `Invoke-Wizard` |
| `CompressRevisions` | Run only the revision compression operation. | `Invoke-Wizard` |
| `DeclinedFiles` | Delete eligible declined update records through the WSUS API. Upgrade and KB exclusions apply. | `Remove-Declined` |
| `Drivers` | Delete eligible declined driver updates. First-time maintenance considers all driver updates. | `Remove-Declined` |
| `Detectoids` | Identify or remove latest revisions matching the test-product detectoid criteria and recount. | `Remove-TestDetectoids` |
| `Orphans` | Count or remove prerequisite dependencies whose referenced revision is missing, with batch and total limits. | `Invoke-RowCleanup` |
| `NonDssGroups` | Clean deployment rows matching the non-DSS group predicate. | `Invoke-RowCleanup` |
| `FixNonDssUpdate -UpdateId $updateId` | Check one obsolete update for the specific non-DSS deletion failure and apply the corrective block deployment when matched. | `Invoke-Db` |
| `BrokenRevisions` | List revisions missing a property row. Targeted repair additionally requires `-RevisionId`, `-UpdateId` and `-Apply`. | `Repair-DriverRevision`, `Invoke-Db` |
| `LegacyEsd` | Report published encrypted files without a decryption key and selected legacy ESD build patterns. | `Invoke-Db` |
| `CleanEsdFiles` | Count or delete orphaned ESD file metadata with no revision reference. | `Invoke-Db` |
| `SyncHistory` | Prune selected old synchronization events from SUSDB according to SyncHistoryDays. | `Remove-SyncHistory` |

### SUSDB and SQL

| `-Tool` and arguments | Effect | Implementation |
|---|---|---|
| `Backup` | Make a COPY_ONLY full backup with CHECKSUM, run RESTORE VERIFYONLY, then apply KeepBackups to matching package backups. | `Backup-SusDatabase` |
| `Statistics` | Report update, client and revision counts plus allocated database space. | `Get-Stats` |
| `CheckDB` | Run DBCC CHECKDB and fail on reported consistency findings. | `Test-SusDatabase` |
| `RepairDB` | Enter single-user mode, run REPAIR_REBUILD, restore multi-user mode and recheck. `-AllowDataLoss` selects REPAIR_ALLOW_DATA_LOSS. | `Repair-SusDatabase` |
| `Reindex` | Reorganize or rebuild qualifying fragmented indexes and refresh SQL statistics. | `Update-SqlIndexes` |
| `Optimize` | Check seven index definitions and apply recognized performance or error-handling fixes to spDeleteUpdate and spDeleteRevision. | `Install-SqlOptimization` |
| `DuplicateIndexes` | Compare key and included columns, index options, storage and compression. Apply eligible duplicate removal under the configured ownership rules. | `Find-DuplicateIndexes` |
| `RemoveOwnIndexes` | Drop the package-defined indexes that exist. | `Remove-WsusIndexes` |
| `Shrink` | Shrink eligible database files in measured steps and stop when no progress occurs. | `Resize-SusDatabase` |

### IIS and content delivery

| `-Tool` and arguments | Effect | Implementation |
|---|---|---|
| `IisLogs` | Measure or prune old W3C files for the selected WSUS IIS site. | `Remove-OldIisLogs` |
| `GetSetting -Setting $name` | Read an IIS, .NET or WSUS setting from the list below. | `Get-IisSetting` |
| `SetSetting -Setting $name -Value $value` | Set the named value and read back its effective value. | `Get-IisSetting` |
| `SetMime -Setting '.msu' -Value 'application/octet-stream'` | Add or update a MIME mapping under the site's Content application. | `Set-WsusMime` |
| `RemoveMime -Setting '.msu'` | Remove the selected mapping. | `Set-WsusMime` |
| `ResetEsd` | Set the .esd mapping to application/vnd.ms-cab-compressed. | `Set-WsusMime` |

### Reports, optional mail and retirement

| `-Tool` and arguments | Effect | Implementation |
|---|---|---|
| `TestMail` | Test the configured mail transport when enabled. | `Send-ReportMail` |
| `ResendReport -ReportId $runId` | Resend a saved report for this host and clear its pending marker after successful delivery. | `Format-QueuedReport`, `Send-ReportMail` |
| `SaveMailCredential -Setting $kind` | Save a user-bound credential to the configured .clixml path. Accepted kinds are SMTP, GmailRefreshToken and GmailClientSecret. | `Get-Credential`, `Export-Clixml` |
| `GraphCertificate` | Create a non-exportable local machine certificate for a separately configured Graph application. | `New-SelfSignedCertificate` |
| `GmailAuthorize` | Perform interactive OAuth authorization with PKCE for the configured Gmail client. | `Initialize-GmailAuthorization` |
| `Retire` | Remove the task, package OS trigger and package indexes. Existing reports and backups remain available. | `Remove-WsusIndexes`, `Unregister-ScheduledTask` |

### Settings accepted by GetSetting and SetSetting

| Scope | Names |
|---|---|
| WsusPool | `Memory`, `IdleTimeout`, `LimitInterval`, `QueueLength`, `AutoStart`, `PingEnabled`, `RegularTimeInterval`, `LoadBalancerCapabilities`, `RapidFailProtection`, `FailureInterval`, `MaximumFailures` |
| IIS runtime and ClientWebService | `ExecutionTimeout`, `MaxRequestLength`, `MaxInstalledPrerequisites`, `MaxCachedUpdates` |
| Runtime and downloads | `StrongCrypto` (0 or 1), `MaxSimultaneousFileDownloads` (positive integer) |

### Configuration and recovery

| Configuration | What to choose |
|---|---|
| `TaskTime`, `MonthDay`, `QuarterMonths`, `CalendarStartMonth` | Local daily trigger time and calendar obligations. A scheduled quarter can include a monthly shrink when configured. |
| `Filters`, `Frequency`, `Languages`, `Office`, `Edge`, `DotNet` | Which updates may be declined and how often. Review approval and successor requirements and all supersedence age thresholds. |
| `ComputerDays`, `IncludeDownstream`, `SyncHistoryDays`, `IisLogDays`, `CategoryDays` | Eligibility and retention for computers, synchronization events, IIS logs and category reporting. |
| `ProtectedKB`, `ExcludeUpgradesFromDelete` | Exclusions for direct WSUS API update deletion. |
| `BackupDirectory`, `KeepBackups`, `SqlTimeoutSeconds` | Backup location, retained verified generations and SQL command timeout. Allow room for the next backup before retention runs. |
| `CleanOrphans`, `OrphanFrequency`, `OrphanBatchSize`, `OrphanMaxRows`, `ShrinkFrequency`, `ShrinkPercent`, `AutoRemoveDuplicateIndexes` | Database workload, batch size and eligible changes. |
| `RenameComputers`, `InstallOsTrigger` | Maintain the WSUS display description and optionally keep recognized OS labels current via the database trigger. |
| `TlsPort`, `Notifications`, `DetectoidAlert`, `ClientContactHours`, `ClientReportMaxAgeHours`, `ReportCorrelationSeconds` | Connection port, health checks, count and age thresholds, and IIS-to-WSUS time tolerance. |
| `Mail` | The example uses `Provider: Off`. Keep it off for monitoring-only notification. Optional transports are SMTP, MailKit, Microsoft Graph and Gmail. User-bound credentials require the same Windows identity at runtime. |

`Backup` verifies backup media with `RESTORE VERIFYONLY`. Recovery of catalog changes requires a separately managed database restore. Review `First`, `RemoveProduct`, `ResetOsLabels` and `RepairDB` individually before applying them. `RepairDB` can disconnect other database users, and explicitly selecting `-AllowDataLoss` changes the repair level.

## Reports and monitoring

Each run writes **`<run-id>.json` and `<run-id>.html`** alongside the scripts. The JSON journal is updated after each step and records UTC times, the selected period, whether changes were applied, detailed results, warnings and errors. A journal left in `Running` identifies the last recorded step after an interruption. `-ExportFormat Text` or `PDF` produces an additional file.

```powershell
.\Get-WsusLog.ps1 -LiveOnly -Mode Scheduled | Select-Object -First 10
.\Get-WsusLog.ps1 -Since (Get-Date).AddDays(-7) -ProblemsOnly |
    Select-Object StartUTC, Mode, Period, State, Warnings, Error, Path
```

The reader accepts `-Path` (default: the script directory), `-Since`, `-Mode`, `-LiveOnly` and `-ProblemsOnly`. Live routine modes also write structured messages to the Windows **Application** log under provider **WSUS Maintenance**:

| Event ID | Meaning |
|---|---|
| `4100` | A live maintenance run started. |
| `4101` | The run completed. Inspect the warnings array and event level for individual health findings. |
| `4102` | The run failed during maintenance, reporting or finalization. Inspect the run ID, failed step and error. |

A Splunk forwarder can collect the Application channel and the native WSUS `SoftwareDistribution.log`. Correlate by host and run ID. Monitor failures, overdue **Scheduled** completions, missing service logs, and native service errors. Maintain the expected host list independently so a silent host can trigger an alert. Saved searches, recipients and alert deployment are configured in the monitoring environment.

## Source map

| File | Role |
|---|---|
| [Invoke-Wsus.ps1](Invoke-Wsus.ps1) | Public entry point, mode and tool dispatch, task registration, WSUS API operations, journal lifecycle and report rendering. |
| [Regeln.ps1](Regeln.ps1) | Calendar history, catch-up logic, decline frequencies and classification of individual updates. |
| [Datenbank.ps1](Datenbank.ps1) | Parameterized SQL execution, backup, indexing, orphan and detectoid cleanup, driver repair and OS-label model. |
| [Betrieb.ps1](Betrieb.ps1) | Path and permission checks, IIS settings, client reporting evidence, retention and optional mail transports. |
| [Get-WsusLog.ps1](Get-WsusLog.ps1) | Read and filter saved journals, including warnings, errors and incomplete runs. |
| [Pruefen.ps1](Pruefen.ps1) | Offline regression suite for parsing, dispatch, calendar, filters, permissions, database safeguards and report formats. |
| [Wartung.example.json](Wartung.example.json) | Public configuration template. Runtime settings belong in the private `Wartung.json`. |
| [.gitignore](.gitignore) | Allowlist for publishable source files. Local configuration, reports, backup files and credential material stay outside Git. |

Maintained by Andreas Klaus.
