param(
    [switch]$Apply,
    [string]$CodexHome,
    [string]$Component,
    [string]$PlanHash
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$bootstrapScript = [IO.Path]::GetFullPath($MyInvocation.MyCommand.Path)
$bootstrapRepo = [IO.Path]::GetFullPath((Split-Path -Parent $bootstrapScript))
$bootstrapLib = [IO.Path]::GetFullPath((Join-Path $bootstrapRepo 'lib\ComponentManifest.ps1'))
function Assert-BootstrapPath {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Root, [Parameter(Mandatory = $true)][string]$Label)
    $full = [IO.Path]::GetFullPath($Path); $rootFull = [IO.Path]::GetFullPath($Root)
    $prefix = if ($rootFull.EndsWith('\')) { $rootFull } else { $rootFull + '\' }
    if (!$full.Equals($rootFull, [StringComparison]::OrdinalIgnoreCase) -and !$full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { throw "$Label is outside the repository" }
    $rootDrive = [IO.Path]::GetPathRoot($full); $current = $rootDrive
    $tail = $full.Substring($rootDrive.Length).TrimStart('\', '/'); $parts = if ([string]::IsNullOrEmpty($tail)) { @() } else { $tail -split '[\\/]' }
    foreach ($part in $parts) { $current = Join-Path $current $part; if (Test-Path -LiteralPath $current) { $item = Get-Item -LiteralPath $current -Force; if ([bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "Refusing reparse point in $Label`: $current" } } }
}
if (!(Test-Path -LiteralPath $bootstrapScript -PathType Leaf) -or !(Test-Path -LiteralPath $bootstrapLib -PathType Leaf)) { throw 'Required repository helper is missing' }
Assert-BootstrapPath -Path $bootstrapRepo -Root $bootstrapRepo -Label 'repository root'
Assert-BootstrapPath -Path $bootstrapLib -Root $bootstrapRepo -Label 'manifest helper'
. $bootstrapLib

function Get-NormalizedPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    if ([IO.Path]::IsPathRooted($Path)) { return [IO.Path]::GetFullPath($Path) }
    return [IO.Path]::GetFullPath((Join-Path (Get-Location).Path $Path))
}

function Test-PathWithin {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Root)
    $pathFull = Get-NormalizedPath $Path
    $rootFull = Get-NormalizedPath $Root
    if ($pathFull.Equals($rootFull, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    $prefix = if ($rootFull.EndsWith('\')) { $rootFull } else { $rootFull + '\' }
    return $pathFull.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
}

function Assert-NoReparseInPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    $full = Get-NormalizedPath $Path
    $root = [IO.Path]::GetPathRoot($full)
    $current = $root
    $tail = $full.Substring($root.Length).TrimStart('\', '/')
    $parts = if ([string]::IsNullOrEmpty($tail)) { @() } else { $tail -split '[\\/]' }
    foreach ($part in $parts) {
        $current = Join-Path $current $part
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if ([bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "Refusing reparse point in path: $current" }
        }
    }
}

function Assert-SafePath {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Root, [Parameter(Mandatory = $true)][string]$Label)
    if (!(Test-PathWithin -Path $Path -Root $Root)) { throw "$Label is outside its allowed root: $(Get-NormalizedPath $Path)" }
    Assert-NoReparseInPath -Path $Root
    Assert-NoReparseInPath -Path $Path
}

function Get-RemovalPlanHash {
    param([Parameter(Mandatory = $true)][object]$Plan)
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add('codex-collaboration-kit-uninstall-plan-v1')
    foreach ($record in @($Plan | Sort-Object Relative)) {
        [void]$lines.Add(('{0}|{1}|{2}|{3}|{4}' -f $record.Component, $record.Relative, $record.Action, $record.SourceHash, $record.LiveHash))
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($lines -join "`n"))))).Replace('-', '').ToLowerInvariant() } finally { $sha.Dispose() }
}

if ([string]::IsNullOrWhiteSpace($CodexHome)) { $CodexHome = Join-Path $env:USERPROFILE '.codex' }
$liveRoot = Get-NormalizedPath $CodexHome
$repoRoot = Get-NormalizedPath (Split-Path -Parent $MyInvocation.MyCommand.Path)
$payloadRoot = Get-NormalizedPath (Join-Path $repoRoot 'payload')
Assert-SafePath -Path $liveRoot -Root $liveRoot -Label 'CodexHome'
Assert-SafePath -Path $repoRoot -Root $repoRoot -Label 'repository root'
Assert-SafePath -Path $payloadRoot -Root $repoRoot -Label 'payload root'
$manifest = Read-ComponentManifest -RepoRoot $repoRoot -PayloadRoot $payloadRoot

if ([string]::IsNullOrWhiteSpace($Component)) {
    foreach ($item in @($manifest.Components)) { Write-Output ("COMPONENT {0}; use -Component {0} to preview or uninstall" -f $item.Name) }
    if ($Apply) { throw 'uninstall -Apply requires -Component; no files were deleted' }
    return
}
if ($Apply -and [string]::IsNullOrWhiteSpace($PlanHash)) { throw 'uninstall -Apply requires the PLANHASH printed by a prior preview; no files were deleted' }
if ($Apply -and $PlanHash -notmatch '^[0-9a-fA-F]{64}$') { throw 'uninstall -Apply requires a 64-character hexadecimal -PlanHash; no files were deleted' }
$selected = Get-ComponentByName -Manifest $manifest -Name $Component
if ($null -eq $selected) { throw "Unknown component: $Component" }

$plan = New-Object System.Collections.Generic.List[object]
foreach ($owned in @($selected.Files)) {
    $source = Get-NormalizedPath $owned.Source
    $destination = Get-NormalizedPath (Join-Path $liveRoot ($owned.Relative -replace '/', '\'))
    Assert-SafePath -Path $source -Root $payloadRoot -Label "payload source $($owned.Relative)"
    Assert-SafePath -Path $destination -Root $liveRoot -Label "live destination $($owned.Relative)"
    $sourceHash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant()
    $action = 'MISSING'
    $liveHash = '<missing>'
    if (Test-Path -LiteralPath $destination) {
        if (Test-Path -LiteralPath $destination -PathType Leaf) {
            $liveHash = (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($liveHash -eq $sourceHash) { $action = 'REMOVE' } else { $action = 'CONFLICT' }
        } else { $liveHash = '<directory>'; $action = 'CONFLICT' }
    }
    $plan.Add([pscustomobject]@{ Component = $selected.Name; Relative = $owned.Relative; Source = $source; Destination = $destination; SourceHash = $sourceHash; LiveHash = $liveHash; Action = $action })
}

$currentPlanHash = Get-RemovalPlanHash -Plan $plan
foreach ($record in @($plan | Sort-Object Relative)) { Write-Output ("{0} {1}" -f $record.Action, $record.Relative) }
Write-Output "PLANHASH $currentPlanHash"
$conflicts = @($plan | Where-Object { $_.Action -eq 'CONFLICT' })
if ($conflicts.Count -gt 0) { throw "Uninstall stopped: $($conflicts.Count) conflict(s); no files were deleted" }
if (!$Apply) { Write-Output ("PREVIEW ONLY; no files written or deleted. removals={0}" -f (@($plan | Where-Object { $_.Action -eq 'REMOVE' }).Count)); return }
if (!$PlanHash.Equals($currentPlanHash, [StringComparison]::OrdinalIgnoreCase)) { throw "Uninstall stopped: PLANHASH mismatch (preview=$PlanHash current=$currentPlanHash); no files were deleted" }

# Revalidate the complete removal set before deleting any member.
foreach ($record in @($plan | Where-Object { $_.Action -eq 'REMOVE' })) {
    Assert-SafePath -Path $record.Destination -Root $liveRoot -Label "live destination $($record.Relative)"
    if (!(Test-Path -LiteralPath $record.Destination -PathType Leaf) -or (Get-FileHash -LiteralPath $record.Destination -Algorithm SHA256).Hash.ToLowerInvariant() -ne $record.SourceHash) {
        throw "Uninstall stopped: live file changed during preflight for $($record.Relative); no files were deleted"
    }
}
foreach ($record in @($plan | Where-Object { $_.Action -eq 'REMOVE' })) {
    [IO.File]::Delete($record.Destination)
}

$cleanupRelativeDirs = New-Object System.Collections.Generic.List[string]
foreach ($spec in @($selected.OwnedSpecs)) {
    if ($spec.IsDirectory) {
        $repoDirectory = Get-NormalizedPath (Join-Path $payloadRoot ($spec.Path -replace '/', '\'))
        [void]$cleanupRelativeDirs.Add($spec.Path)
        foreach ($repoChild in @(Get-ChildItem -LiteralPath $repoDirectory -Force -Recurse -Directory)) {
            $childRelative = $repoChild.FullName.Substring($payloadRoot.Length).TrimStart('\', '/').Replace('\', '/')
            $blockedDirectory = $null
            foreach ($segment in ($childRelative -split '/')) { $blockedDirectory = Get-BlockedReason -Name $segment; if ($blockedDirectory) { break } }
            if ($null -eq $blockedDirectory) { [void]$cleanupRelativeDirs.Add($childRelative) }
        }
    } else {
        $parent = Split-Path -Parent $spec.Path
        if (![string]::IsNullOrWhiteSpace($parent)) { [void]$cleanupRelativeDirs.Add($parent.Replace('\', '/')) }
    }
}
foreach ($relativeDirectory in @($cleanupRelativeDirs.ToArray() | Sort-Object Length -Descending -Unique)) {
    if ($relativeDirectory -in @('skills','agents','.system')) { continue }
    $directory = Get-NormalizedPath (Join-Path $liveRoot ($relativeDirectory -replace '/', '\'))
    Assert-SafePath -Path $directory -Root $liveRoot -Label "component directory $relativeDirectory"
    if (Test-Path -LiteralPath $directory -PathType Container) {
        if (@(Get-ChildItem -LiteralPath $directory -Force).Count -eq 0) { [IO.Directory]::Delete($directory) }
    }
}
Write-Output ("APPLIED; component={0}; removals={1}; dependencies and extra files preserved" -f $selected.Name, (@($plan | Where-Object { $_.Action -eq 'REMOVE' }).Count))
