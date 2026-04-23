param(
    [Parameter(Mandatory = $false, Position = 0)]
    [string]$RuntimeDir
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# Final output folder, relative to this script.
$FinalOutputDir = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\..\Runtime\RepackedRPKGs"))

# Default input folder, relative to this script.
$DefaultRuntimeDir = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\..\Runtime"))

# Use the rpkg CLI bundled with Simple Mod Framework.
$RpkgCliPath = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\Third-Party\rpkg-cli.exe"))

# Uses lower compression for faster generation.
$UseQuickGeneration = $true

function Resolve-RpkgCliPath {
    if (Test-Path -LiteralPath $RpkgCliPath -PathType Leaf) {
        return (Resolve-Path -LiteralPath $RpkgCliPath).Path
    }

    throw "Could not find rpkg-cli.exe at expected path: $RpkgCliPath"
}

function Resolve-InputRpkg([string]$PathValue) {
    $full = (Resolve-Path -LiteralPath $PathValue).Path
    if (-not $full.EndsWith(".rpkg", [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Input is not an .rpkg file: $full"
    }
    return $full
}

function Resolve-RuntimeDir([string]$PathValue) {
    $full = (Resolve-Path -LiteralPath $PathValue).Path
    if (-not (Test-Path -LiteralPath $full -PathType Container)) {
        throw "Runtime directory does not exist: $full"
    }
    return $full
}

function Get-PatchInfo([string]$RpkgPath) {
    $name = [System.IO.Path]::GetFileName($RpkgPath)
    $m = [regex]::Match($name, "^(?<chunk>.+?)patch(?<patch>\d+)\.rpkg$", [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)

    if (-not $m.Success) {
        return $null
    }

    return [pscustomobject]@{
        Path = $RpkgPath
        Name = $name
        Chunk = $m.Groups["chunk"].Value
        PatchNumber = [int]$m.Groups["patch"].Value
    }
}

function Invoke-RpkgCli([string]$CliPath, [string[]]$Arguments) {
    Write-Host "Running: $CliPath $($Arguments -join ' ')"
    & $CliPath @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "rpkg-cli failed with exit code $LASTEXITCODE"
    }
}

function Get-UniqueDestinationPath([string]$DestinationPath) {
    if (-not (Test-Path -LiteralPath $DestinationPath)) {
        return $DestinationPath
    }

    $destinationDir = Split-Path -Path $DestinationPath -Parent
    $fileNameWithoutExtension = [System.IO.Path]::GetFileNameWithoutExtension($DestinationPath)
    $extension = [System.IO.Path]::GetExtension($DestinationPath)
    $counter = 1

    do {
        $candidate = Join-Path $destinationDir ("{0}.{1}{2}" -f $fileNameWithoutExtension, $counter, $extension)
        $counter++
    } while (Test-Path -LiteralPath $candidate)

    return $candidate
}

function Move-MergedSourceRpkgs([string[]]$RpkgPaths, [string]$DeleteDir) {
    New-Item -ItemType Directory -Force -Path $DeleteDir | Out-Null

    $seenPaths = @{}
    foreach ($rpkgPath in $RpkgPaths) {
        $resolvedPath = Resolve-InputRpkg -PathValue $rpkgPath
        $pathKey = $resolvedPath.ToLowerInvariant()
        if ($seenPaths.ContainsKey($pathKey)) {
            continue
        }
        $seenPaths[$pathKey] = $true

        $destinationPath = Join-Path $DeleteDir ([System.IO.Path]::GetFileName($resolvedPath))
        $destinationPath = Get-UniqueDestinationPath -DestinationPath $destinationPath

        Write-Host -NoNewline "Moved source RPKG to _DELETE: "
        Write-Host -ForegroundColor Blue $destinationPath
        Move-Item -LiteralPath $resolvedPath -Destination $destinationPath
    }
}

function Write-MergePlanLine([string]$Prefix, [object]$BaseInfo, [object[]]$OverlayInfos) {
    Write-Host "$Prefix"
    Write-Host -NoNewline "  Base:     "
    Write-Host -ForegroundColor Blue $BaseInfo.Name
    Write-Host "  Overlays: (applied in order, later patches overwrite earlier ones)"
    foreach ($overlay in $OverlayInfos) {
        Write-Host -NoNewline "    -> "
        Write-Host -ForegroundColor Blue $overlay.Name
    }
}

function Merge-RpkgSet([string]$CliPath, [object]$BaseInfo, [object[]]$OverlayInfos, [string]$DeleteDir) {
    $baseRpkgResolved = Resolve-InputRpkg -PathValue $BaseInfo.Path
    $resolvedOverlayRpkgPaths = @()
    foreach ($overlayInfo in $OverlayInfos) {
        $resolvedOverlayRpkgPaths += (Resolve-InputRpkg -PathValue $overlayInfo.Path)
    }

    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($baseRpkgResolved)

    $workspaceRoot = Join-Path $env:TEMP ("rpkg-merge-" + [guid]::NewGuid().ToString("N"))
    $extractBaseRoot = Join-Path $workspaceRoot "extract-base"
    $extractOverlayRoot = Join-Path $workspaceRoot "extract-overlay"
    $mergeRoot = Join-Path $workspaceRoot "merge"
    $mergeFolder = Join-Path $mergeRoot $baseName

    New-Item -ItemType Directory -Force -Path $extractBaseRoot, $extractOverlayRoot, $mergeFolder, $FinalOutputDir | Out-Null

    Write-Host -NoNewline "Base RPKG:  "
    Write-Host -ForegroundColor Blue $baseRpkgResolved
    foreach ($overlayPath in $resolvedOverlayRpkgPaths) {
        Write-Host -NoNewline "Overlay:    "
        Write-Host -ForegroundColor Blue $overlayPath
    }
    Write-Host "Temp work:  $workspaceRoot"
    Write-Host "Output dir: $FinalOutputDir"

    Invoke-RpkgCli -CliPath $CliPath -Arguments @("-output_path", $extractBaseRoot, "-extract_from_rpkg", $baseRpkgResolved)
    foreach ($overlayPath in $resolvedOverlayRpkgPaths) {
        Invoke-RpkgCli -CliPath $CliPath -Arguments @("-output_path", $extractOverlayRoot, "-extract_from_rpkg", $overlayPath)
    }

    $baseExtracted = Join-Path $extractBaseRoot $baseName

    if (-not (Test-Path -LiteralPath $baseExtracted -PathType Container)) {
        throw "Expected extracted folder missing: $baseExtracted"
    }

    Copy-Item -Path (Join-Path $baseExtracted "*") -Destination $mergeFolder -Recurse -Force

    foreach ($overlayPath in $resolvedOverlayRpkgPaths) {
        $overlayName = [System.IO.Path]::GetFileNameWithoutExtension($overlayPath)
        $overlayExtracted = Join-Path $extractOverlayRoot $overlayName
        if (-not (Test-Path -LiteralPath $overlayExtracted -PathType Container)) {
            throw "Expected extracted folder missing: $overlayExtracted"
        }

        # Overlay patch files, but do not copy package root metadata
        # (e.g. chunkXpatch300.meta). Keep individual hash sidecar metadata.
        $overlayFiles = Get-ChildItem -LiteralPath $overlayExtracted -Recurse -File
        foreach ($file in $overlayFiles) {
            $relativePath = $file.FullName.Substring($overlayExtracted.Length).TrimStart('\')
            if ($relativePath.Equals("$overlayName.meta", [System.StringComparison]::OrdinalIgnoreCase) -or
                $relativePath.Equals("$overlayName.meta.json", [System.StringComparison]::OrdinalIgnoreCase)) {
                continue
            }

            $destinationPath = Join-Path $mergeFolder $relativePath
            $destinationDir = Split-Path -Path $destinationPath -Parent

            if (-not (Test-Path -LiteralPath $destinationDir -PathType Container)) {
                New-Item -ItemType Directory -Force -Path $destinationDir | Out-Null
            }

            Copy-Item -LiteralPath $file.FullName -Destination $destinationPath -Force
        }
    }

    if ($UseQuickGeneration) {
        Invoke-RpkgCli -CliPath $CliPath -Arguments @("-output_path", $FinalOutputDir, "-generate_rpkg_quickly_from", $mergeFolder)
    }
    else {
        Invoke-RpkgCli -CliPath $CliPath -Arguments @("-output_path", $FinalOutputDir, "-generate_rpkg_from", $mergeFolder)
    }

    $finalRpkg = Join-Path $FinalOutputDir ($baseName + ".rpkg")
    if (-not (Test-Path -LiteralPath $finalRpkg -PathType Leaf)) {
        throw "Generation completed but expected output file was not found: $finalRpkg"
    }

    Write-Host ""
    Write-Host "Done. Generated merged RPKG:"
    Write-Host -ForegroundColor Blue $finalRpkg

    $sourceRpkgPaths = @($baseRpkgResolved) + $resolvedOverlayRpkgPaths
    Move-MergedSourceRpkgs -RpkgPaths $sourceRpkgPaths -DeleteDir $DeleteDir
    Write-Host ""
}

if ([string]::IsNullOrWhiteSpace($RuntimeDir)) {
    $RuntimeDir = $DefaultRuntimeDir
}

$runtimeDirResolved = Resolve-RuntimeDir -PathValue $RuntimeDir
$deleteDir = Join-Path $runtimeDirResolved "_DELETE"
$cliPath = Resolve-RpkgCliPath
New-Item -ItemType Directory -Force -Path $FinalOutputDir | Out-Null

$allRpkgFiles = Get-ChildItem -LiteralPath $runtimeDirResolved -File -Filter *.rpkg
$allPatchInfos = @()
foreach ($file in $allRpkgFiles) {
    $info = Get-PatchInfo -RpkgPath $file.FullName
    if ($null -ne $info) {
        $allPatchInfos += $info
    }
}

$patchMergeThreshold = 100
$mergePlans = @()
$groupedByChunk = @($allPatchInfos | Group-Object Chunk)

foreach ($chunkGroup in $groupedByChunk) {
    $chunkInfos = @($chunkGroup.Group | Sort-Object PatchNumber, Name)
    $highPatchInfos = @($chunkInfos | Where-Object { $_.PatchNumber -gt $patchMergeThreshold })
    if ($highPatchInfos.Count -eq 0) {
        continue
    }

    $lowestHighPatch = $highPatchInfos[0]
    $lowerCandidates = @($chunkInfos |
        Where-Object { $_.PatchNumber -lt $lowestHighPatch.PatchNumber } |
        Sort-Object -Property @{ Expression = "PatchNumber"; Descending = $true }, @{ Expression = "Name"; Descending = $false })

    if ($lowerCandidates.Count -gt 0) {
        $baseInfo = $lowerCandidates[0]
    }
    else {
        $baseInfo = $lowestHighPatch
    }

    $overlayInfos = @($chunkInfos |
        Where-Object { $_.PatchNumber -gt $baseInfo.PatchNumber } |
        Sort-Object PatchNumber, Name)

    if ($overlayInfos.Count -eq 0) {
        continue
    }

    $mergePlans += [pscustomobject]@{
        Chunk = $chunkGroup.Name
        Base = $baseInfo
        Overlays = $overlayInfos
    }
}

$mergePlans = @($mergePlans | Sort-Object Chunk, @{ Expression = { $_.Base.PatchNumber } }, @{ Expression = { $_.Base.Name } })
if ($mergePlans.Count -eq 0) {
    Write-Host "No patch merge sets found where a patch above patch$patchMergeThreshold has a lower patch to merge into in: $runtimeDirResolved"
    exit 0
}

Write-Host "Found $($mergePlans.Count) merge set(s) in: $runtimeDirResolved (threshold: patch$patchMergeThreshold)"
Write-Host ""

$mergedCount = 0
$skippedCount = 0
$autoFinishAll = $false

foreach ($mergePlan in $mergePlans) {
    Write-MergePlanLine -Prefix "Candidate chunk '$($mergePlan.Chunk)':" -BaseInfo $mergePlan.Base -OverlayInfos $mergePlan.Overlays
    if ($autoFinishAll) {
        Write-Host "Mode: Auto Finish All"
    }

    $expectedOutput = Join-Path $FinalOutputDir $mergePlan.Base.Name
    if (Test-Path -LiteralPath $expectedOutput -PathType Leaf) {
        Write-Host -NoNewline "Auto-skipped (already exists): "
        Write-Host -ForegroundColor Blue $expectedOutput
        Write-Host ""
        $skippedCount++
        continue
    }

    if (-not $autoFinishAll) {
        $overlayNames = ($mergePlan.Overlays | ForEach-Object { $_.Name }) -join ", "
        $prompt = "Merge overlays [$overlayNames] into '$($mergePlan.Base.Name)'? [Y]es/[N]o/[A]uto Finish All/[Q]uit"
        $answer = (Read-Host $prompt).Trim().ToUpperInvariant()
    }
    else {
        $answer = "Y"
    }

    if ($answer -eq "Q") {
        break
    }

    if ($answer -eq "A" -or $answer -eq "AUTO" -or $answer -eq "AUTO FINISH ALL") {
        $autoFinishAll = $true
        $answer = "Y"
        Write-Host "Auto Finish All enabled."
        Write-Host ""
    }

    if ($answer -ne "Y" -and $answer -ne "YES") {
        Write-Host "Skipped chunk '$($mergePlan.Chunk)'."
        Write-Host ""
        $skippedCount++
        continue
    }

    Merge-RpkgSet -CliPath $cliPath -BaseInfo $mergePlan.Base -OverlayInfos $mergePlan.Overlays -DeleteDir $deleteDir
    $mergedCount++
}

Write-Host "Summary: merged=$mergedCount, skipped=$skippedCount"
