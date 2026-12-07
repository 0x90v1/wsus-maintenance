# WSUS Maintenance

Maintain a standalone HTTPS WSUS server and its local Windows Internal Database (WID) with Windows PowerShell. The installer audits the site. The operator chooses when to enable live maintenance and which update families may be declined.

[Quick start](#quick-start) · [Prerequisites](#prerequisites) · [Configuration](#configuration) · [Modes and parameters](#modes-and-parameters) · [Tool reference](#tool-reference) · [Reports and troubleshooting](#reports-and-troubleshooting) · [Upgrading](#upgrading) · [Version history](#version-history)

## Quick start

On the WSUS server, open **64-bit Windows PowerShell 5.1** in the extracted package directory. This first command validates the package and configuration and prints an installation plan. On a fresh site it prompts for settings. It exits before copying files, creating directories, running tests or an audit, or registering a task.

```powershell
.\Install-WsusMaintenance.ps1 -WhatIf
```

Run the installer again from an elevated shell to install. On a fresh site, enter the settings again. This copies and verifies the package, runs the offline tests, then performs an audit against WSUS and writes reports. Register the task separately after reviewing the audit.

```powershell
.\Install-WsusMaintenance.ps1
Set-Location (Join-Path $env:ProgramFiles 'WSUS Wartung')
.\Get-WsusLog.ps1 | Select-Object -First 1 StartUTC, Mode, Period, State, Warnings, Path
.\Invoke-Wsus.ps1 -Mode InstallTask
.\Invoke-Wsus.ps1 -Mode InstallTask -Apply
.\Invoke-Wsus.ps1 -Mode Tools -Tool TaskInfo
```

The task `WSUS Wartung` runs `Invoke-Wsus.ps1 -Mode Scheduled -Apply` as SYSTEM by default. It starts when available after a missed trigger and ignores overlapping starts. Direct runs and the installer share a named mutex.

## Prerequisites

- Run locally on Windows Server with WSUS installed, an HTTPS endpoint and certificate, IIS (including `WsusPool`), and `SUSDB` on the local `MICROSOFT##WID` instance. The code specifies no minimum Windows Server release. It requires the Desktop edition of PowerShell, a 64-bit process and the `UpdateServices`, `WebAdministration` and `ScheduledTasks` modules.
- Install as a local administrator. The runtime identity needs access to WSUS, IIS, the protected installation and log directories, and integrated SQL permissions for the selected operations. Live task registration and writing the Application event source require corresponding local rights. WID's service account needs write access to the backup directory, including when that directory already exists.
- `HostName` must match the local computer. The script checks the database instance and database name, connects to `Fqdn:TlsPort` with `-UseSsl` for WSUS API operations, and verifies the server name returned. There is no remote target parameter or configurable full SQL Server connection. Live WSUS API operations reject a replica. The package provides no Configuration Manager software update point coordination.

## Configuration

On installation, an explicit `-ConfigPath` takes precedence over installed `Wartung.json`. If neither exists, the wizard builds a configuration from [Wartung.example.json](Wartung.example.json). A fresh `-NonInteractive` install requires `-ConfigPath`. At runtime, the entry point always reads `Wartung.json` beside the scripts.

| Decision | Wizard and configuration behavior |
|---|---|
| Host and schedule | The wizard detects `HostName` and asks for the certificate DNS name, port (8531), local task time (08:00) and first calendar month (current month). The template uses day 1 and quarter months 1, 4, 7 and 10. |
| Decline policy | The wizard and public template start with all custom filters off. The wizard sets a 30-day supersedence age and requires an approved successor for superseded upgrades. The template retains zero-day thresholds and disables the successor requirement. Review these settings before opting into supersedence rules. |
| Approval and deletion | New settings protect approved updates from custom declines. Native expired and superseded declines and first-run bulk driver deletion default to off. Other cleanup steps still run. `ProtectedKB` and `ExcludeUpgradesFromDelete` govern direct API deletion. |
| Backup and database | Choose a separate local `BackupDirectory`. The wizard suggests two verified generations, the template one. Configure `SqlTimeoutSeconds`, orphan frequency and batch limits, duplicate-index policy, and shrink frequency and percentage for the site. |
| Clients and IIS | Template defaults include `ComputerDays=180`, `IncludeDownstream=true`, `SyncHistoryDays=14` and `IisLogDays=7`. Client checks use 24 hours for recent contact, 72 hours for report age and 120 seconds for IIS correlation. `RenameComputers` and `InstallOsTrigger` govern recognized OS descriptions. |
| Monitoring | The wizard defaults to EventLog with `Mail.Provider` set to `Off`. Optional EventLog+SMTP asks for relay, sender, recipients and frequency. The package also supports MailKit, Graph and Gmail. User-bound credentials require the same Windows identity at runtime. |

For unattended deployment, prepare a private `site.json` from the template with the actual host, endpoint, calendar start and backup directory. The second command installs and registers a live task with that file's rules.

For example, set `Filters.Preview` to `true` in the private JSON file to select preview updates. Install with the reviewed configuration before registering the task. From the installed directory run `.\Invoke-Wsus.ps1 -Mode Tools -Tool Declines` and inspect the update titles and reasons in the generated journal. Both this command and `.\Invoke-Wsus.ps1 -Mode Daily` preview their respective rule sets when invoked without `-Apply`.

```powershell
.\Install-WsusMaintenance.ps1 -ConfigPath .\site.json -NonInteractive -WhatIf
.\Install-WsusMaintenance.ps1 -ConfigPath .\site.json -NonInteractive -RegisterTask
```

## Modes and parameters

**Preview semantics differ between scripts.** The installer exits at its `ShouldProcess` check with `-WhatIf`. The maintenance entry point defaults to `Audit`. Without `-Apply`, or with `-Apply -WhatIf`, it can still create the protected `Logs` directory, acquire the mutex, query live services and write JSON, HTML and requested exports. `CheckDB` performs its database consistency check even in preview. `Audit` always previews. Live routine runs can start WID or the pool and temporarily pause synchronization.

| Mode | Scope |
|---|---|
| `Audit` | Preview the period selected by the calendar. Optionally simulate a missed month or quarter. |
| `Daily` | Check system and client reporting health, apply eligible decline rules, prune sync history and inactive registrations, run native cleanup, maintain indexes and statistics, and record database metrics. Configured OS labeling and orphan cleanup can also run. |
| `First` | Include common and monthly operations plus SQL optimizations. Enabling `FirstDriverCleanup` can delete eligible drivers that are still approved. |
| `Monthly` | Include verified backup, duplicate-index checks, monthly decline rules, new category inventory and IIS log retention. Shrink and orphan work follow configuration. |
| `Quarterly` | Include monthly work and directly delete eligible declined drivers and updates. |
| `Scheduled` | Select the oldest due month or quarter, otherwise daily. One run catches up one period. A completed quarter covers its month. |
| `Tools` | Run one tool. Standalone `Declines` evaluates the monthly rule set. |
| `InstallTask` / `RemoveTask` | Preview registration or removal. Apply to register or unregister the task. |

**What cleanup changes.** Declining sets the WSUS approval state. The native cleanup wizard can remove obsolete updates, compress revisions and delete unneeded content files. `DeclinedFiles` and `Drivers` delete eligible update records through the WSUS API. `CleanEsdFiles` deletes unreferenced ESD metadata in SUSDB. Other database tools may change indexes, procedures, triggers or rows. Applied steps can commit independently. Database recovery requires a separately managed restore.

### Maintenance entry point

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `-Mode` | String | No | `Audit` | One of the modes above. |
| `-Tool` | String | No | `Health` | Select a tool in `Tools` mode. Valid names are listed below. |
| `-Apply` | Switch | No | Off | Request live execution outside `Audit`. Supports `-WhatIf` and `-Confirm`. |
| `-Setting` | String | By tool | Unset | Setting name, MIME extension or credential kind. |
| `-Value` | String | By tool | Unset | Desired setting value or MIME type for a live setter. |
| `-ProductId` | Guid | `RemoveProduct` | Unset | Exact WSUS product category GUID. |
| `-UpdateId` | Guid | By tool | Unset | Target for `FixNonDssUpdate` or a live `BrokenRevisions` repair. |
| `-RevisionId` | Int32 | Live `BrokenRevisions` | 0 | Positive revision ID for the supplied update. |
| `-TaskCredential` | PSCredential | No | SYSTEM for task registration | Alternate task identity for `InstallTask`. |
| `-TakeOver` | Switch | No | Off | Allows `InstallTask` to disable the recognized predecessor, or `First` / `OsLabels` to take over the legacy OS-label trigger when applied. |
| `-AllowDataLoss` | Switch | No | Off | Selects `REPAIR_ALLOW_DATA_LOSS` for `RepairDB`. Default live repair uses `REPAIR_REBUILD`. |
| `-ReportId` | String | `ResendReport` | Unset | Existing local run ID, with matching host and journal header. |
| `-ExportFormat` | String | No | `HTML` | `HTML`, `Text` or `PDF`. Text and PDF add a file to the standard JSON and HTML pair. |
| `-SimulateMissed` | String | No | Unset | `Monthly` or `Quarterly`. Requires `Audit` without `-Apply`. |

### Installer and journal reader

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| Installer `-ConfigPath` | String | Fresh unattended install | Unset | Supply a complete site configuration. On upgrade this explicitly replaces the installed file. |
| Installer `-RegisterTask` | Switch | No | Off | Register the task after a successful audit. |
| Installer `-NonInteractive` | Switch | No | Off | Skip the setup wizard and use supplied or installed settings. |
| Reader `-Path` | String | No | `Logs` beside the reader | Directory containing run-ID JSON files. |
| Reader `-Since` | DateTimeOffset | No | `DateTimeOffset.MinValue` | Include runs starting at or after this instant. |
| Reader `-Mode` | String | No | Unset | Filter by recorded mode, such as `Scheduled`. |
| Reader `-LiveOnly` | Switch | No | Off | Select journals with `Apply=true`. |
| Reader `-ProblemsOnly` | Switch | No | Off | Select warnings, failures, interrupted runs and read errors. Unreadable journals remain visible through filters. |

## Tool reference

Use `.\Invoke-Wsus.ps1 -Mode Tools -Tool <name>`. The helper column identifies where to inspect each operation. These examples read client records and IIS configuration, simulate calendar catch-up, and explicitly create a verified backup.

```powershell
.\Invoke-Wsus.ps1 -Mode Tools -Tool ClientReports
.\Invoke-Wsus.ps1 -Mode Tools -Tool GetSetting -Setting QueueLength
.\Invoke-Wsus.ps1 -Mode Audit -SimulateMissed Quarterly
.\Invoke-Wsus.ps1 -Mode Tools -Tool Backup -Apply
```

| Tool | Effect | Helper or API |
|---|---|---|
| `Health` | Inspect TLS, IIS pool and runtime settings, MIME, SelfUpdate, content paths, share/NTFS access, client policy and database indicators. Routine modes also correlate client reports with IIS POSTs. | `Get-Health`, `Get-WsusReportingHealth` |
| `ClientReports` | List registered clients, OS descriptions, last sync and last status report. | `GetComputerTargets` |
| `Computers` | List or prune registrations older than `ComputerDays` by last sync. | `Remove-InactiveComputer` |
| `OsData` | Read OS version, build, role and description. | `Invoke-Db` |
| `OsLabels` | Update recognized OS labels and handle configured trigger installation. | `Update-OsLabels`, `Switch-OsLabelTrigger` |
| `RemoveOsTrigger` | Drop the package OS-label trigger. | `Invoke-Db` |
| `ResetOsLabels` | Drop the trigger and clear stored OS descriptions. | `Invoke-Db` |
| `StartServices` | Start WID, WSUS and the application pool. | `Start-Service`, `Start-WebAppPool` |
| `StartSync` | Start upstream synchronization. | `StartSynchronization` |
| `StopSync` | Request an upstream synchronization stop. | `StopSynchronization` |
| `TaskInfo` | Read task result, last run and next trigger. | `Get-ScheduledTaskInfo` |
| `ListTools` | List accepted tool names. | `Get-Command` |
| `Products` | List recently arrived products and classifications. | `Get-NewCategories` |
| `RemoveProduct` | Remove one product category and its related category records. | `Remove-ProductById` |
| `Declines` | Evaluate custom rules, record reasons and decline matches when applied. | `Invoke-Declines`, `Get-DeclineReasons` |
| `Cleanup` | Run enabled native cleanup operations and record results per operation. | `Invoke-Wizard` |
| `ObsoleteUpdates` | Clean obsolete updates. | `Invoke-Wizard` |
| `CompressRevisions` | Compress update revisions. | `Invoke-Wizard` |
| `DeclinedFiles` | Delete eligible declined update records. | `Remove-Declined` |
| `Drivers` | Delete eligible declined driver updates. | `Remove-Declined` |
| `Detectoids` | Count or remove revisions matching the test-detectoid criteria. | `Remove-TestDetectoids` |
| `Orphans` | Count or remove prerequisite dependencies with missing revisions. | `Invoke-RowCleanup` |
| `NonDssGroups` | Clean matching non-DSS deployment rows. | `Invoke-RowCleanup` |
| `FixNonDssUpdate` | Inspect one update. Live mode verifies the specific obsolete-update deletion fault before applying a block deployment. | `Invoke-Db` |
| `BrokenRevisions` | List revisions missing a property row or repair one identified revision. | `Repair-DriverRevision` |
| `LegacyEsd` | Identify encrypted or selected legacy ESD records without a decryption key. | `Invoke-Db` |
| `CleanEsdFiles` | Remove orphaned ESD metadata with no revision reference. | `Invoke-Db` |
| `SyncHistory` | Prune selected old synchronization events. | `Remove-SyncHistory` |
| `Backup` | Create a `COPY_ONLY` backup with checksums, run `RESTORE VERIFYONLY` and apply retention to matching package backups. | `Backup-SusDatabase` |
| `Statistics` | Report catalog counts and allocated database space. | `Get-Stats` |
| `CheckDB` | Execute `DBCC CHECKDB` and fail on reported consistency findings. | `Test-SusDatabase` |
| `RepairDB` | Use a verified backup, disconnect existing database sessions, attempt repair, restore multi-user access and recheck. | `Repair-SusDatabase` |
| `Reindex` | Reorganize or rebuild qualifying indexes and update statistics. | `Update-SqlIndexes` |
| `Optimize` | Check seven index definitions and known fixes for `spDeleteUpdate` and `spDeleteRevision`. | `Install-SqlOptimization` |
| `DuplicateIndexes` | Compare index definitions, storage and options. Apply the configured duplicate-removal policy. | `Find-DuplicateIndexes` |
| `RemoveOwnIndexes` | Drop indexes defined by this package. | `Remove-WsusIndexes` |
| `Shrink` | Shrink eligible database files in steps and check progress. | `Resize-SusDatabase` |
| `IisLogs` | Measure or prune old W3C logs for the WSUS IIS site. | `Remove-OldIisLogs` |
| `GetSetting` | Read one supported setting. | `Get-IisSetting` |
| `SetSetting` | Set a supported value and read it back. | `Get-IisSetting` |
| `SetMime` | Set a Content MIME mapping using `-Setting` for the extension and `-Value` for the MIME type. | `Set-WsusMime` |
| `RemoveMime` | Remove the mapping named by `-Setting`. | `Set-WsusMime` |
| `ResetEsd` | Set `.esd` to `application/vnd.ms-cab-compressed`. | `Set-WsusMime` |
| `TestMail` | Send a test message through the configured provider when enabled and applied. | `Send-ReportMail` |
| `ResendReport` | Send a saved report and clear its pending marker after the send call returns. | `Format-QueuedReport`, `Send-ReportMail` |
| `SaveMailCredential` | Store a user-bound credential. `-Setting` accepts `SMTP`, `GmailRefreshToken` or `GmailClientSecret`. | `Get-Credential`, `Export-Clixml` |
| `GraphCertificate` | Create a non-exportable machine certificate for a separately configured Graph application. | `New-SelfSignedCertificate` |
| `GmailAuthorize` | Perform interactive OAuth authorization with PKCE. | `Initialize-GmailAuthorization` |
| `Retire` | Remove the package task, OS trigger and indexes. Reports and backups remain available. | `Remove-WsusIndexes`, `Unregister-ScheduledTask` |

**Supported `-Setting` names for `GetSetting` and `SetSetting`**

- Pool: `Memory`, `IdleTimeout`, `LimitInterval`, `QueueLength`, `AutoStart`, `PingEnabled`, `RegularTimeInterval`, `LoadBalancerCapabilities`, `RapidFailProtection`, `FailureInterval`, `MaximumFailures`.
- IIS runtime and ClientWebService: `ExecutionTimeout`, `MaxRequestLength`, `MaxInstalledPrerequisites`, `MaxCachedUpdates`.
- Runtime and downloads: `StrongCrypto` (0 or 1), `MaxSimultaneousFileDownloads` (positive integer).

## Reports and troubleshooting

Look in `%ProgramFiles%\WSUS Wartung\Logs` for `<run-id>.json` and `<run-id>.html`. The journal records UTC times, mode, period, applied changes, step results and errors. The entry point prints the state and journal path on normal completion. Startup errors such as an invalid configuration can occur before a journal exists.

```powershell
.\Get-WsusLog.ps1 -Mode Scheduled -LiveOnly | Select-Object -First 10
.\Get-WsusLog.ps1 -Since (Get-Date).AddDays(-7) -ProblemsOnly |
    Select-Object StartUTC, Mode, Period, State, Warnings, Error, Path
```

| Observation | What to check |
|---|---|
| `Preview` | The requested inspection finished. Review proposed changes, warnings and scope before applying. |
| `Completed` | Check `Apply`, `EndUTC`, step states and warnings. A completed run can still flag stale clients, failed IIS requests or an upstream sync problem. |
| `Running` without an end time | Check the scheduled task and the last journaled step. An interrupted process may have completed earlier steps. |
| `Failed` or `MailFailed` | Read the failed step and the top-level `Error`, `SyncError`, `MailError` and `FinalizationError`. `MaintenanceCompletedUTC` can record completed monthly or quarterly work even if delivery subsequently fails. |
| `ReadError` | The reader could not validate or parse the journal. Inspect the exact file and permissions. |
| Missing scheduled run | Check `TaskInfo`, the task identity, its action and working directory, and the Application log. The script throws on failure and defines no custom exit-code mapping. Check the scheduler result together with the matching journal. |

Live routine runs emit Windows **Application** events from `WSUS Maintenance`. Event `4100` marks the start, `4101` completion (possibly with warnings) and `4102` failure. In Splunk, correlate the host and run ID. Monitor failed and missing scheduled completions separately from native WSUS `SoftwareDistribution.log` errors or a missing service-log feed. Alert recipients and suppression belong in the monitoring system when script mail is off.

## Upgrading

Release ZIPs contain the installable files listed in [Package.psd1](Package.psd1). In Windows PowerShell, compare `Get-FileHash .\WSUS-Maintenance-v1.6.1.zip -Algorithm SHA256` with the accompanying `.sha256` file before extracting. Instructions for private security reports are in [SECURITY.md](SECURITY.md).

From an extracted package, this command preserves installed `Wartung.json` and the existing task, verifies the copied files, runs offline tests and performs a new audit.

```powershell
.\Install-WsusMaintenance.ps1 -NonInteractive
```

From 1.5, setup moves recognized run files, pending delivery markers and the historical import receipt into `Logs`. Keep the journals that establish completed months and quarters. Update any explicit reader `-Path` or external file collector that previously pointed at the script directory.

| Previous helper | Current helper |
|---|---|
| `Betrieb.ps1` | [WsusOperations.ps1](WsusOperations.ps1) |
| `Datenbank.ps1` | [WsusDatabase.ps1](WsusDatabase.ps1) |
| `Regeln.ps1` | [WsusRules.ps1](WsusRules.ps1) |
| `Pruefen.ps1` | [Test-WsusMaintenance.ps1](Test-WsusMaintenance.ps1) |

Update direct helper references. Setup retires matching, unmodified 1.5 helpers and warns about locally modified copies. The scheduled entry point remains [Invoke-Wsus.ps1](Invoke-Wsus.ps1). On older configurations, absent `NativeDeclineExpired`, `NativeDeclineSuperseded` or `FirstDriverCleanup` keys retain their enabled behavior. An absent `ProtectApprovedUpdates` retains the previous custom-decline policy. Set these keys explicitly to adopt the newer defaults.

## Version history

See the [changelog](CHANGELOG.md) for changes in each release.

## Project

Andreas Klaus maintains this project under the [MIT License](LICENSE). See [Contributing and releases](CONTRIBUTING.md) for the release process. The [installer](Install-WsusMaintenance.ps1), [journal reader](Get-WsusLog.ps1) and [version file](VERSION) are included in the package.
