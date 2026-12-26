param(
    [Parameter(Mandatory=$true)]
    [string]$GameDir,

    [string]$DefenderExclusionAccepted,

    [string]$PreviousInstallFolder,

    [string]$PreviousOwnsMelonLoader,

    [string]$PreviousLegacyOwnsMelonLoader,

    [int]$MsiUiLevel = 2,

    [string]$BepInExWarningShown,

    [string]$DotNetSdkVersion = '8.0.421',

    [int]$LaunchTimeoutSec = 900
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$UnityDependenciesVersion = '6000.0.66'
$UnityDependenciesSha512 = '39D1B7C1D65D8413AC7AFB6B19FD6F5F1BB9D234DE8FCFECB4A5B42D1F23F6A005B788FA739EA5A38116E3C32B86257D437A4D078C724B0256AC1CB9F4DF1F9D'
$MelonLoaderPortableDotnetVersion = '6.0.25'

$script:CleanupGameDir = $null
$script:CleanupSupportDir = $null
$script:CleanupAddedDefenderExclusion = $false
$script:CleanupInstalledMelonLoader = $false
$script:CleanupCopiedDlls = [System.Collections.Generic.List[string]]::new()
$script:CleanupStopGameProcesses = $false
$script:InstallStage = 'starting install'
$script:SetupLaunchNoticeShown = $false
$script:IsUpgradeInstall = -not [string]::IsNullOrWhiteSpace($PreviousInstallFolder)

$logPath = Join-Path ([System.IO.Path]::GetTempPath()) 'KingdomModMsi-BuildAndInstall.log'
try { Start-Transcript -Path $logPath -Append | Out-Null } catch { }
trap {
    Write-Host "KingdomMod MSI install failed during $script:InstallStage: $($_.Exception.Message)"
    if ($script:CleanupSupportDir) { try { Stop-DotnetBuildServers -SupportDir $script:CleanupSupportDir } catch { } }
    # Only stop game processes once the installer itself may have launched the
    # game for the setup pass; never kill a game the user already had running
    # when an early step (for example declining the BepInEx warning) fails.
    if ($script:CleanupStopGameProcesses -and $script:CleanupGameDir) { try { Stop-GameProcesses -GameDir $script:CleanupGameDir } catch { } }
    try { Invoke-InstallRollback } catch { Write-Host "KingdomMod rollback failed: $($_.Exception.Message)" }
    try { Stop-Transcript | Out-Null } catch { }
    exit 1
}

function Invoke-InstallRollback {
    Write-Host 'Rolling back KingdomMod install changes...'

    foreach ($dll in @($script:CleanupCopiedDlls)) {
        if ($dll -and (Test-Path -LiteralPath $dll)) {
            Remove-Item -LiteralPath $dll -Force -ErrorAction SilentlyContinue
            Write-Host "  Removed copied DLL: $dll"
        }
    }

    if ($script:CleanupInstalledMelonLoader -and $script:CleanupGameDir) {
        foreach ($path in @(
            (Join-Path $script:CleanupGameDir 'MelonLoader'),
            (Join-Path $script:CleanupGameDir 'version.dll'),
            (Join-Path $script:CleanupGameDir 'dobby.dll'),
            (Join-Path $script:CleanupGameDir 'NOTICE.txt')
        )) {
            if (Test-Path -LiteralPath $path) {
                Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
                Write-Host "  Removed installer-owned MelonLoader path: $path"
            }
        }
    }

    if ($script:CleanupSupportDir -and (Test-Path -LiteralPath $script:CleanupSupportDir)) {
        Remove-Item -LiteralPath $script:CleanupSupportDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "  Removed installer support folder: $script:CleanupSupportDir"
    }

    if ($script:CleanupAddedDefenderExclusion -and $script:CleanupGameDir) {
        try {
            Remove-MpPreference -ExclusionPath $script:CleanupGameDir -ErrorAction Stop
            Write-Host "  Removed Windows Defender exclusion: $script:CleanupGameDir"
        } catch {
            Write-Host "  Could not remove Windows Defender exclusion automatically: $($_.Exception.Message)"
        }
    }
}

function Resolve-GameDir {
    param([Parameter(Mandatory=$true)][string]$Path)

    $trimmed = $Path.Trim().Trim('"')
    $resolved = (Resolve-Path -LiteralPath $trimmed).Path
    return $resolved.TrimEnd('\')
}

function Test-InstallerTruthy {
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    $normalized = $Value.Trim().Trim('"')
    return ($normalized -and $normalized -ne '0' -and $normalized -ne '#0' -and $normalized -ine 'false')
}

function Set-KingdomModInstallerState {
    param(
        [Parameter(Mandatory=$true)][string]$SupportDir,
        [Parameter(Mandatory=$true)][bool]$OwnsMelonLoader,
        [Parameter(Mandatory=$true)][bool]$DefenderExclusionAdded
    )

    New-Item -ItemType Directory -Force -Path $SupportDir | Out-Null

    $ownershipMarker = Join-Path $SupportDir 'owns-melonloader'
    if ($OwnsMelonLoader) {
        Set-Content -LiteralPath $ownershipMarker -Value "KingdomMod MSI owns MelonLoader on $(Get-Date -Format o)" -Encoding UTF8
    } else {
        Remove-Item -LiteralPath $ownershipMarker -Force -ErrorAction SilentlyContinue
    }

    $defenderMarker = Join-Path $SupportDir 'defender-exclusion-added'
    if ($DefenderExclusionAdded) {
        Set-Content -LiteralPath $defenderMarker -Value "KingdomMod MSI added Defender exclusion on $(Get-Date -Format o)" -Encoding UTF8
    } else {
        Remove-Item -LiteralPath $defenderMarker -Force -ErrorAction SilentlyContinue
    }
}

function Resolve-Dotnet {
    param(
        [Parameter(Mandatory=$true)][string]$SupportDir,
        [switch]$AllowMissing,
        [int]$MinimumSdkMajor = 0
    )

    $candidates = [System.Collections.Generic.List[string]]::new()
    $candidates.Add((Join-Path $SupportDir 'dotnet\dotnet.exe'))
    $candidates.Add((Join-Path (Resolve-InstallerCacheDir -SupportDir $SupportDir) 'dotnet\dotnet.exe'))
    if ($env:DOTNET_ROOT) { $candidates.Add((Join-Path $env:DOTNET_ROOT 'dotnet.exe')) }
    $cmd = Get-Command dotnet -ErrorAction SilentlyContinue
    if ($cmd) { $candidates.Add($cmd.Source) }
    $candidates.Add('C:\Program Files\dotnet\dotnet.exe')

    foreach ($candidate in $candidates) {
        if (-not $candidate -or -not (Test-Path $candidate)) { continue }
        try {
            $sdks = & $candidate --list-sdks 2>$null
            if (-not ($sdks | Where-Object { $_ -match '\S' })) { continue }
            if ($MinimumSdkMajor -gt 0 -and -not (Test-DotnetSdkMajor -DotnetExe $candidate -MinimumMajor $MinimumSdkMajor)) { continue }
            return $candidate
        } catch { }
    }

    if ($AllowMissing) { return $null }
    throw 'No .NET SDK found. The setup-time SDK could not be used; rerun the MSI or check the KingdomMod installer log.'
}

function Resolve-InstallerCacheDir {
    param([Parameter(Mandatory=$true)][string]$SupportDir)

    $gameDir = Split-Path -Path $SupportDir -Parent
    return (Join-Path $gameDir '.kingdommod-cache')
}

function Test-DotnetSdkMajor {
    param(
        [Parameter(Mandatory=$true)][string]$DotnetExe,
        [Parameter(Mandatory=$true)][int]$MinimumMajor
    )

    if (-not (Test-Path -LiteralPath $DotnetExe)) { return $false }

    try {
        $sdks = & $DotnetExe --list-sdks 2>$null
        foreach ($sdk in @($sdks)) {
            if ($sdk -match '^(\d+)\.' -and ([int]$Matches[1]) -ge $MinimumMajor) { return $true }
        }
        return $false
    } catch {
        return $false
    }
}

function Invoke-DownloadFile {
    param(
        [Parameter(Mandatory=$true)][string]$Uri,
        [Parameter(Mandatory=$true)][string]$OutFile,
        [Parameter(Mandatory=$true)][string]$Stage,
        [string]$ExpectedSha512
    )

    $lastError = $null
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            Write-Host "$Stage (attempt $attempt/3)..."
            Invoke-WebRequest -Uri $Uri -OutFile $OutFile -Headers @{ 'User-Agent' = 'kingdommod-msi-installer' }
            if (-not ((Test-Path -LiteralPath $OutFile) -and ((Get-Item -LiteralPath $OutFile).Length -gt 0))) {
                throw "Downloaded file is missing or empty: $OutFile"
            }
            if ($ExpectedSha512) {
                $actualHash = (Get-FileHash -LiteralPath $OutFile -Algorithm SHA512).Hash
                if ($actualHash -ine $ExpectedSha512) {
                    throw "Downloaded file hash mismatch for $OutFile. Expected $ExpectedSha512, got $actualHash."
                }
            }
            return
        } catch {
            $lastError = $_.Exception.Message
            Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds ([Math]::Min(10, $attempt * 2))
        }
    }

    throw "$Stage failed after 3 attempts: $lastError"
}

function Install-SetupDotnetSdk {
    param(
        [Parameter(Mandatory=$true)][string]$SupportDir,
        [Parameter(Mandatory=$true)][string]$DotNetSdkVersion
    )

    $cache = Resolve-InstallerCacheDir -SupportDir $SupportDir
    $dotnetExe = Join-Path $cache 'dotnet\dotnet.exe'
    $requiredSdkMajor = [int](($DotNetSdkVersion -split '\.')[0])
    if (Test-Path $dotnetExe) {
        if (Test-DotnetSdkMajor -DotnetExe $dotnetExe -MinimumMajor $requiredSdkMajor) {
            Write-Host "Reusing cached setup-time .NET SDK: $dotnetExe"
            return
        }

        $staleDotnet = Split-Path $dotnetExe -Parent
        Write-Host "Removing stale setup-time .NET SDK that does not satisfy .NET ${requiredSdkMajor}: $staleDotnet"
        Remove-Item -LiteralPath $staleDotnet -Recurse -Force -ErrorAction Stop
    }

    $assetName = "dotnet-sdk-$DotNetSdkVersion-win-x64.zip"
    New-Item -ItemType Directory -Force -Path $cache | Out-Null
    $sdkZip = Join-Path $cache $assetName
    if (-not (Test-Path $sdkZip)) {
        $downloadUrl = "https://builds.dotnet.microsoft.com/dotnet/Sdk/$DotNetSdkVersion/$assetName"
        Invoke-DownloadFile -Uri $downloadUrl -OutFile $sdkZip -Stage "Downloading pinned setup-time .NET SDK: $assetName"
    }

    Write-Host "Extracting setup-time .NET SDK: $assetName..."
    $target = Join-Path $cache 'dotnet'
    if (Test-Path -LiteralPath $target) {
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
    }
    New-Item -ItemType Directory -Force -Path $target | Out-Null
    Expand-Archive -LiteralPath $sdkZip -DestinationPath $target -Force

    if (-not (Test-DotnetSdkMajor -DotnetExe $dotnetExe -MinimumMajor $requiredSdkMajor)) {
        throw "Downloaded setup-time .NET SDK is not usable: $dotnetExe"
    }
}

function Enable-BundledDotnetSdk {
    param([Parameter(Mandatory=$true)][string]$SupportDir)

    $dotnetRoot = Join-Path (Resolve-InstallerCacheDir -SupportDir $SupportDir) 'dotnet'
    $dotnetExe = Join-Path $dotnetRoot 'dotnet.exe'
    if (-not (Test-DotnetSdkMajor -DotnetExe $dotnetExe -MinimumMajor 8)) {
        throw "Setup-time .NET SDK was not extracted to '$dotnetRoot' or is not usable."
    }

    $env:DOTNET_ROOT = $dotnetRoot
    $env:PATH = "$dotnetRoot;$env:PATH"
}

function Test-DotnetRuntimeMajor {
    param(
        [Parameter(Mandatory=$true)][string]$DotnetExe,
        [Parameter(Mandatory=$true)][int]$Major
    )

    if (-not (Test-Path -LiteralPath $DotnetExe)) { return $false }

    try {
        $runtimes = & $DotnetExe --list-runtimes 2>$null
        return [bool]($runtimes | Where-Object { $_ -match "^Microsoft\.NETCore\.App\s+$Major\." })
    } catch {
        return $false
    }
}

function Install-MelonLoaderPortableDotnet6 {
    param(
        [Parameter(Mandatory=$true)][string]$GameDir,
        [Parameter(Mandatory=$true)][string]$SupportDir
    )

    $melonDotnet = Join-Path $GameDir 'MelonLoader\Dependencies\dotnet'
    $melonDotnetExe = Join-Path $melonDotnet 'dotnet.exe'
    if (Test-DotnetRuntimeMajor -DotnetExe $melonDotnetExe -Major 6) {
        Write-Host 'MelonLoader private .NET runtime already supports .NET 6.'
        return
    }

    $assetName = 'dotnet6.windows.x86_64.zip'
    $cache = Resolve-InstallerCacheDir -SupportDir $SupportDir
    New-Item -ItemType Directory -Force -Path $cache | Out-Null
    $zip = Join-Path $cache $assetName
    if (-not (Test-Path -LiteralPath $zip)) {
        $downloadUrl = "https://github.com/LavaGang/PortableDotnet/raw/refs/heads/$MelonLoaderPortableDotnetVersion/$assetName"
        Invoke-DownloadFile -Uri $downloadUrl -OutFile $zip -Stage "Downloading MelonLoader portable .NET runtime: $assetName"
    }

    Write-Host "Installing MelonLoader portable .NET runtime: $assetName..."
    $extract = Join-Path $cache 'dotnet6-extract'
    Remove-Item -LiteralPath $extract -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $extract, $melonDotnet | Out-Null
    Expand-Archive -LiteralPath $zip -DestinationPath $extract -Force

    $runtimeDotnetExe = Get-ChildItem -LiteralPath $extract -Recurse -File -Filter 'dotnet.exe' -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $runtimeDotnetExe) {
        throw "MelonLoader portable .NET runtime archive did not contain dotnet.exe: $zip"
    }

    $runtimeRoot = Split-Path -Path $runtimeDotnetExe.FullName -Parent
    Get-ChildItem -LiteralPath $runtimeRoot -Force |
        Copy-Item -Destination $melonDotnet -Recurse -Force
    Remove-Item -LiteralPath $extract -Recurse -Force -ErrorAction SilentlyContinue

    if (-not (Test-DotnetRuntimeMajor -DotnetExe $melonDotnetExe -Major 6)) {
        throw "MelonLoader private .NET runtime still does not report .NET 6 after install: $melonDotnet"
    }
}

function Ensure-MelonLoaderDotnetRuntimes {
    param(
        [Parameter(Mandatory=$true)][string]$GameDir,
        [Parameter(Mandatory=$true)][string]$SupportDir,
        [Parameter(Mandatory=$true)][string]$DotNetSdkVersion
    )

    $melonDotnet = Join-Path $GameDir 'MelonLoader\Dependencies\dotnet'
    $melonDotnetExe = Join-Path $melonDotnet 'dotnet.exe'
    Install-MelonLoaderPortableDotnet6 -GameDir $GameDir -SupportDir $SupportDir

    if (Test-DotnetRuntimeMajor -DotnetExe $melonDotnetExe -Major 8) {
        Write-Host 'MelonLoader private .NET runtime already supports .NET 8.'
        return
    }

    $setupDotnet = Join-Path (Resolve-InstallerCacheDir -SupportDir $SupportDir) 'dotnet'
    $setupDotnetExe = Join-Path $setupDotnet 'dotnet.exe'
    if (-not (Test-DotnetRuntimeMajor -DotnetExe $setupDotnetExe -Major 8)) {
        Install-SetupDotnetSdk -SupportDir $SupportDir -DotNetSdkVersion $DotNetSdkVersion
    }

    if (-not (Test-DotnetRuntimeMajor -DotnetExe $setupDotnetExe -Major 8)) {
        throw "Setup-time .NET SDK does not contain a .NET 8 runtime: $setupDotnet"
    }

    Write-Host 'Installing .NET 8 runtime into MelonLoader private dependency folder...'
    New-Item -ItemType Directory -Force -Path $melonDotnet | Out-Null
    Get-ChildItem -LiteralPath $setupDotnet -Force |
        Copy-Item -Destination $melonDotnet -Recurse -Force

    if (-not (Test-DotnetRuntimeMajor -DotnetExe $melonDotnetExe -Major 8)) {
        throw "MelonLoader private .NET runtime still does not report .NET 8 after install: $melonDotnet"
    }
}

# ---- BEGIN Invoke-DotnetBuild helper (copy of tools/common.ps1; keep in sync with it) ----
# Runs a child process with stdout/stderr redirected to temp files, echoes new
# output as it appears (so it lands in the installer transcript), prints a
# heartbeat every $HeartbeatSec, and kills the whole child tree if it runs past
# $TimeoutSec. Written to work on Windows PowerShell 5.1 and pwsh 7.

function ConvertTo-ProcessArgument {
    param([AllowEmptyString()][string]$Value)
    if ($Value.Length -eq 0) { return '""' }
    if ($Value -notmatch '[\s"()]') { return $Value }
    # Windows command-line escaping: double the backslashes before any quote and before the closing quote.
    $escaped = $Value -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Read-NewProcessOutput {
    # Returns text appended to $Path since $State.Offset, and advances the offset.
    # $State.Decoder is persistent per stream so a multi-byte character split
    # across two reads is not garbled. A transient lock on the temp file (for
    # example an antivirus scan) only delays the echo; it must not abort a
    # healthy build, so IOException returns no text without advancing.
    param(
        [Parameter(Mandatory=$true)][string]$Path,
        [Parameter(Mandatory=$true)][hashtable]$State,
        [switch]$Flush
    )
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            if ($fs.Length -le $State.Offset -and -not $Flush) { return '' }
            $fs.Position = $State.Offset
            $buffer = [byte[]]::new([int][Math]::Max(0, $fs.Length - $State.Offset))
            $read = if ($buffer.Length -gt 0) { $fs.Read($buffer, 0, $buffer.Length) } else { 0 }
            $State.Offset += $read
        } finally {
            $fs.Dispose()
        }
    } catch [System.IO.IOException] {
        return ''
    }
    $chars = [char[]]::new($read + 16)
    $count = $State.Decoder.GetChars($buffer, 0, $read, $chars, 0, [bool]$Flush)
    return [string]::new($chars, 0, $count)
}

function Write-NewProcessOutput {
    # Echoes new output; returns $true if anything was printed.
    param(
        [Parameter(Mandatory=$true)][string]$Path,
        [Parameter(Mandatory=$true)][hashtable]$State,
        [switch]$Flush
    )
    $text = Read-NewProcessOutput -Path $Path -State $State -Flush:$Flush
    if ($text.Trim().Length -eq 0) { return $false }
    Write-Host $text.TrimEnd()
    return $true
}

function Stop-ProcessTree {
    param([Parameter(Mandatory=$true)][System.Diagnostics.Process]$Process)
    try {
        if (-not $Process.HasExited) {
            # /T kills the whole tree (MSBuild nodes, compiler children); cmd keeps taskkill's own output off the pipeline.
            & cmd.exe /d /c "taskkill /PID $($Process.Id) /T /F >nul 2>&1" | Out-Null
        }
    } catch { }
    try { if (-not $Process.HasExited) { $Process.Kill() } } catch { }
}

function Invoke-ProcessWithHeartbeat {
    # Returns the child's exit code. Throws if the child exceeds $TimeoutSec (after killing its tree).
    param(
        [Parameter(Mandatory=$true)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [Parameter(Mandatory=$true)][string]$Label,
        [int]$TimeoutSec = 600,
        [int]$HeartbeatSec = 30,
        [hashtable]$Environment = @{},
        [string]$LogHint = (Join-Path ([System.IO.Path]::GetTempPath()) 'KingdomModMsi-BuildAndInstall.log')
    )

    $id = [guid]::NewGuid().ToString('N')
    $stdoutFile = Join-Path ([System.IO.Path]::GetTempPath()) "kingdommod-$id.out.txt"
    $stderrFile = Join-Path ([System.IO.Path]::GetTempPath()) "kingdommod-$id.err.txt"
    $stateOut = @{ Offset = 0; Decoder = [Console]::OutputEncoding.GetDecoder() }
    $stateErr = @{ Offset = 0; Decoder = [Console]::OutputEncoding.GetDecoder() }

    $startParams = @{
        FilePath               = $FilePath
        NoNewWindow            = $true
        PassThru               = $true
        RedirectStandardOutput = $stdoutFile
        RedirectStandardError  = $stderrFile
    }
    $quotedArgs = @($ArgumentList | ForEach-Object { ConvertTo-ProcessArgument -Value ([string]$_) })
    if ($quotedArgs.Count -gt 0) { $startParams['ArgumentList'] = ($quotedArgs -join ' ') }

    $savedEnv = @{}
    foreach ($key in $Environment.Keys) {
        $savedEnv[$key] = [Environment]::GetEnvironmentVariable($key)
        [Environment]::SetEnvironmentVariable($key, [string]$Environment[$key])
    }

    $proc = $null
    try {
        Write-Host "  [$Label] started (timeout ${TimeoutSec}s, heartbeat every ${HeartbeatSec}s)"
        $start = Get-Date
        $lastBeat = $start
        $lastOutput = $start
        $proc = Start-Process @startParams
        # Cache the handle now: without it, ExitCode can come back empty once the child has exited (PS 5.1).
        $null = $proc.Handle

        while (-not $proc.HasExited) {
            if (Write-NewProcessOutput -Path $stdoutFile -State $stateOut) { $lastOutput = Get-Date }
            if (Write-NewProcessOutput -Path $stderrFile -State $stateErr) { $lastOutput = Get-Date }

            $now = Get-Date
            if (($now - $start).TotalSeconds -ge $TimeoutSec) {
                Stop-ProcessTree -Process $proc
                $null = $proc.WaitForExit(10000)
                Write-NewProcessOutput -Path $stdoutFile -State $stateOut -Flush | Out-Null
                Write-NewProcessOutput -Path $stderrFile -State $stateErr -Flush | Out-Null
                throw ("Build step '$Label' did not finish within $TimeoutSec seconds and was stopped. " +
                    "This usually means a hung .NET build server or antivirus (Windows Security > Protection history) " +
                    "quarantining or locking newly built DLLs. Check antivirus quarantine for the Cpp2IL/KingdomMod output folders, " +
                    "restart the computer, then rerun the KingdomMod installer. Full log: $LogHint")
            }
            if (($now - $lastBeat).TotalSeconds -ge $HeartbeatSec) {
                $elapsed = [TimeSpan]::FromSeconds([int]($now - $start).TotalSeconds).ToString('hh\:mm\:ss')
                $quiet = [int]($now - $lastOutput).TotalSeconds
                Write-Host "  [$Label] still running - elapsed $elapsed, last output ${quiet}s ago"
                $lastBeat = $now
            }
            Start-Sleep -Milliseconds 500
        }

        $proc.WaitForExit()
        Write-NewProcessOutput -Path $stdoutFile -State $stateOut -Flush | Out-Null
        Write-NewProcessOutput -Path $stderrFile -State $stateErr -Flush | Out-Null
        return [int]$proc.ExitCode
    } finally {
        # Never leave the child running: an error in the polling loop must not
        # orphan a build that rollback then deletes files underneath.
        if ($proc -and -not $proc.HasExited) {
            Stop-ProcessTree -Process $proc
            $null = $proc.WaitForExit(5000)
        }
        foreach ($key in $Environment.Keys) {
            [Environment]::SetEnvironmentVariable($key, $savedEnv[$key])
        }
        Remove-Item -LiteralPath $stdoutFile, $stderrFile -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-DotnetBuild {
    # Runs `dotnet build` with build servers disabled, streamed output, heartbeat and timeout.
    # Throws on timeout or non-zero exit code.
    param(
        [Parameter(Mandatory=$true)][string]$Dotnet,
        [Parameter(Mandatory=$true)][string]$Project,
        [Parameter(Mandatory=$true)][string]$Label,
        [string]$Configuration = 'Release',
        [string]$Framework,
        [string[]]$ExtraArgs = @(),
        [int]$TimeoutSec = 600,
        [string]$LogHint = (Join-Path ([System.IO.Path]::GetTempPath()) 'KingdomModMsi-BuildAndInstall.log')
    )

    $buildArgs = @('build', $Project, '-c', $Configuration, '--nologo', '--disable-build-servers', '-nr:false', '-p:UseSharedCompilation=false')
    if ($Framework) { $buildArgs += @('-f', $Framework) }
    $buildArgs += $ExtraArgs

    $code = Invoke-ProcessWithHeartbeat -FilePath $Dotnet -ArgumentList $buildArgs -Label $Label `
        -TimeoutSec $TimeoutSec -Environment @{ MSBUILDDISABLENODEREUSE = '1' } -LogHint $LogHint
    if ($code -ne 0) { throw "$Label build failed with exit code $code. Full log: $LogHint" }
}
# ---- END Invoke-DotnetBuild helper ----

function Stop-DotnetBuildServers {
    param([Parameter(Mandatory=$true)][string]$SupportDir)

    try {
        $dotnet = Resolve-Dotnet -SupportDir $SupportDir -AllowMissing
        if ($dotnet) {
            Write-Host 'Stopping setup-time .NET build servers...'
            & $dotnet build-server shutdown | Out-Host
        }
    } catch {
        Write-Host "Could not stop .NET build servers: $($_.Exception.Message)"
    }
}

function Stop-GameProcesses {
    param([Parameter(Mandatory=$true)][string]$GameDir)

    $exe = Join-Path $GameDir 'KingdomTwoCrowns.exe'
    Get-Process -Name KingdomTwoCrowns -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -and ($_.Path -ieq $exe) } |
        ForEach-Object {
            try {
                $_.CloseMainWindow() | Out-Null
                Start-Sleep -Seconds 2
                if (-not $_.HasExited) { $_.Kill() }
            } catch {
                Write-Host "Could not stop Kingdom Two Crowns process $($_.Id): $($_.Exception.Message)"
            }
        }
}

function Add-DefenderExclusion {
    param([Parameter(Mandatory=$true)][string]$GameDir)

    $gamePath = (Resolve-Path -LiteralPath $GameDir).Path.TrimEnd('\')

    try {
        $existing = (Get-MpPreference -ErrorAction Stop).ExclusionPath
        if ($existing) {
            $normalized = @($existing | ForEach-Object { $_.TrimEnd('\') })
            if ($normalized -contains $gamePath) {
                Write-Host "Windows Defender exclusion already present: $gamePath"
                return
            }
        }
    } catch {
        Write-Host "Could not read current Windows Defender exclusions: $($_.Exception.Message)"
    }

    Write-Host "Adding required Windows Defender exclusion: $gamePath"
    Write-Host 'KingdomMod builds unsigned mod DLLs locally. Without this exclusion, Defender can quarantine them before MelonLoader can run them.'

    $isAdmin = ([System.Security.Principal.WindowsPrincipal]([System.Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)

    if ($isAdmin) {
        if (Test-DefenderExclusionPresent -GameDir $gamePath) {
            Write-Host "Windows Defender exclusion already present: $gamePath"
            return
        }
        try {
            Add-MpPreference -ExclusionPath $gamePath -ErrorAction Stop
        } catch {
            if (Test-DefenderExclusionPresent -GameDir $gamePath) {
                Write-Host "Windows Defender exclusion already present: $gamePath"
                return
            }
            throw
        }
        Assert-DefenderExclusionPresent -GameDir $gamePath
        $script:CleanupAddedDefenderExclusion = $true
    } else {
        $tmpPs1 = Join-Path ([System.IO.Path]::GetTempPath()) "kingdommod-defender-$([guid]::NewGuid()).ps1"
        $resultPath = Join-Path ([System.IO.Path]::GetTempPath()) "kingdommod-defender-result-$([guid]::NewGuid()).txt"
        $escapedGamePath = $gamePath.Replace("'", "''")
        $escapedResultPath = $resultPath.Replace("'", "''")
        Set-Content -LiteralPath $tmpPs1 -Encoding UTF8 -Value @"
`$ErrorActionPreference = 'Stop'
try {
    `$gamePath = '$escapedGamePath'
    `$resultPath = '$escapedResultPath'
    `$existing = (Get-MpPreference -ErrorAction Stop).ExclusionPath
    `$normalized = @(`$existing | ForEach-Object { `$_.TrimEnd('\') })
    if (`$normalized -contains `$gamePath.TrimEnd('\')) {
        Set-Content -LiteralPath `$resultPath -Value 'OK_ALREADY' -Encoding ASCII
        exit 0
    }
    try {
        Add-MpPreference -ExclusionPath `$gamePath -ErrorAction Stop
    } catch {
        `$existing = (Get-MpPreference -ErrorAction Stop).ExclusionPath
        `$normalized = @(`$existing | ForEach-Object { `$_.TrimEnd('\') })
        if (`$normalized -contains `$gamePath.TrimEnd('\')) {
            Set-Content -LiteralPath `$resultPath -Value 'OK_ALREADY' -Encoding ASCII
            exit 0
        }
        throw
    }
    `$existing = (Get-MpPreference -ErrorAction Stop).ExclusionPath
    `$normalized = @(`$existing | ForEach-Object { `$_.TrimEnd('\') })
    if (`$normalized -notcontains `$gamePath.TrimEnd('\')) {
        throw "Windows Defender did not report the exclusion after adding it: `$gamePath"
    }
    Set-Content -LiteralPath `$resultPath -Value 'OK_ADDED' -Encoding ASCII
} catch {
    Set-Content -LiteralPath '$escapedResultPath' -Value `$_.Exception.Message -Encoding UTF8
    exit 1
}
"@
        try {
            $proc = Start-Process -FilePath 'powershell.exe' `
                -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File', $tmpPs1) `
                -Verb RunAs -Wait -PassThru
            if ($proc.ExitCode -ne 0) {
                $detail = ''
                if (Test-Path -LiteralPath $resultPath) {
                    $detail = (Get-Content -LiteralPath $resultPath -Raw -ErrorAction SilentlyContinue).Trim()
                }
                if (-not $detail) { $detail = "exit code $($proc.ExitCode)" }
                throw "The elevated Defender exclusion command failed: $detail"
            }
            if (-not (Test-Path -LiteralPath $resultPath)) {
                throw 'The elevated Defender exclusion command did not return a verification result.'
            }
            $result = (Get-Content -LiteralPath $resultPath -Raw -ErrorAction Stop).Trim()
            if ($result -ne 'OK_ADDED' -and $result -ne 'OK_ALREADY') {
                throw "The elevated Defender exclusion command did not verify successfully: $result"
            }
            $script:CleanupAddedDefenderExclusion = ($result -eq 'OK_ADDED')
        } finally {
            Remove-Item -LiteralPath $tmpPs1 -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue
        }
    }

    if (-not $isAdmin) {
        Write-Host "Windows Defender exclusion added and verified by elevated helper: $gamePath"
        return
    }

    Write-Host "Windows Defender exclusion added: $gamePath"
}

function Assert-DefenderExclusionPresent {
    param([Parameter(Mandatory=$true)][string]$GameDir)

    $gamePath = (Resolve-Path -LiteralPath $GameDir).Path.TrimEnd('\')
    $existing = (Get-MpPreference -ErrorAction Stop).ExclusionPath
    $normalized = @($existing | ForEach-Object { $_.TrimEnd('\') })
    if ($normalized -notcontains $gamePath) {
        throw "Windows Defender exclusion was not added or could not be verified: $gamePath"
    }
}

function Test-DefenderExclusionPresent {
    param([Parameter(Mandatory=$true)][string]$GameDir)

    try {
        $gamePath = (Resolve-Path -LiteralPath $GameDir).Path.TrimEnd('\')
        $existing = (Get-MpPreference -ErrorAction Stop).ExclusionPath
        $normalized = @($existing | ForEach-Object { $_.TrimEnd('\') })
        return ($normalized -contains $gamePath)
    } catch {
        return $false
    }
}

function Show-DefenderExclusionManualWarning {
    param(
        [Parameter(Mandatory=$true)][string]$GameDir,
        [Parameter(Mandatory=$true)][string]$Reason
    )

    $message = @"
KingdomMod could not automatically add or verify the Windows Defender exclusion for:

$GameDir

Reason:
$Reason

The install will continue. If KingdomMod or MelonLoader DLLs are later quarantined, add this folder manually in Windows Security:

Virus & threat protection -> Manage settings -> Exclusions -> Add or remove exclusions -> Add an exclusion -> Folder
"@

    Write-Warning $message
    if ($MsiUiLevel -lt 4) { return }

    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        [System.Windows.Forms.MessageBox]::Show(
            $message,
            'KingdomMod Defender exclusion',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        ) | Out-Null
    } catch {
        try {
            $shell = New-Object -ComObject WScript.Shell
            $shell.Popup($message, 0, 'KingdomMod Defender exclusion', 48) | Out-Null
        } catch {
            Write-Host "Could not show Defender exclusion warning: $($_.Exception.Message)"
        }
    }
}

function Get-BepInExMarkers {
    param([Parameter(Mandatory=$true)][string]$GameDir)

    # BepInEx (via UnityDoorstop) and MelonLoader use different proxy DLLs
    # (winhttp.dll vs version.dll), so their files coexist in the game folder,
    # but both bootstrap their own runtime and IL2CPP interop generation.
    # Running both at once is unsupported: one loader can win and the other
    # fail, or the game can crash. Detect the markers so the user is warned
    # before the installer changes anything or launches the setup pass.
    $markers = @()
    if (Test-Path -LiteralPath (Join-Path $GameDir 'BepInEx') -PathType Container) {
        $markers += 'BepInEx folder'
    }
    if ((Test-Path -LiteralPath (Join-Path $GameDir 'winhttp.dll')) -and
        (Test-Path -LiteralPath (Join-Path $GameDir 'doorstop_config.ini'))) {
        $markers += 'winhttp.dll + doorstop_config.ini (UnityDoorstop)'
    }
    if (Test-Path -LiteralPath (Join-Path $GameDir '.doorstop_version')) {
        $markers += '.doorstop_version'
    }
    return $markers
}

function Confirm-NoBepInExConflict {
    param([Parameter(Mandatory=$true)][string]$GameDir)

    $markers = @(Get-BepInExMarkers -GameDir $GameDir)
    if ($markers.Count -eq 0) { return }

    $message = @"
BepInEx appears to be installed in this game folder:

$GameDir

Detected: $($markers -join '; ')

KingdomMod is built on MelonLoader. BepInEx and MelonLoader cannot reliably run at the same time: the game may crash, or one loader's mods may stop working. KingdomMod does not remove or change your BepInEx install.

If you use BepInEx mods (for example from Nexus Mods), they will not work together with KingdomMod until loader coexistence is supported. To use KingdomMod, remove BepInEx first (the BepInEx folder, winhttp.dll, doorstop_config.ini, and .doorstop_version if present), then run this installer again.

Choose Yes to continue installing KingdomMod anyway, or No to cancel without changing anything.
"@

    Write-Warning $message
    if (Test-InstallerTruthy -Value $BepInExWarningShown) {
        Write-Host 'BepInEx warning was already shown by the MSI preflight before any files were installed; continuing as the user chose there.'
        return
    }
    if ($MsiUiLevel -lt 4) {
        Write-Host 'Quiet install: continuing despite the BepInEx warning above.'
        return
    }

    $continue = $null
    # Test fixture hook (never set by the MSI): KM_BEPINEX_DIALOG=Yes|No|Fail
    # exercises the interactive branches without a person clicking.
    if ($env:KM_BEPINEX_DIALOG -eq 'Yes') { $continue = $true }
    elseif ($env:KM_BEPINEX_DIALOG -eq 'No') { $continue = $false }
    elseif ($env:KM_BEPINEX_DIALOG -eq 'Fail') { $continue = $null }
    else {
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $result = [System.Windows.Forms.MessageBox]::Show(
            $message,
            'KingdomMod: BepInEx detected',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button2
        )
        $continue = ($result -eq [System.Windows.Forms.DialogResult]::Yes)
    } catch {
        try {
            $shell = New-Object -ComObject WScript.Shell
            # 4 = Yes/No buttons, 48 = warning icon, 256 = second button (No) default.
            $result = $shell.Popup($message, 0, 'KingdomMod: BepInEx detected', 308)
            $continue = ($result -eq 6)
        } catch {
            Write-Host "Could not show BepInEx warning dialog: $($_.Exception.Message)"
        }
    }
    }

    if ($null -eq $continue) {
        throw 'BepInEx was detected in the game folder and the installer could not ask whether to continue. Remove BepInEx (the BepInEx folder, winhttp.dll, doorstop_config.ini, and .doorstop_version if present) or run the installer interactively. Full log: ' + $logPath
    }
    if (-not $continue) {
        throw 'Installation cancelled by the user because BepInEx is installed in the game folder. Nothing was changed.'
    }
    Write-Host 'User chose to continue installing KingdomMod despite the BepInEx warning.'
}

function Set-OfflineGeneration {
    param(
        [Parameter(Mandatory=$true)][string]$GameDir,
        [Parameter(Mandatory=$true)][bool]$Enabled
    )

    $value = if ($Enabled) { 'true' } else { 'false' }
    $userDataDir = Join-Path $GameDir 'UserData'
    $loaderCfg = Join-Path $userDataDir 'Loader.cfg'
    New-Item -ItemType Directory -Force -Path $userDataDir | Out-Null

    if (Test-Path $loaderCfg) {
        $cfg = Get-Content $loaderCfg -Raw
        if ($cfg -match '(?m)^\s*force_offline_generation\s*=') {
            $cfg = [regex]::Replace($cfg, '(?m)^(\s*force_offline_generation\s*=\s*).*$', "`${1}$value")
        } elseif ($cfg -match '(?m)^\[unityengine\]') {
            $cfg = [regex]::Replace($cfg, '(?m)^\[unityengine\]\s*$', "[unityengine]`r`nforce_offline_generation = $value", 1)
        } else {
            $cfg = $cfg.TrimEnd() + "`r`n`r`n[unityengine]`r`nforce_offline_generation = $value`r`n"
        }
        Set-Content -LiteralPath $loaderCfg -Value $cfg -Encoding UTF8 -NoNewline
    } else {
        Set-Content -LiteralPath $loaderCfg -Value "[unityengine]`r`nforce_offline_generation = $value`r`n" -Encoding UTF8 -NoNewline
    }
}

function Install-PatchedCpp2IL {
    param(
        [Parameter(Mandatory=$true)][string]$GameDir,
        [Parameter(Mandatory=$true)][string]$SourceRoot
    )

    $staleCpp2IlSource = Join-Path $SourceRoot 'build\_tools\Cpp2IL-src'
    if (Test-Path -LiteralPath $staleCpp2IlSource) {
        Write-Host "Removing stale Cpp2IL source cache: $staleCpp2IlSource"
        Remove-Item -LiteralPath $staleCpp2IlSource -Recurse -Force -ErrorAction Stop
    }

    $script = Join-Path $SourceRoot 'tools\install-patched-cpp2il.ps1'
    if (-not (Test-Path $script)) {
        throw "Missing patched Cpp2IL source installer script: $script"
    }

    Write-Host 'Building and installing patched Cpp2IL from source on this machine...'
    # Bounded: a hung nested build must not stall the MSI forever. The nested script's own dotnet builds have shorter timeouts.
    $nestedExit = Invoke-ProcessWithHeartbeat -FilePath (Join-Path $PSHOME 'powershell.exe') `
        -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script, '-GameDir', $GameDir) `
        -Label 'patched Cpp2IL setup' -TimeoutSec 2100 -LogHint $logPath
    if ($nestedExit -ne 0) { throw "Patched Cpp2IL source build/install failed (exit code $nestedExit). Full log: $logPath" }
}

function Test-PatchedCpp2ILReady {
    param([Parameter(Mandatory=$true)][string]$GameDir)

    $target = Join-Path $GameDir 'MelonLoader\Dependencies\Il2CppAssemblyGenerator\Cpp2IL'
    if (-not (Test-Path -LiteralPath (Join-Path $target 'Cpp2IL.exe'))) { return $false }
    if (-not (Test-Path -LiteralPath (Join-Path $target 'Cpp2IL.original.exe'))) { return $false }
    if (-not (Test-Path -LiteralPath (Join-Path $target 'Plugins\Cpp2IL.Plugin.StrippedCodeRegSupport.dll'))) { return $false }
    return $true
}

function Test-GeneratedInteropReady {
    param([Parameter(Mandatory=$true)][string]$GameDir)

    $gen = Join-Path $GameDir 'MelonLoader\Il2CppAssemblies'
    if (-not (Test-Path -LiteralPath $gen)) { return $false }

    # After a game update the cache is stale: MelonLoader records the hash of the
    # GameAssembly.dll it generated from, so regenerate when that no longer matches.
    $genCfg = Join-Path $GameDir 'MelonLoader\Dependencies\Il2CppAssemblyGenerator\Config.cfg'
    $gameAsm = Join-Path $GameDir 'GameAssembly.dll'
    if ((Test-Path -LiteralPath $genCfg) -and (Test-Path -LiteralPath $gameAsm)) {
        $m = [regex]::Match((Get-Content -LiteralPath $genCfg -Raw), '(?m)^\s*GameAssemblyHash\s*=\s*"([0-9A-Fa-f]+)"')
        if ($m.Success) {
            $live = (Get-FileHash -LiteralPath $gameAsm -Algorithm SHA512).Hash
            if ($live -ne $m.Groups[1].Value.ToUpperInvariant()) {
                Write-Host 'Generated interop is stale (game was updated); regenerating.'
                return $false
            }
        }
    }

    if (Test-Path -LiteralPath (Join-Path $gen 'Il2Cppmscorlib.dll')) { return $true }
    if (Test-Path -LiteralPath (Join-Path $gen 'Assembly-CSharp.dll')) { return $true }

    return (@(Get-ChildItem -LiteralPath $gen -File -Filter '*.dll' -ErrorAction SilentlyContinue).Count -ge 10)
}

function Clear-InteropGenerationState {
    param([Parameter(Mandatory=$true)][string]$GameDir)

    foreach ($cache in @(
        (Join-Path $GameDir 'MelonLoader\Il2CppAssemblies'),
        (Join-Path $GameDir 'MelonLoader\Dependencies\Il2CppAssemblyGenerator\Cpp2IL\cpp2il_out'),
        (Join-Path $GameDir 'MelonLoader\Dependencies\Il2CppAssemblyGenerator\AssemblyGenerator.cfg'),
        (Join-Path $GameDir 'MelonLoader\Dependencies\Il2CppAssemblyGenerator\Config.cfg')
    )) {
        if (Test-Path -LiteralPath $cache) {
            Write-Host "Removing stale interop generation state: $cache"
            Remove-Item -LiteralPath $cache -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Write-MelonLoaderLogTail {
    param(
        [Parameter(Mandatory=$true)][string]$GameDir,
        [int]$Tail = 120
    )

    $log = Join-Path $GameDir 'MelonLoader\Latest.log'
    if (-not (Test-Path -LiteralPath $log)) {
        Write-Host "MelonLoader Latest.log was not found: $log"
        return
    }

    Write-Host "Last $Tail lines from MelonLoader Latest.log:"
    Get-Content -LiteralPath $log -Tail $Tail -ErrorAction SilentlyContinue |
        ForEach-Object { Write-Host "  $_" }
}

function Test-UnityDependenciesReady {
    param([Parameter(Mandatory=$true)][string]$GameDir)

    $dir = Join-Path $GameDir 'MelonLoader\Dependencies\Il2CppAssemblyGenerator\UnityDependencies'
    if (-not (Test-Path -LiteralPath $dir)) { return $false }
    if (-not (Test-Path -LiteralPath (Join-Path $dir 'UnityEngine.CoreModule.dll'))) { return $false }
    return (@(Get-ChildItem -LiteralPath $dir -File -Filter '*.dll' -ErrorAction SilentlyContinue).Count -ge 50)
}

function Install-PinnedUnityDependencies {
    param([Parameter(Mandatory=$true)][string]$GameDir)

    if (Test-UnityDependenciesReady -GameDir $GameDir) {
        Write-Host 'Pinned UnityDependencies are already present.'
        return $true
    }

    $generatorDir = Join-Path $GameDir 'MelonLoader\Dependencies\Il2CppAssemblyGenerator'
    New-Item -ItemType Directory -Force -Path $generatorDir | Out-Null

    $zipName = "UnityDependencies_$UnityDependenciesVersion.zip"
    $zip = Join-Path $generatorDir $zipName
    $url = "https://github.com/LavaGang/MelonLoader.UnityDependencies/releases/download/$UnityDependenciesVersion/Managed.zip"
    Invoke-DownloadFile -Uri $url -OutFile $zip -Stage "Downloading pinned UnityDependencies: $UnityDependenciesVersion" -ExpectedSha512 $UnityDependenciesSha512

    $target = Join-Path $generatorDir 'UnityDependencies'
    if (Test-Path -LiteralPath $target) {
        Write-Host "Removing stale UnityDependencies folder: $target"
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction Stop
    }

    Write-Host "Extracting pinned UnityDependencies: $UnityDependenciesVersion..."
    Expand-Archive -LiteralPath $zip -DestinationPath $target -Force
    if (-not (Test-UnityDependenciesReady -GameDir $GameDir)) {
        throw "Pinned UnityDependencies extraction did not produce a usable dependency folder: $target"
    }

    return $true
}

function Show-SetupLaunchNotice {
    param([Parameter(Mandatory=$true)][string]$GameDir)

    if ($script:SetupLaunchNoticeShown) { return }
    $script:SetupLaunchNoticeShown = $true
    if ($MsiUiLevel -lt 4) { return }

    $message = @"
KingdomMod must briefly start Kingdom Two Crowns to let MelonLoader generate game references.

The installer will close the game automatically when that setup pass is finished.

Please do not close the game while setup is running.
"@

    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        [System.Windows.Forms.MessageBox]::Show(
            $message,
            'KingdomMod setup',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        ) | Out-Null
    } catch {
        try {
            $shell = New-Object -ComObject WScript.Shell
            $shell.Popup($message, 0, 'KingdomMod setup', 64) | Out-Null
        } catch {
            Write-Host "Could not show setup launch notice: $($_.Exception.Message)"
        }
    }
}

function Invoke-InteropSetupLaunch {
    param(
        [Parameter(Mandatory=$true)][string]$GameDir,
        [Parameter(Mandatory=$true)][int]$LaunchTimeoutSec,
        [Parameter(Mandatory=$true)][bool]$OfflineGeneration
    )

    Set-OfflineGeneration -GameDir $GameDir -Enabled $OfflineGeneration

    $exe = Join-Path $GameDir 'KingdomTwoCrowns.exe'
    $log = Join-Path $GameDir 'MelonLoader\Latest.log'
    $mode = if ($OfflineGeneration) { 'offline' } else { 'online' }
    Write-Host "Running controlled Kingdom Two Crowns setup pass to generate IL2CPP references ($mode)..."
    Show-SetupLaunchNotice -GameDir $GameDir

    $oldSteamAppId = $env:SteamAppId
    $oldSteamGameId = $env:SteamGameId
    $env:SteamAppId = '701160'
    $env:SteamGameId = '701160'
    try {
        $proc = Start-Process -FilePath $exe -WindowStyle Minimized -PassThru
    } finally {
        if ($null -eq $oldSteamAppId) { Remove-Item Env:\SteamAppId -ErrorAction SilentlyContinue } else { $env:SteamAppId = $oldSteamAppId }
        if ($null -eq $oldSteamGameId) { Remove-Item Env:\SteamGameId -ErrorAction SilentlyContinue } else { $env:SteamGameId = $oldSteamGameId }
    }

    try {
        $deadline = (Get-Date).AddSeconds($LaunchTimeoutSec)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 2
            if (Test-GeneratedInteropReady -GameDir $GameDir) { return $true }

            if ($log -and (Test-Path -LiteralPath $log)) {
                $tail = (Get-Content -LiteralPath $log -Tail 200 -ErrorAction SilentlyContinue) -join "`n"
                if ($tail -match 'You must install or update \.NET to run this application' -and
                    $tail -match "App:\s+.*\\Cpp2IL\\Cpp2IL\.exe" -and
                    $tail -match "Framework:\s+'Microsoft\.NETCore\.App', version '8\.0\.0'") {
                    throw 'MelonLoader could not run patched Cpp2IL because its private .NET runtime is missing .NET 8. The installer attempted to install that runtime; see the KingdomMod installer log and MelonLoader Latest.log for details.'
                }

                if ($tail -match 'No Support Module Loaded!' -or
                    $tail -match 'Assembly is up to date\. No Generation Needed\.' -or
                    $tail -match 'Loading Mods\.\.\.\s+0 Mods loaded\.') {
                    Write-Host 'MelonLoader setup pass reached a terminal state without usable generated refs; stopping it for a clean retry.'
                    break
                }
            }

            if ($proc -and $proc.HasExited) { break }
        }
    } finally {
        if ($proc -and -not $proc.HasExited) {
            try { $proc.CloseMainWindow() | Out-Null } catch { }
            Start-Sleep -Seconds 2
            if (-not $proc.HasExited) {
                try { $proc.Kill() } catch { }
            }
        }
        Stop-GameProcesses -GameDir $GameDir
    }

    return (Test-GeneratedInteropReady -GameDir $GameDir)
}

function Generate-Refs {
    param(
        [Parameter(Mandatory=$true)][string]$GameDir,
        [Parameter(Mandatory=$true)][string]$SourceRoot,
        [Parameter(Mandatory=$true)][int]$LaunchTimeoutSec
    )

    $gen = Join-Path $GameDir 'MelonLoader\Il2CppAssemblies'
    $refs = Join-Path $SourceRoot 'refs'

    if (-not (Test-GeneratedInteropReady -GameDir $GameDir)) {
        $offlineReady = $false
        try {
            $offlineReady = Install-PinnedUnityDependencies -GameDir $GameDir
        } catch {
            Write-Host "Could not prepare pinned UnityDependencies for offline generation: $($_.Exception.Message)"
            Write-Host 'Falling back to MelonLoader online dependency resolution for this install.'
        }

        Clear-InteropGenerationState -GameDir $GameDir
        $generated = Invoke-InteropSetupLaunch -GameDir $GameDir -LaunchTimeoutSec $LaunchTimeoutSec -OfflineGeneration $offlineReady

        if (-not $generated) {
            Write-Host 'Setup pass did not produce refs; clearing stale state and retrying once with online dependency resolution.'
            Clear-InteropGenerationState -GameDir $GameDir
            $generated = Invoke-InteropSetupLaunch -GameDir $GameDir -LaunchTimeoutSec $LaunchTimeoutSec -OfflineGeneration $false
        }

        if (-not $generated) {
            Write-MelonLoaderLogTail -GameDir $GameDir
            throw "Interop assemblies were not generated within $LaunchTimeoutSec seconds. The setup pass was stopped automatically; see $logPath and the MelonLoader Latest.log for details."
        }
    }

    New-Item -ItemType Directory -Force -Path $refs | Out-Null
    $patterns = @(
        (Join-Path $gen '*.dll'),
        (Join-Path $GameDir 'MelonLoader\net6\MelonLoader.dll'),
        (Join-Path $GameDir 'MelonLoader\net6\Il2CppInterop.Runtime.dll'),
        (Join-Path $GameDir 'MelonLoader\net6\Il2CppInterop.Common.dll'),
        (Join-Path $GameDir 'MelonLoader\net6\0Harmony.dll')
    )

    foreach ($pattern in $patterns) {
        Get-ChildItem $pattern -ErrorAction SilentlyContinue |
            Copy-Item -Destination $refs -Force
    }

    if (-not (Test-Path (Join-Path $refs 'Il2Cppmscorlib.dll'))) {
        throw 'Failed to collect generated references into the installer source tree.'
    }

    Set-OfflineGeneration -GameDir $GameDir -Enabled $true
}

$game = Resolve-GameDir -Path $GameDir
$exe = Join-Path $game 'KingdomTwoCrowns.exe'
if (-not (Test-Path $exe)) {
    throw "The selected folder is not a Kingdom Two Crowns install: $game"
}

# Warn before changing anything (Defender exclusion, MelonLoader install, or
# the setup launch) if BepInEx is present: it conflicts with MelonLoader.
$script:InstallStage = 'checking for BepInEx'
Confirm-NoBepInExConflict -GameDir $game
# Rollback ownership starts only after the user has accepted continuing, so
# declining the warning cannot trigger cleanup against their game folder.
$script:CleanupGameDir = $game

if ($script:IsUpgradeInstall) {
    Write-Host "Existing KingdomMod install detected at '$PreviousInstallFolder'; skipping Defender exclusion setup."
} else {
    if ($DefenderExclusionAccepted -ne '1') {
        throw 'Windows Defender exclusion consent was not provided. KingdomMod installation cannot continue.'
    }
    $script:InstallStage = 'adding Windows Defender exclusion'
    try {
        Add-DefenderExclusion -GameDir $game
    } catch {
        Show-DefenderExclusionManualWarning -GameDir $game -Reason $_.Exception.Message
    }
}

$script:InstallStage = 'validating MSI support payload'
$support = Join-Path $game '.kingdommod-installer'
$script:CleanupSupportDir = $support
$sourceRoot = Join-Path $support 'source'
$zip = Join-Path $support 'MelonLoader.x64.zip'
if (-not (Test-Path $zip)) {
    throw "Missing bundled MelonLoader payload: $zip"
}
if (-not (Test-Path (Join-Path $sourceRoot 'KingdomMod.sln'))) {
    throw "Missing bundled KingdomMod source payload: $sourceRoot"
}

$script:InstallStage = 'resolving .NET 8 SDK'
$dotnet = Resolve-Dotnet -SupportDir $support -AllowMissing -MinimumSdkMajor 8
if (-not $dotnet) {
    $script:InstallStage = 'downloading setup-time .NET 8 SDK'
    Install-SetupDotnetSdk -SupportDir $support -DotNetSdkVersion $DotNetSdkVersion
    Enable-BundledDotnetSdk -SupportDir $support
    $dotnet = Resolve-Dotnet -SupportDir $support -MinimumSdkMajor 8
} elseif (Test-Path (Join-Path (Resolve-InstallerCacheDir -SupportDir $support) 'dotnet\dotnet.exe')) {
    Enable-BundledDotnetSdk -SupportDir $support
}

$mlDir = Join-Path $game 'MelonLoader'
$versionDll = Join-Path $game 'version.dll'
$ownsMarker = Join-Path $support 'owns-melonloader'
$previousOwnedMelonLoader = (Test-InstallerTruthy -Value $PreviousOwnsMelonLoader) -or -not [string]::IsNullOrWhiteSpace($PreviousLegacyOwnsMelonLoader)
$installerOwnsMelonLoader = $false

if ((Test-Path $mlDir) -or (Test-Path $versionDll)) {
    if ($previousOwnedMelonLoader) {
        Write-Host 'Existing MelonLoader was previously installed by KingdomMod MSI; preserving installer ownership.'
        $installerOwnsMelonLoader = $true
        Set-Content -LiteralPath $ownsMarker -Value "KingdomMod MSI owns MelonLoader (migrated on $(Get-Date -Format o))" -Encoding UTF8
    } else {
        Write-Host 'MelonLoader already exists; KingdomMod will leave it owned by the user.'
        Remove-Item -LiteralPath $ownsMarker -Force -ErrorAction SilentlyContinue
    }
} else {
    Write-Host 'Installing bundled MelonLoader...'
    Expand-Archive -LiteralPath $zip -DestinationPath $game -Force
    $script:CleanupInstalledMelonLoader = $true
    $installerOwnsMelonLoader = $true
    Set-Content -LiteralPath $ownsMarker -Value "KingdomMod MSI installed MelonLoader on $(Get-Date -Format o)" -Encoding UTF8
}

if ($script:IsUpgradeInstall -and (Test-GeneratedInteropReady -GameDir $game)) {
    Write-Host 'Existing IL2CPP references found; skipping patched Cpp2IL setup on upgrade.'
} elseif ($script:IsUpgradeInstall -and (Test-PatchedCpp2ILReady -GameDir $game)) {
    Write-Host 'Patched Cpp2IL already installed; skipping Cpp2IL source download/build on upgrade.'
} else {
    $script:InstallStage = 'building and installing patched Cpp2IL'
    Install-PatchedCpp2IL -GameDir $game -SourceRoot $sourceRoot
}
$script:InstallStage = 'installing MelonLoader .NET runtimes'
Ensure-MelonLoaderDotnetRuntimes -GameDir $game -SupportDir $support -DotNetSdkVersion $DotNetSdkVersion
$script:InstallStage = 'generating IL2CPP references'
$script:CleanupStopGameProcesses = $true
Generate-Refs -GameDir $game -SourceRoot $sourceRoot -LaunchTimeoutSec $LaunchTimeoutSec

$script:InstallStage = 'building KingdomMod DLLs'
$dotnet = Resolve-Dotnet -SupportDir $support
Write-Host 'Building KingdomMod DLLs on this machine...'
Invoke-DotnetBuild -Dotnet $dotnet -Project (Join-Path $sourceRoot 'KingdomMod.sln') -Label 'KingdomMod solution' -TimeoutSec 1200 -LogHint $logPath

$script:InstallStage = 'copying KingdomMod DLLs'
$modsDir = Join-Path $game 'Mods'
New-Item -ItemType Directory -Force -Path $modsDir | Out-Null

$dlls = @()
$dlls += Join-Path $sourceRoot 'src\KingdomMod.Loader\bin\Release\KingdomMod.Loader.dll'
$dlls += Join-Path $sourceRoot 'src\KingdomMod.Api\bin\Release\KingdomMod.Api.dll'
$dlls += Get-ChildItem -LiteralPath (Join-Path $sourceRoot 'examples') -Directory |
    ForEach-Object {
        Get-ChildItem -LiteralPath (Join-Path $_.FullName 'bin\Release') -File -Filter 'KingdomMod.Examples.*.dll' -ErrorAction SilentlyContinue
    } |
    ForEach-Object { $_.FullName }

foreach ($dll in $dlls) {
    if (-not (Test-Path $dll)) { throw "Expected build output missing: $dll" }
    $targetDll = Join-Path $modsDir (Split-Path $dll -Leaf)
    Copy-Item -LiteralPath $dll -Destination $targetDll -Force
    $script:CleanupCopiedDlls.Add($targetDll) | Out-Null
}

Write-Host "KingdomMod built and installed. DLLs copied: $($dlls.Count)"
Stop-DotnetBuildServers -SupportDir $support
$script:InstallStage = 'recording installer state'
Set-KingdomModInstallerState -SupportDir $support -OwnsMelonLoader $installerOwnsMelonLoader -DefenderExclusionAdded $script:CleanupAddedDefenderExclusion
$script:CleanupCopiedDlls.Clear()
$script:CleanupInstalledMelonLoader = $false
$script:CleanupAddedDefenderExclusion = $false
$script:CleanupSupportDir = $null
try { Stop-Transcript | Out-Null } catch { }
