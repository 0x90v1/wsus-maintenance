# Changelog

## Unreleased

## 1.8.1 - 2026-12-18

### Fixed

- Wait up to five minutes for the shared lock on live routine runs. Record the wait in the JSON journal. Newly registered daily tasks retry three times at ten-minute intervals.
- Add an opt-in installer schedule refresh for existing standard SYSTEM tasks. Offset filtered approvals by five minutes from the daily task's quarter-hour phase, preserving the cutover and rule scope.
- Optionally record verified HTTP retries in the approval journal for monitoring. Include the last scan result in stale-client details.

## 1.8.0 - 2026-12-15

### Changed

- Use `WSUS Maintenance` for the installation directory and daily task, `Maintenance.json` for site settings and `Maintenance.example.json` for the template.
- Migrate previous installations in place. Preserve existing settings, logs, approval state and supported SYSTEM task schedules. Stop on conflicting destinations.
- Update the release checks and operator instructions for the English paths.

## 1.7.0 - 2026-12-15

### Added

- Provide an opt-in approval command for new synchronized updates. Exclude Preview and Beta releases before granting installation approval, preserve existing decisions and journal each run.

## 1.6.2 - 2026-12-15

### Fixed

- Correlate IIS errors with WSUS cookie expiry and successful retries. Keep the raw failure count, source lines and unresolved failures in the journal.
- Use the WSUS synchronization timestamp to identify recently active clients. An IP address alone cannot establish client activity.
- Include inconsistent timestamps, failed or unfinished steps and recorded errors in the journal reader's problem filter.
- Translate operator messages, report headings, health expectations and test descriptions to English. Existing task and configuration names remain compatible.

## 1.6.1 - 2026-12-07

**Release download update (2026-12-07).** The installable ZIP includes the revised README and credits Andreas K. throughout the package. Verify it with the checksum file attached to this release.

### Added

- Release ZIP and SHA-256 generation from a Git commit, Windows PowerShell package tests on pull requests and tags, and a private vulnerability reporting policy.

### Fixed

- Upgrades recognize both LF and CRLF versions of the four unchanged 1.5 helpers. Edited copies are retained. Installation uses an explicit runtime manifest and no longer requires Git metadata files.

### Changed

- The public example starts with every custom decline filter disabled. Upgrades preserve the installed configuration unless an operator supplies a replacement.

- Expanded the operator guide with first-install and upgrade examples, parameter defaults, preview side effects and journal troubleshooting. Moved the version history into this file and updated the installer and offline documentation check to include it.

## 1.6.0 - 2026-12-07

### Changed

- Maintenance journals, HTML reports, optional text and PDF exports, and delivery markers now use the private `Logs` subfolder. The installer migrates recognized files from the installation root. Update explicit reader paths and file collectors. Preserve journals used for calendar catch-up.
- Renamed `Betrieb.ps1`, `Datenbank.ps1`, `Regeln.ps1` and `Pruefen.ps1` to `WsusOperations.ps1`, `WsusDatabase.ps1`, `WsusRules.ps1` and `Test-WsusMaintenance.ps1`, respectively. Update direct helper calls. The scheduled command remains `Invoke-Wsus.ps1 -Mode Scheduled -Apply`. Setup removes matching unmodified legacy helpers and preserves locally modified copies.

### Added

- English PowerShell help and a regression check for the journal reader’s default directory.

### Fixed

- Directory validation recognizes the verified local built-in Administrator by SID when checking write permissions, including on systems where the account has been renamed.

## 1.5.0 - 2026-12-07

### Added

- Interactive and unattended installation, upgrades that preserve site settings, optional task registration, a shared version file, release checks and an MIT license.
- Separate controls for native expired and superseded declines, custom approved-update protection and first-run bulk driver deletion.

### Changed

- Fresh wizard installs enable only explicitly selected custom decline filters. Approved-update protection is enabled. Native expired and superseded declines and first-run bulk driver deletion default to off. Review these settings explicitly when upgrading an older configuration.

## 1.4.0 - 2026-12-07

### Changed

- Installed scripts directly in one directory and moved site-specific settings into a private configuration with a public template.

### Added

- Structured Windows Application events for monitoring live maintenance runs.

## 1.3.0 - 2026-12-07

### Added

- Daily client-report checks against IIS access logs and calendar catch-up for missed monthly and quarterly runs.

## 1.2.1

### Added

- Additional IIS diagnostics for application pool thresholds and SelfUpdate exposure.

## 1.1.1

### Added

- Index definition and duplicate-index checks, permission diagnostics, ESD analysis and expanded reporting.

## 1.0.6

### Fixed

- Refined product-aware decline matching for updates that share product categories.

## 1.0.4

### Changed

- Recorded the first live validation of First, Daily, Monthly and Quarterly maintenance.
