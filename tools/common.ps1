# Shared helpers for KingdomMod tooling. Dot-source this: . "$PSScriptRoot\common.ps1"

$ErrorActionPreference = 'Stop'

function Get-RepoRoot {
    return (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
}

# Try hard to locate a Kingdom Two Crowns install (Steam libraries, common paths).
function Find-GameDir {
    param([string]$Override)
    if ($Override) {
        if (Test-Path (Join-Path $Override 'GameAssembly.dll')) { return (Resolve-Path $Override).Path }
        throw "No GameAssembly.dll under -GameDir '$Override'."
    }

    $candidates = New-Object System.Collections.Generic.List[string]

    # Steam: read libraryfolders.vdf for every library, then the known app folder name.
    $steam = (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
    if (-not $steam) { $steam = 'C:\Program Files (x86)\Steam' }
    $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
    $libs = @($steam)
    if (Test-Path $vdf) {
        foreach ($m in [regex]::Matches((Get-Content $vdf -Raw), '"path"\s*"([^"]+)"')) {
            $libs += ($m.Groups[1].Value -replace '\\\\', '\')
        }
    }
    foreach ($lib in $libs | Select-Object -Unique) {
        $candidates.Add((Join-Path $lib 'steamapps\common\Kingdom Two Crowns'))
    }
    # Other storefronts (best-effort).
    $candidates.Add('C:\Program Files\Epic Games\KingdomTwoCrowns')
    $candidates.Add('C:\GOG Games\Kingdom Two Crowns')

    foreach ($c in $candidates) {
        if ($c -and (Test-Path (Join-Path $c 'GameAssembly.dll'))) { return (Resolve-Path $c).Path }
    }
    throw "Could not locate Kingdom Two Crowns. Pass -GameDir 'C:\path\to\Kingdom Two Crowns'."
}

function Get-DataDir {
    param([string]$GameDir)
    return (Join-Path $GameDir 'KingdomTwoCrowns_Data')
}

# Back up local saves before any modded launch. KTC saves live under LocalLow.
function Backup-Saves {
    param([string]$Label = (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $save = Join-Path $env:USERPROFILE 'AppData\LocalLow\noio\KingdomTwoCrowns'
    if (-not (Test-Path $save)) { Write-Host "  (no save folder found at $save - skipping backup)"; return $null }
    $dest = Join-Path (Get-RepoRoot) "build\save-backups\$Label"
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Copy-Item -Path (Join-Path $save '*') -Destination $dest -Recurse -Force
    Write-Host "  Saves backed up to $dest"
    return $dest
}

# True once MelonLoader has generated the Il2Cpp interop cache for this game
# (the marker assembly Il2Cppmscorlib.dll is the last reliable thing produced).
# Generating that cache requires a one-time ONLINE launch so MelonLoader can
# download the matching UnityDependencies zip; only after it exists is it safe
# to force offline generation.
function Test-InteropGenerated {
    param([Parameter(Mandatory)][string]$GameDir)
    return (Test-Path (Join-Path $GameDir 'MelonLoader\Il2CppAssemblies\Il2Cppmscorlib.dll'))
}

# Set MelonLoader's force_offline_generation flag in UserData\Loader.cfg.
# $Enabled=$false lets the generator reach the network (to fetch UnityDependencies
# and run); $Enabled=$true skips the flaky RemoteAPI call-home on every launch.
# Handles every cfg state: key=true/false present, [unityengine] section present
# but key absent, section absent, or the whole file missing (pre-first-launch).
function Set-OfflineGeneration {
    param(
        [Parameter(Mandatory)][string]$GameDir,
        [Parameter(Mandatory)][bool]$Enabled
    )
    $val = if ($Enabled) { 'true' } else { 'false' }
    $userDataDir = Join-Path $GameDir 'UserData'
    $loaderCfg   = Join-Path $userDataDir 'Loader.cfg'
    New-Item -ItemType Directory -Force -Path $userDataDir | Out-Null

    if (Test-Path $loaderCfg) {
        $cfg = Get-Content $loaderCfg -Raw
        if ($cfg -match "(?m)^\s*force_offline_generation\s*=\s*$val\s*$") {
            return  # already at desired value
        } elseif ($cfg -match '(?m)^\s*force_offline_generation\s*=') {
            $cfg = [regex]::Replace($cfg, '(?m)^(\s*force_offline_generation\s*=\s*).*$', "`${1}$val")
        } elseif ($cfg -match '(?m)^\[unityengine\]') {
            $cfg = [regex]::Replace($cfg, '(?m)^\[unityengine\]\s*$', "[unityengine]`r`nforce_offline_generation = $val", 1)
        } else {
            $cfg = $cfg.TrimEnd() + "`r`n`r`n[unityengine]`r`nforce_offline_generation = $val`r`n"
        }
        Set-Content -Path $loaderCfg -Value $cfg -Encoding UTF8 -NoNewline
    } else {
        Set-Content -Path $loaderCfg -Value "[unityengine]`r`nforce_offline_generation = $val`r`n" -Encoding UTF8 -NoNewline
    }
}

function Test-DotnetHasSdk {
    param([string]$Exe)
    if (-not $Exe -or -not (Test-Path $Exe)) { return $false }
    try { return [bool]((& $Exe --list-sdks 2>$null) | Where-Object { $_ -match '\S' }) }
    catch { return $false }
}

# Locate a usable dotnet. Build steps (dotnet build) need an SDK, not just a
# runtime - a runtime-only install (e.g. C:\Program Files\dotnet with only
# shared frameworks) will fail. So prefer the first candidate that actually has
# an SDK; fall back to any dotnet that exists for runtime-only uses (dotnet <dll>).
function Resolve-Dotnet {
    param([switch]$RequireSdk)
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($env:DOTNET_ROOT) { $candidates.Add((Join-Path $env:DOTNET_ROOT 'dotnet.exe')) }
    # Repo-local toolchain: a sibling '.tools\dotnet' next to the repo root.
    $candidates.Add((Join-Path (Split-Path (Get-RepoRoot) -Parent) '.tools\dotnet\dotnet.exe'))
    $cmd = Get-Command dotnet -ErrorAction SilentlyContinue
    if ($cmd) { $candidates.Add($cmd.Source) }
    $candidates.Add('C:\Program Files\dotnet\dotnet.exe')

    foreach ($c in $candidates) { if (Test-DotnetHasSdk $c) { return $c } }
    if ($RequireSdk) {
        throw "No .NET SDK found (checked DOTNET_ROOT, .tools\dotnet, PATH, Program Files). Install from https://dotnet.microsoft.com/download"
    }
    foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { return $c } }
    throw "No .NET runtime or SDK found. Install from https://dotnet.microsoft.com/download"
}

# ---- BEGIN Invoke-DotnetBuild helper (keep in sync with installer/scripts/BuildAndInstallKingdomMod.ps1) ----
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
