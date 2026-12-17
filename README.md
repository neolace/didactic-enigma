# didactic-enigma

## Running updates and viewing logs

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Upgrade-Everything.ps1
```

Each run creates a timestamped log in `%LOCALAPPDATA%\UpgradeEverything\Logs` and prints its path. To append to a specific log instead:

```powershell
.\Upgrade-Everything.ps1 -LogPath 'C:\Logs\upgrade.log'
```

Log entries include timestamps, severity, process IDs, task durations, command arguments and exit codes, skipped optional tools, and exception details. The log records command execution metadata; package-manager output remains in the console. The elevated machine-update process appends to the same log, with a separate per-process task summary.

Failed tasks are recorded and later tasks continue. Unexpected failures are logged before the final summary. The script exits with code `1` if an update, elevation, or logging operation fails, and `0` on success. An unwritable log destination stops the run before updates start; a later write failure produces a warning and switches to console-only reporting.

Error status lines appear in red without generating additional PowerShell error records. The elevated updater runs in a hidden window; its task and command records are appended to the shared log. If machine updates fail, inspect that log's elevated-process `[FAIL]` entries for the cause.

Bun's `HTTPForbidden` means its upgrade download was refused; check access through your proxy/firewall before retrying. The updater retains the failure and does not automatically execute Bun's suggested remote installer. An npm `allowScripts` warning is separate from this failure.

On Windows, Winget user-scoped packages are updated by the original non-elevated process and machine-scoped packages are updated by the elevated child. If the script itself is started with administrator privileges, Winget logs a warning and skips user-scoped packages because Winget does not permit those upgrades from an elevated process. When Visual Studio Code is running, the script temporarily pins it while upgrading the other user-scoped packages and removes the pin afterward, avoiding VS Code's in-use installer failure.

## pnpm updates and npm script approval

The Node/NPM task runs `npm update --global`, then `pnpm self-update` and `pnpm update --global` when those commands are available. Updating global packages alone does not update pnpm itself. The self-update runs in a temporary empty directory so it does not change a project's pnpm version pin; the original working directory is restored and the temporary directory removed even on failure. Installations managed by Corepack or Homebrew may reject self-update; those failures are reported rather than hidden.

The updater does not change npm's installation-script policy. If npm warns that pnpm's scripts are blocked, review and trust the package before allowing its scripts for a single global installation:

```powershell
npm install -g --allow-scripts=pnpm
```

This is a manual trust decision, not an automatic step. No persistent user-wide script permission is added.

## Tests

The unit suite uses Windows PowerShell 5.1 and Pester 5.7.1. Install the test dependency once:

```powershell
Install-Module Pester -RequiredVersion 5.7.1 -Scope CurrentUser -Force -SkipPublisherCheck
```

Run from the repository root:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\Run-UnitTests.ps1
```

The runner prints individual test results and exits with code `1` on failure. An existing Pester 5.7.1 module at another location can be selected with `-PesterPath <path-to-Pester.psd1>`.

Tests cover persistent logging, logging failures, task summaries, command exit codes, failure reporting, user/machine routing, UAC failure handling, pnpm self-update isolation and cleanup, Yarn compatibility, and module installation scopes. Updater functions and actions are loaded through PowerShell's parser; package managers, installation, and elevation are mocked. Tests do not run system upgrades.

The dependency-free regression checks also exercise harmless native exit codes:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\Run-RegressionChecks.ps1
```

The unit suite follows [Pester 5's scoped mocking conventions](https://pester.dev/docs/v5/usage/mocking).

The updater is independent of its working directory and can be launched by absolute path from any folder. On non-Windows systems it runs the available user-scoped package-manager updates and skips Windows-only machine updates. Logs use `$env:LOCALAPPDATA`, then `$env:XDG_STATE_HOME`, and finally `$HOME/.local/state`. Legacy PowerShell module updates follow the active process's `PSModulePath`.
