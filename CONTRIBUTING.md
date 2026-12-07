# Releasing WSUS Maintenance

Maintainer: Andreas Klaus.

1. Branch from the current `main`. Keep server names, recipients, logs, site configurations and credentials out of commits and examples.
2. For a script change, bump [VERSION](VERSION) using major.minor.patch. Use a patch for compatible fixes, a minor version for compatible features and a major version for breaking changes. The runtime journal and installer both read this file.
3. Record pending changes under Unreleased in the [changelog](CHANGELOG.md). Move them to the version section on release and record the verified release date. Keep the [operator guide](README.md), template, installer manifest, file allowlist and regression suite consistent. Preserve upgraded site configurations and document how absent keys behave.
4. Run `.\Test-WsusMaintenance.ps1` in 64-bit Windows PowerShell 5.1. Exercise fresh install planning, an existing configuration and any changed failure paths. Record which checks were offline, simulated or live.
5. Open a pull request against `main`. Include the version, operator-visible changes, compatibility, test results and any deployment steps. Review the diff and merge. Create an annotated `vMAJOR.MINOR.PATCH` tag on the merged commit after verification. Check the remote branch and tag before announcing a release. Git publication and production rollout are separate operations.

Build the installable ZIP from the selected tag using Windows PowerShell 5.1 and the corresponding checkout. Attach the verified ZIP and its SHA-256 file to the release. CI performs the same package tests for pull requests, main and tags. Before the first public release, enable private vulnerability reporting in the GitHub repository's security settings and verify the reporting link.

```powershell
$package = .\build\New-Release.ps1 -Ref v1.6.1 -OutputDirectory dist
.\build\Test-Release.ps1 -ZipPath $package.Path
```
