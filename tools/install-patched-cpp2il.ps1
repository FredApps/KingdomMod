<#
.SYNOPSIS
  Builds and installs KingdomMod's patched Cpp2IL into MelonLoader's Il2CppAssemblyGenerator.

.DESCRIPTION
  Kingdom Two Crowns 2.4.0 contains stripped property metadata that crashes the
  Cpp2IL version pulled by MelonLoader during interop generation. This script
  downloads upstream Cpp2IL source, applies KingdomMod's source patch locally,
  builds it, and installs only the local build into the user's game folder.
#>
param(
    [string]$GameDir,
    [string]$Cpp2IlVersion = '2022.1.0-pre-release.21'
)
. "$PSScriptRoot\common.ps1"

$ProgressPreference = 'SilentlyContinue'

$root = Get-RepoRoot
$game = Find-GameDir -Override $GameDir
$srcRoot = Join-Path $root 'build\_tools\Cpp2IL-src'
$source = Join-Path $srcRoot 'Cpp2IL\bin\Release\net8.0'
$pluginSource = Join-Path $srcRoot 'Cpp2IL.Plugin.StrippedCodeRegSupport\bin\Release\net8.0'
$target = Join-Path $game 'MelonLoader\Dependencies\Il2CppAssemblyGenerator\Cpp2IL'

function Invoke-DownloadFile {
    param(
        [Parameter(Mandatory=$true)][string]$Uri,
        [Parameter(Mandatory=$true)][string]$OutFile,
        [Parameter(Mandatory=$true)][string]$Stage
    )

    $lastError = $null
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            Write-Host "$Stage (attempt $attempt/3)..."
            Invoke-WebRequest -Uri $Uri -OutFile $OutFile -Headers @{ 'User-Agent' = 'kingdommod-cpp2il-builder' }
            if ((Test-Path -LiteralPath $OutFile) -and ((Get-Item -LiteralPath $OutFile).Length -gt 0)) { return }
            throw "Downloaded file is missing or empty: $OutFile"
        } catch {
            $lastError = $_.Exception.Message
            Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds ([Math]::Min(10, $attempt * 2))
        }
    }

    throw "$Stage failed after 3 attempts: $lastError"
}

function Test-ZipArchive {
    param([Parameter(Mandatory=$true)][string]$Path)

    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
        $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
        try {
            return ($zip.Entries.Count -gt 0)
        } finally {
            $zip.Dispose()
        }
    } catch {
        return $false
    }
}

function Replace-ExactText {
    param(
        [Parameter(Mandatory=$true)][string]$Path,
        [Parameter(Mandatory=$true)][string]$Old,
        [Parameter(Mandatory=$true)][string]$New
    )

    $text = Get-Content -LiteralPath $Path -Raw
    if ($text.Contains($New)) { return }
    if (-not $text.Contains($Old)) {
        throw "Could not apply KingdomMod Cpp2IL patch to '$Path'; expected source text was not found."
    }
    Set-Content -LiteralPath $Path -Value ($text.Replace($Old, $New)) -Encoding UTF8 -NoNewline
}

function Replace-RegexText {
    param(
        [Parameter(Mandatory=$true)][string]$Path,
        [Parameter(Mandatory=$true)][string]$Pattern,
        [Parameter(Mandatory=$true)][string]$Replacement,
        [Parameter(Mandatory=$true)][string]$Description,
        [string]$AlreadyPatchedPattern
    )

    $text = Get-Content -LiteralPath $Path -Raw
    if ($AlreadyPatchedPattern -and $text -match $AlreadyPatchedPattern) { return }
    $newText = [regex]::Replace($text, $Pattern, $Replacement, 1)
    if ($newText -eq $text) {
        throw "Could not apply KingdomMod Cpp2IL patch to '$Path'; $Description was not found."
    }
    Set-Content -LiteralPath $Path -Value $newText -Encoding UTF8 -NoNewline
}

function Set-TargetFrameworkText {
    param(
        [Parameter(Mandatory=$true)][string]$Path,
        [Parameter(Mandatory=$true)][string]$Element,
        [Parameter(Mandatory=$true)][string]$Value
    )

    $text = Get-Content -LiteralPath $Path -Raw
    $pattern = "<$Element>[^<]+</$Element>"
    $replacement = "<$Element>$Value</$Element>"
    if ($text -match [regex]::Escape($replacement)) { return }
    if ($text -notmatch $pattern) {
        throw "Could not find <$Element> in '$Path'."
    }
    Set-Content -LiteralPath $Path -Value ([regex]::Replace($text, $pattern, $replacement, 1)) -Encoding UTF8 -NoNewline
}

function Set-XmlElementText {
    param(
        [Parameter(Mandatory=$true)][string]$Path,
        [Parameter(Mandatory=$true)][string]$Element,
        [Parameter(Mandatory=$true)][string]$Value
    )

    $text = Get-Content -LiteralPath $Path -Raw
    $pattern = "<$Element>[^<]*</$Element>"
    $replacement = "<$Element>$Value</$Element>"
    if ($text -match [regex]::Escape($replacement)) { return }
    if ($text -match $pattern) {
        Set-Content -LiteralPath $Path -Value ([regex]::Replace($text, $pattern, $replacement, 1)) -Encoding UTF8 -NoNewline
        return
    }

    $insertPattern = '</PropertyGroup>'
    if ($text -notmatch $insertPattern) {
        throw "Could not find a PropertyGroup in '$Path' while setting <$Element>."
    }
    $insert = "        <$Element>$Value</$Element>`r`n    </PropertyGroup>"
    Set-Content -LiteralPath $Path -Value ([regex]::Replace($text, $insertPattern, $insert, 1)) -Encoding UTF8 -NoNewline
}

function Set-GlobalJsonSdk {
    param([Parameter(Mandatory=$true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        Set-Content -LiteralPath $Path -Value "{`r`n  `"sdk`": {`r`n    `"version`": `"8.0.0`",`r`n    `"rollForward`": `"latestMajor`",`r`n    `"allowPrerelease`": false`r`n  }`r`n}`r`n" -Encoding UTF8 -NoNewline
        return
    }

    $json = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    if (-not $json.sdk) {
        $json | Add-Member -MemberType NoteProperty -Name sdk -Value ([pscustomobject]@{})
    }
    $json.sdk | Add-Member -MemberType NoteProperty -Name version -Value '8.0.0' -Force
    $json.sdk | Add-Member -MemberType NoteProperty -Name rollForward -Value 'latestMajor' -Force
    if ($null -eq $json.sdk.allowPrerelease) {
        $json.sdk | Add-Member -MemberType NoteProperty -Name allowPrerelease -Value $false
    }
    Set-Content -LiteralPath $Path -Value ($json | ConvertTo-Json -Depth 8) -Encoding UTF8
}

function Ensure-Cpp2IlSource {
    $project = Join-Path $srcRoot 'Cpp2IL\Cpp2IL.csproj'
    $tools = Join-Path $root 'build\_tools'

    # Keep KingdomMod's Directory.Build.props from leaking into downloaded
    # third-party source. Cpp2IL must build before refs/ exists in the MSI flow.
    $propsBoundary = Join-Path $tools 'Directory.Build.props'
    New-Item -ItemType Directory -Force -Path $tools | Out-Null
    Set-Content -LiteralPath $propsBoundary -Value '<Project />' -Encoding UTF8 -NoNewline

    if (Test-Path $project) { return }

    $zip = Join-Path $tools "Cpp2IL-$Cpp2IlVersion.zip"
    $url = "https://github.com/SamboyCoding/Cpp2IL/archive/refs/tags/$Cpp2IlVersion.zip"
    Invoke-DownloadFile -Uri $url -OutFile $zip -Stage "Downloading pinned Cpp2IL source ($Cpp2IlVersion)"
    if (-not (Test-ZipArchive -Path $zip)) {
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
        Invoke-DownloadFile -Uri $url -OutFile $zip -Stage "Re-downloading corrupt Cpp2IL source archive ($Cpp2IlVersion)"
        if (-not (Test-ZipArchive -Path $zip)) {
            throw "Downloaded Cpp2IL archive is not a valid zip file: $zip"
        }
    }

    $extract = Join-Path $tools "Cpp2IL-$Cpp2IlVersion"
    Remove-Item -LiteralPath $extract -Recurse -Force -ErrorAction SilentlyContinue
    Expand-Archive -LiteralPath $zip -DestinationPath $tools -Force
    $expanded = Get-ChildItem -LiteralPath $tools -Directory |
        Where-Object { $_.Name -like 'Cpp2IL-*' -and (Test-Path (Join-Path $_.FullName 'Cpp2IL\Cpp2IL.csproj')) } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if (-not $expanded) {
        throw "Downloaded Cpp2IL archive did not contain the expected source tree."
    }

    Remove-Item -LiteralPath $srcRoot -Recurse -Force -ErrorAction SilentlyContinue
    Move-Item -LiteralPath $expanded.FullName -Destination $srcRoot

    foreach ($required in @(
        'Cpp2IL\Cpp2IL.csproj',
        'Cpp2IL.Core\Cpp2IL.Core.csproj',
        'LibCpp2IL\LibCpp2IL.csproj',
        'LibCpp2IL\Metadata\Il2CppPropertyDefinition.cs',
        'Cpp2IL.Core\Utils\AsmResolver\AsmResolverAssemblyPopulator.cs'
    )) {
        if (-not (Test-Path -LiteralPath (Join-Path $srcRoot $required))) {
            throw "Downloaded Cpp2IL source is missing '$required'."
        }
    }
}

function Apply-KingdomModCpp2IlPatch {
    Ensure-Cpp2IlSource

    Set-TargetFrameworkText -Path (Join-Path $srcRoot 'Cpp2IL.Core.Tests\Cpp2IL.Core.Tests.csproj') -Element 'TargetFramework' -Value 'net8.0'
    Set-TargetFrameworkText -Path (Join-Path $srcRoot 'Cpp2IL.Plugin.BuildReport\Cpp2IL.Plugin.BuildReport.csproj') -Element 'TargetFramework' -Value 'net8.0'
    Set-TargetFrameworkText -Path (Join-Path $srcRoot 'Cpp2IL.Plugin.ControlFlowGraph\Cpp2IL.Plugin.ControlFlowGraph.csproj') -Element 'TargetFramework' -Value 'net8.0'
    Set-TargetFrameworkText -Path (Join-Path $srcRoot 'Cpp2IL.Plugin.Pdb\Cpp2IL.Plugin.Pdb.csproj') -Element 'TargetFramework' -Value 'net8.0'
    Set-TargetFrameworkText -Path (Join-Path $srcRoot 'Cpp2IL.Plugin.StrippedCodeRegSupport\Cpp2IL.Plugin.StrippedCodeRegSupport.csproj') -Element 'TargetFramework' -Value 'net8.0'
    Set-TargetFrameworkText -Path (Join-Path $srcRoot 'LibCpp2ILTests\LibCpp2ILTests.csproj') -Element 'TargetFramework' -Value 'net8.0'

    Set-TargetFrameworkText -Path (Join-Path $srcRoot 'Cpp2IL.Core\Cpp2IL.Core.csproj') -Element 'TargetFrameworks' -Value 'net8.0;net7.0;net6.0;netstandard2.0'
    Set-XmlElementText -Path (Join-Path $srcRoot 'Cpp2IL.Core\Cpp2IL.Core.csproj') -Element 'LangVersion' -Value 'preview'
    Set-TargetFrameworkText -Path (Join-Path $srcRoot 'Cpp2IL\Cpp2IL.csproj') -Element 'TargetFrameworks' -Value 'net8.0;net472'
    Set-XmlElementText -Path (Join-Path $srcRoot 'Cpp2IL\Cpp2IL.csproj') -Element 'RollForward' -Value 'LatestMajor'
    Set-TargetFrameworkText -Path (Join-Path $srcRoot 'LibCpp2IL\LibCpp2IL.csproj') -Element 'TargetFrameworks' -Value 'net8.0;net7.0;net6.0;netstandard2.0'
    Set-TargetFrameworkText -Path (Join-Path $srcRoot 'WasmDisassembler\WasmDisassembler.csproj') -Element 'TargetFrameworks' -Value 'net8.0;net7.0;net6.0;netstandard2.0'

    Set-GlobalJsonSdk -Path (Join-Path $srcRoot 'global.json')

    Replace-RegexText -Path (Join-Path $srcRoot 'LibCpp2IL\Metadata\Il2CppPropertyDefinition.cs') -Pattern '(?s)\s*public Il2CppTypeReflectionData\? PropertyType => LibCpp2IlMain\.TheMetadata == null \? null : Getter == null \? Setter!\.Parameters!\[0\]\.Type : Getter!\.ReturnType;\s*public Il2CppType\? RawPropertyType => LibCpp2IlMain\.TheMetadata == null \? null : Getter == null \? Setter!\.Parameters!\[0\]\.RawType : Getter!\.RawReturnType;\s*public bool IsStatic => Getter == null \? Setter!\.IsStatic : Getter!\.IsStatic;' -Description 'stripped property metadata null-safety block' -AlreadyPatchedPattern 'Setter\?\.Parameters\?\[0\]\.Type' -Replacement @'

    public Il2CppTypeReflectionData? PropertyType => LibCpp2IlMain.TheMetadata == null ? null : Getter != null ? Getter.ReturnType : Setter?.Parameters?[0].Type;

    public Il2CppType? RawPropertyType => LibCpp2IlMain.TheMetadata == null ? null : Getter != null ? Getter.RawReturnType : Setter?.Parameters?[0].RawType;

    public bool IsStatic => Getter != null ? Getter.IsStatic : Setter?.IsStatic ?? false;
'@

    Replace-RegexText -Path (Join-Path $srcRoot 'Cpp2IL.Core\Utils\AsmResolver\AsmResolverAssemblyPopulator.cs') -Pattern 'foreach\s*\(\s*var\s+property\s+in\s+type\.Properties\s*\)\s*CopyCustomAttributes\s*\(\s*property\s*,\s*property\.GetExtraData<PropertyDefinition>\("AsmResolverProperty"\)!\.CustomAttributes\s*\)\s*;' -Description 'AsmResolver property custom attribute null-safety block' -AlreadyPatchedPattern 'var\s+asmProp\s*=\s*property\.GetExtraData<PropertyDefinition>\("AsmResolverProperty"\)' -Replacement @'
                foreach (var property in type.Properties)
                {
                    var asmProp = property.GetExtraData<PropertyDefinition>("AsmResolverProperty");
                    if (asmProp == null) continue;
                    CopyCustomAttributes(property, asmProp.CustomAttributes);
                }
'@

    Replace-RegexText -Path (Join-Path $srcRoot 'Cpp2IL.Core\Utils\AsmResolver\AsmResolverAssemblyPopulator.cs') -Pattern 'foreach\s*\(\s*var\s+propertyCtx\s+in\s+typeContext\.Properties\s*\)\s*\{\s*var\s+propertyTypeSig\s*=\s*propertyCtx\.ToTypeSignature\(importer\.TargetModule\)\s*;\s*var\s+propertySignature\s*=\s*propertyCtx\.IsStatic' -Description 'AsmResolver property construction null-safety block' -AlreadyPatchedPattern 'propertyCtx\.Getter\s*==\s*null\s*&&\s*propertyCtx\.Setter\s*==\s*null' -Replacement @'
        foreach (var propertyCtx in typeContext.Properties)
        {
            if (propertyCtx.Getter == null && propertyCtx.Setter == null)
                continue;

            var propertyTypeSig = propertyCtx.ToTypeSignature(importer.TargetModule);
            if (propertyTypeSig == null)
                continue;
            var propertySignature = propertyCtx.IsStatic
'@
}

Apply-KingdomModCpp2IlPatch

if (-not (Test-Path (Join-Path $source 'Cpp2IL.exe'))) {
    $dotnet = Resolve-Dotnet -RequireSdk
    $project = Join-Path $srcRoot 'Cpp2IL\Cpp2IL.csproj'
    if (-not (Test-Path $project)) {
        throw "Patched Cpp2IL source is missing at '$project'. Restore build/_tools/Cpp2IL-src before installing."
    }

    Write-Host "Building patched Cpp2IL (net8.0)..."
    # -f net8.0 is required: the source also lists net472 which we don't build.
    # SkipRefsCheck=true: refs/ is not yet populated at this point in the MSI flow;
    # Cpp2IL doesn't use the game interop refs so the guard is irrelevant here.
    # Invoke-DotnetBuild (tools/common.ps1): build servers disabled, output streamed, heartbeat, timeout.
    Invoke-DotnetBuild -Dotnet $dotnet -Project $project -Label 'patched Cpp2IL (net8.0)' -Framework 'net8.0' `
        -ExtraArgs @('-p:SkipRefsCheck=true') -TimeoutSec 600

    $pluginProj = Join-Path $srcRoot 'Cpp2IL.Plugin.StrippedCodeRegSupport\Cpp2IL.Plugin.StrippedCodeRegSupport.csproj'
    if (Test-Path $pluginProj) {
        Write-Host "Building StrippedCodeRegSupport plugin..."
        Invoke-DotnetBuild -Dotnet $dotnet -Project $pluginProj -Label 'StrippedCodeRegSupport plugin' -Framework 'net8.0' `
            -ExtraArgs @('-p:SkipRefsCheck=true') -TimeoutSec 300
    }
}

if (-not (Test-Path (Join-Path $source 'Cpp2IL.exe'))) {
    throw "Patched Cpp2IL build did not produce '$source\Cpp2IL.exe'."
}

New-Item -ItemType Directory -Force -Path $target | Out-Null

# Preserve the bundled stock Cpp2IL.exe so the patched install can be reverted.
$existing = Join-Path $target 'Cpp2IL.exe'
if ((Test-Path $existing) -and -not (Test-Path (Join-Path $target 'Cpp2IL.original.exe'))) {
    Copy-Item $existing (Join-Path $target 'Cpp2IL.original.exe') -Force
}

Copy-Item -Path (Join-Path $source '*') -Destination $target -Recurse -Force
if (Test-Path (Join-Path $pluginSource 'Cpp2IL.Plugin.StrippedCodeRegSupport.dll')) {
    New-Item -ItemType Directory -Force -Path (Join-Path $target 'Plugins') | Out-Null
    Copy-Item -Path (Join-Path $pluginSource 'Cpp2IL.Plugin.StrippedCodeRegSupport.dll') `
              -Destination (Join-Path $target 'Plugins') -Force
}

# Force MelonLoader to re-run Cpp2IL with the patched binary next launch.
foreach ($cache in @(
        (Join-Path $target 'cpp2il_out'),
        (Join-Path $game 'MelonLoader\Il2CppAssemblies'),
        (Join-Path $game 'MelonLoader\Dependencies\Il2CppAssemblyGenerator\AssemblyGenerator.cfg'),
        (Join-Path $game 'MelonLoader\Dependencies\Il2CppAssemblyGenerator\Config.cfg'))) {
    if (Test-Path $cache) { Remove-Item $cache -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "Installed patched Cpp2IL to $target"
