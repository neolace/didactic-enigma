param (
    [switch]$MachineOnly,
    [string]$LogPath
)

$script:UpdateFailed = $false
$script:ActiveLogPath = $null
$script:LogFilePath = $null
$script:TaskResults = @()

function Initialize-UpdateLogging {
    param ([string]$Path)
    if (-not $Path) {
        $name = 'Upgrade-{0}-{1}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff'), $PID
        $stateDirectory = if ($env:LOCALAPPDATA) {
            $env:LOCALAPPDATA
        }
        elseif ($env:XDG_STATE_HOME) {
            $env:XDG_STATE_HOME
        }
        else {
            Join-Path (Join-Path $HOME '.local') 'state'
        }
        $logDirectory = Join-Path (Join-Path $stateDirectory 'UpgradeEverything') 'Logs'
        $Path = Join-Path $logDirectory $name
    }
    $resolvedPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $directory = Split-Path -Parent $resolvedPath
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        New-Item -ItemType Directory -Path $directory -Force -ErrorAction Stop | Out-Null
    }
    # Probe the destination before starting any updates. Existing logs are appended.
    Add-Content -LiteralPath $resolvedPath -Value '' -Encoding UTF8 -ErrorAction Stop
    $script:ActiveLogPath = $resolvedPath
    $script:LogFilePath = $resolvedPath
    Write-UpdateLog "Log file: $resolvedPath"
}

function Get-ModuleScopeRoot {
    param (
        [ValidateSet('CurrentUser', 'AllUsers')]
        [string]$Scope
    )
    $separator = [IO.Path]::DirectorySeparatorChar
    $homePrefix = $HOME.TrimEnd([char[]]@('\', '/')) + $separator
    $configuredRoots = @($env:PSModulePath -split [IO.Path]::PathSeparator | Where-Object { $_ })
    if ($Scope -eq 'CurrentUser') {
        $scopeRoots = @($configuredRoots | Where-Object {
                $fullPath = [IO.Path]::GetFullPath($_).TrimEnd([char[]]@('\', '/'))
                $fullPath.StartsWith($homePrefix, [StringComparison]::OrdinalIgnoreCase)
            })
        if ($env:OS -eq 'Windows_NT') {
            $documents = [Environment]::GetFolderPath('MyDocuments')
            $scopeRoots += @(
                (Join-Path $documents 'WindowsPowerShell\Modules'),
                (Join-Path $documents 'PowerShell\Modules')
            )
        }
        else {
            $scopeRoots += Join-Path $HOME '.local/share/powershell/Modules'
        }
        return @($scopeRoots | Select-Object -Unique)
    }
    $scopeRoots = @($configuredRoots | Where-Object {
            $fullPath = [IO.Path]::GetFullPath($_).TrimEnd([char[]]@('\', '/'))
            -not $fullPath.StartsWith($homePrefix, [StringComparison]::OrdinalIgnoreCase)
        })
    if ($env:OS -eq 'Windows_NT' -and $env:ProgramFiles) {
        $scopeRoots += @(
            (Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules'),
            (Join-Path $env:ProgramFiles 'PowerShell\Modules')
        )
    }
    return @($scopeRoots | Select-Object -Unique)
}

function Write-UpdateLog {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Console status must stay out of command output pipelines; Windows PowerShell 5.1 supports capturing Write-Host.')]
    param (
        [string]$Message,
        [ValidateSet('INFO', 'SUCCESS', 'WARN', 'ERROR')][string]$Level = 'INFO',
        [System.Management.Automation.ErrorRecord]$ErrorRecord,
        [switch]$FileOnly
    )
    $prefix = '{0} [{1}] [PID:{2}]' -f (Get-Date -Format 'o'), $Level, $PID
    $line = "$prefix $Message"
    if ($script:ActiveLogPath) {
        try {
            $details = if ($ErrorRecord) {
                ' | {0} | ErrorId: {1} | Position: {2} | Stack: {3}' -f
                $ErrorRecord.Exception, $ErrorRecord.FullyQualifiedErrorId,
                $ErrorRecord.InvocationInfo.PositionMessage, $ErrorRecord.ScriptStackTrace
            }
            else { '' }
            Add-Content -LiteralPath $script:ActiveLogPath -Value (($line + $details) -replace '\r?\n', ' | ') -Encoding UTF8 -ErrorAction Stop
        }
        catch {
            # Avoid recursive logging errors; continue console reporting and fail the run.
            $script:UpdateFailed = $true
            $failedPath = $script:ActiveLogPath
            $script:ActiveLogPath = $null
            Write-Warning "Cannot write log '$failedPath': $($_.Exception.Message). Continuing with console logging only." -WarningAction Continue
        }
    }
    if (-not $FileOnly) {
        if ($Level -eq 'ERROR') {
            # Status reporting must not create a second PowerShell error record.
            # Task failures and the process exit code carry the failure state.
            Write-Host $line -ForegroundColor Red
        }
        else {
            $color = switch ($Level) { 'SUCCESS' { 'Green' } 'WARN' { 'Yellow' } default { 'Cyan' } }
            Write-Host $line -ForegroundColor $color
        }
    }
}

function Test-OptionalUpdateCommand {
    param ([string]$Command)
    if (Get-Command $Command -ErrorAction SilentlyContinue) { return $true }
    Write-UpdateLog "[SKIP] $Command is not installed or is unavailable on PATH." -Level WARN
    return $false
}

function Write-UpdateSummary {
    $failed = @($script:TaskResults | Where-Object { $_.Status -eq 'Failed' })
    $succeeded = @($script:TaskResults | Where-Object { $_.Status -eq 'Succeeded' })
    Write-UpdateLog "[SUMMARY] $($succeeded.Count) task(s) succeeded; $($failed.Count) task(s) failed in this process."
    foreach ($task in $failed) {
        Write-UpdateLog "[SUMMARY] Failed: $($task.Name) - $($task.Error)" -Level ERROR
    }
    if ($script:UpdateFailed) {
        Write-UpdateLog '[COMPLETE] Run finished with errors. Exit code: 1.' -Level ERROR
    }
    else {
        Write-UpdateLog '[COMPLETE] All tasks finished. Exit code: 0.' -Level SUCCESS
        if ($script:UpdateFailed) {
            Write-UpdateLog '[COMPLETE] Logging failed while writing the final result. Exit code: 1.' -Level ERROR
        }
    }
}

# Check every invocation separately, including PowerShell-based command shims.
function Invoke-UpdateCommand {
    param (
        [string]$Command,
        [string[]]$Arguments,
        [long[]]$SuccessExitCodes = @(0)
    )
    $ErrorActionPreference = 'Stop'
    $PSNativeCommandUseErrorActionPreference = $false
    $timer = [Diagnostics.Stopwatch]::StartNew()
    Write-UpdateLog "[COMMAND] $Command $($Arguments -join ' ')" -FileOnly
    try {
        $global:LASTEXITCODE = 0
        & $Command @Arguments
        $exitCode = $global:LASTEXITCODE
        if ($exitCode -notin $SuccessExitCodes) {
            throw "$Command exited with code $exitCode."
        }
        Write-UpdateLog "[COMMAND] $Command exited with code $exitCode after $($timer.Elapsed.TotalSeconds.ToString('F2'))s." -FileOnly
    }
    catch {
        Write-UpdateLog "[COMMAND] $Command failed after $($timer.Elapsed.TotalSeconds.ToString('F2'))s: $($_.Exception.Message)" -Level ERROR -ErrorRecord $_ -FileOnly
        throw
    }
    finally {
        $timer.Stop()
    }
}

# Runs one named update task, records its outcome, and keeps the run going on failure.
function Invoke-ManagedUpdate {
    param (
        [string]$Name,
        [scriptblock]$Action
    )
    $ErrorActionPreference = 'Stop'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    Write-UpdateLog "[TASK] $Name"
    try {
        & $Action
        $timer.Stop()
        $script:TaskResults = @($script:TaskResults) + [pscustomobject]@{
            Name            = $Name
            Status          = 'Succeeded'
            Error           = $null
            DurationSeconds = [math]::Round($timer.Elapsed.TotalSeconds, 2)
        }
        Write-UpdateLog "[OK] $Name completed in $($timer.Elapsed.TotalSeconds.ToString('F2'))s." -Level SUCCESS
    }
    catch {
        $timer.Stop()
        $script:UpdateFailed = $true
        $script:TaskResults = @($script:TaskResults) + [pscustomobject]@{
            Name            = $Name
            Status          = 'Failed'
            Error           = $_.Exception.Message
            DurationSeconds = [math]::Round($timer.Elapsed.TotalSeconds, 2)
        }
        Write-UpdateLog "[FAIL] $Name - $($_.Exception.Message)" -Level ERROR -ErrorRecord $_
    }
}

function Invoke-PowerShellModuleUpdate {
    param (
        [ValidateSet('CurrentUser', 'AllUsers')]
        [string]$Scope
    )
    # PSResourceGet updates every module visible in the requested scope in one call.
    if (Get-Command Update-PSResource -ErrorAction SilentlyContinue) {
        Update-PSResource -Scope $Scope -AcceptLicense -Force
        return
    }
    # Legacy PowerShellGet fallback: update only modules installed in the requested scope.
    # PSWindowsUpdate is managed by the 'Windows OS' task and stays excluded here.
    $prefixes = @(Get-ModuleScopeRoot -Scope $Scope | ForEach-Object {
            [IO.Path]::GetFullPath($_).TrimEnd([char[]]@('\', '/')) + [IO.Path]::DirectorySeparatorChar
        })
    if (-not $prefixes.Count) {
        Write-UpdateLog "No PowerShell module roots were found in PSModulePath for the $Scope scope." -Level WARN
        return
    }
    $names = @(Get-InstalledModule |
            Where-Object { $_.Name -and $_.Name -ne 'PSWindowsUpdate' } |
            Select-Object -ExpandProperty Name -Unique)
    foreach ($name in $names) {
        # PowerShellGet allows -AllVersions only with a single wildcard-free -Name.
        $installed = @(Get-InstalledModule -Name $name -AllVersions | Where-Object {
                $location = $_.InstalledLocation
                $location -and @($prefixes | Where-Object {
                        $location.StartsWith($_, [StringComparison]::OrdinalIgnoreCase)
                    }).Count -gt 0
            })
        if (-not $installed) { continue }
        Install-Module -Name $name -Repository $installed[0].Repository -Scope $Scope -Force
    }
}

$isWindowsPlatform = $env:OS -eq 'Windows_NT'
$isAdministrator = $isWindowsPlatform -and ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

Initialize-UpdateLogging -Path $LogPath
Write-UpdateLog ('Starting Upgrade-Everything. MachineOnly: {0}. Windows: {1}. Administrator: {2}.' -f [bool]$MachineOnly, $isWindowsPlatform, $isAdministrator)

# User-scoped updates run only in the original invocation; the elevated child
# is relaunched with -MachineOnly and must not repeat them.
if (-not $MachineOnly) {
    Invoke-ManagedUpdate 'Winget (User scope)' {
        if (Test-OptionalUpdateCommand winget) {
            if ($isAdministrator -and $isWindowsPlatform) {
                Write-UpdateLog '[SKIP] Winget cannot update user-scoped packages from an elevated Windows process. Rerun without administrator privileges to update them.' -Level WARN
                return
            }
            $temporaryVsCodePin = $false
            try {
                if ($isWindowsPlatform -and (Get-Process -Name 'Code' -ErrorAction SilentlyContinue)) {
                    $pins = @(Invoke-UpdateCommand winget @('pin', 'list', '--id', 'Microsoft.VisualStudioCode', '--exact'))
                    if (($pins -join "`n") -notmatch 'Microsoft\.VisualStudioCode') {
                        Write-UpdateLog '[DEFER] Visual Studio Code is running; temporarily pinning it while other user-scoped Winget packages are updated.' -Level WARN
                        Invoke-UpdateCommand winget @('pin', 'add', '--id', 'Microsoft.VisualStudioCode', '--exact', '--blocking')
                        $temporaryVsCodePin = $true
                    }
                }
                # -1978335189 (0x8A15002B): no applicable updates were found.
                Invoke-UpdateCommand winget @('upgrade', '--all', '--silent', '--accept-source-agreements', '--accept-package-agreements', '--include-unknown', '--scope', 'user') -SuccessExitCodes @(0, -1978335189)
            }
            finally {
                if ($temporaryVsCodePin) {
                    Invoke-UpdateCommand winget @('pin', 'remove', '--id', 'Microsoft.VisualStudioCode', '--exact')
                }
            }
        }
    }
    Invoke-ManagedUpdate 'Scoop' {
        if (Test-OptionalUpdateCommand scoop) {
            Invoke-UpdateCommand scoop @('update')
            Invoke-UpdateCommand scoop @('update', '*')
            Invoke-UpdateCommand scoop @('cleanup', '*')
        }
    }
    Invoke-ManagedUpdate '.NET Tools' {
        if (Test-OptionalUpdateCommand dotnet) {
            $tools = @(Invoke-UpdateCommand dotnet @('tool', 'list', '--global')) |
                Select-Object -Skip 2 |
                ForEach-Object { ($_ -split '\s+')[0] } |
                Where-Object { $_ }
            foreach ($tool in $tools) {
                Invoke-UpdateCommand dotnet @('tool', 'update', '--global', $tool)
            }
        }
    }
    Invoke-ManagedUpdate 'Node/NPM Ecosystem' {
        if (Get-Command npm -ErrorAction SilentlyContinue) {
            Invoke-UpdateCommand npm @('update', '--global')
        }
        if (Get-Command pnpm -ErrorAction SilentlyContinue) {
            # self-update can rewrite project pins; run outside any project.
            $pnpmUpdateDirectory = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
            New-Item -ItemType Directory -Path $pnpmUpdateDirectory -ErrorAction Stop | Out-Null
            try {
                Push-Location -LiteralPath $pnpmUpdateDirectory -ErrorAction Stop
                try {
                    Invoke-UpdateCommand pnpm @('self-update')
                }
                finally {
                    Pop-Location
                }
            }
            finally {
                Remove-Item -LiteralPath $pnpmUpdateDirectory -ErrorAction Stop
            }
            Invoke-UpdateCommand pnpm @('update', '--global')
        }
        if (Get-Command bun -ErrorAction SilentlyContinue) {
            try {
                Invoke-UpdateCommand bun @('upgrade')
            }
            catch {
                throw "Bun upgrade failed: $($_.Exception.Message) If Bun reports HTTPForbidden, check proxy/firewall access to its download endpoint and retry. The updater has not run the suggested remote installer."
            }
        }
        if (Get-Command yarn -ErrorAction SilentlyContinue) {
            $yarnVersion = "$(Invoke-UpdateCommand yarn @('--version'))".Trim()
            if ($yarnVersion -match '^1\.') {
                Invoke-UpdateCommand yarn @('global', 'upgrade')
            }
            else {
                Write-UpdateLog "[SKIP] Yarn '$yarnVersion' manages packages per project; 'global upgrade' exists only in Yarn Classic (1.x)." -Level WARN
            }
        }
    }
    Invoke-ManagedUpdate 'Python Tools' {
        if (Test-OptionalUpdateCommand pipx) {
            Invoke-UpdateCommand pipx @('upgrade-all')
        }
        if (Test-OptionalUpdateCommand uv) {
            Invoke-UpdateCommand uv @('tool', 'upgrade', '--all')
        }
    }
    Invoke-ManagedUpdate 'Rust Toolchain' {
        if (Test-OptionalUpdateCommand rustup) {
            Invoke-UpdateCommand rustup @('update')
        }
        if ((Test-OptionalUpdateCommand cargo) -and
            (Invoke-UpdateCommand cargo @('install', '--list') | Select-String -SimpleMatch 'cargo-update')) {
            Invoke-UpdateCommand cargo @('install-update', '--all')
        }
    }
    Invoke-ManagedUpdate 'Current-user PowerShell Modules' {
        Invoke-PowerShellModuleUpdate -Scope CurrentUser
    }
}

if ($isWindowsPlatform) {
    if (-not $isAdministrator) {
        Invoke-ManagedUpdate 'Machine-scoped updates' {
            if ($MachineOnly) {
                throw 'Machine-scoped updates require administrator privileges, but this machine-only run is not elevated. Not relaunching to avoid an elevation loop.'
            }
            Write-UpdateLog 'Requesting administrator approval for machine-scoped updates.'
            $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -MachineOnly -LogPath "{1}"' -f $PSCommandPath, $script:LogFilePath
            $child = Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -Verb RunAs -WindowStyle Hidden -Wait -PassThru -ErrorAction Stop
            if ($child.ExitCode -ne 0) {
                throw "The elevated updater exited with code $($child.ExitCode). See the [FAIL] and [COMMAND] entries from the elevated process in '$($script:LogFilePath)' for the failing machine task."
            }
        }
    }
    else {
        Invoke-ManagedUpdate 'Winget (Machine scope)' {
            if (Test-OptionalUpdateCommand winget) {
                # -1978335189 (0x8A15002B): no applicable updates were found.
                Invoke-UpdateCommand winget @('upgrade', '--all', '--silent', '--accept-source-agreements', '--accept-package-agreements', '--include-unknown', '--scope', 'machine') -SuccessExitCodes @(0, -1978335189)
            }
        }
        Invoke-ManagedUpdate 'Chocolatey' {
            if (Test-OptionalUpdateCommand choco) {
                # 1641/3010: success with a reboot initiated or required.
                Invoke-UpdateCommand choco @('upgrade', 'all', '--yes') -SuccessExitCodes @(0, 1641, 3010)
            }
        }
        Invoke-ManagedUpdate 'All-users PowerShell Modules' {
            Invoke-PowerShellModuleUpdate -Scope AllUsers
        }
        Invoke-ManagedUpdate 'Windows OS' {
            if (Get-Command wsl -ErrorAction SilentlyContinue) {
                Invoke-UpdateCommand wsl @('--update')
            }
            if (-not (Get-Module -ListAvailable -Name PSWindowsUpdate)) {
                Write-UpdateLog 'Installing the PSWindowsUpdate module.'
                Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force | Out-Null
                Install-Module -Name PSWindowsUpdate -Scope AllUsers -Force -Confirm:$false
            }
            Import-Module PSWindowsUpdate
            Install-WindowsUpdate -MicrosoftUpdate -AcceptAll -IgnoreReboot
        }
    }
}
else {
    if ($MachineOnly) {
        Invoke-ManagedUpdate 'Unsupported machine-scoped updates' {
            throw 'Machine-scoped updates are supported only on Windows.'
        }
    }
    else {
        Write-UpdateLog '[SKIP] Windows machine-scoped updates are unavailable on this platform.' -Level WARN
    }
}

Write-UpdateSummary
if ($script:UpdateFailed) { exit 1 }
exit 0
