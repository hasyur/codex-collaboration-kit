param(
    [switch]$Apply,
    [string]$CodexHome,
    [string]$Component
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

    if ([IO.Path]::IsPathRooted($Path)) {
        return [IO.Path]::GetFullPath($Path)
    }
    return [IO.Path]::GetFullPath((Join-Path (Get-Location).Path $Path))
}

function Test-PathWithin {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Root
    )

    $pathFull = Get-NormalizedPath $Path
    $rootFull = Get-NormalizedPath $Root
    if ($pathFull.Equals($rootFull, [StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }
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
            if ([bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "Refusing reparse point in path: $current"
            }
        }
    }
}

function Assert-SafePath {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Label
    )

    $pathFull = Get-NormalizedPath $Path
    $rootFull = Get-NormalizedPath $Root
    if (!(Test-PathWithin -Path $pathFull -Root $rootFull)) {
        throw "$Label is outside its allowed root: $pathFull"
    }
    Assert-NoReparseInPath -Path $rootFull
    Assert-NoReparseInPath -Path $pathFull
}

function Test-FileSame {
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination
    )

    if (!(Test-Path -LiteralPath $Destination -PathType Leaf)) {
        return $false
    }
    return (Get-FileHash -LiteralPath $Source -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash
}

function New-StagedCopy {
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination,
        [Parameter(Mandatory = $true)][string]$ExpectedHash
    )

    $sourceStream = $null
    $stagingStream = $null
    $staging = Join-Path (Split-Path -Parent $Destination) ('.codex-collaboration-kit-staging-' + [guid]::NewGuid().ToString('N') + '-' + [IO.Path]::GetFileName($Destination))
    $stagingCreated = $false
    try {
        $sourceStream = New-Object -TypeName System.IO.FileStream -ArgumentList @($Source, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            $stagingStream = New-Object -TypeName System.IO.FileStream -ArgumentList @($staging, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            $stagingCreated = $true
            $buffer = New-Object byte[] 65536
            while (($read = $sourceStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                $stagingStream.Write($buffer, 0, $read)
                $sha.TransformBlock($buffer, 0, $read, $buffer, 0) | Out-Null
            }
            $sha.TransformFinalBlock([byte[]]::new(0), 0, 0) | Out-Null
            $actualHash = ([BitConverter]::ToString($sha.Hash)).Replace('-', '').ToLowerInvariant()
            $stagingStream.Flush($true)
            $stagingStream.Dispose()
            $stagingStream = $null
        } finally {
            $sha.Dispose()
        }
        if (!$actualHash.Equals($ExpectedHash, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Source changed before staging: $Source"
        }
        return [pscustomobject]@{ Staging = $staging; Destination = $Destination; SourceHash = $actualHash }
    } catch {
        if ($null -ne $stagingStream) { $stagingStream.Dispose() }
        if ($stagingCreated -and (Test-Path -LiteralPath $staging)) {
            [IO.File]::Delete($staging)
        }
        throw
    } finally {
        if ($null -ne $sourceStream) { $sourceStream.Dispose() }
    }
}

function Publish-StagedCopy {
    param([Parameter(Mandatory = $true)][object]$Staged)
    if (Test-Path -LiteralPath $Staged.Destination) {
        throw "Destination appeared before atomic publish: $($Staged.Destination)"
    }
    [IO.File]::Move($Staged.Staging, $Staged.Destination)
}

function Copy-SourceCreateNew {
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination,
        [Parameter(Mandatory = $true)][string]$ExpectedHash
    )
    $staged = $null
    try {
        $staged = New-StagedCopy -Source $Source -Destination $Destination -ExpectedHash $ExpectedHash
        Publish-StagedCopy -Staged $staged
    } catch {
        if ($null -ne $staged -and (Test-Path -LiteralPath $staged.Staging)) {
            [IO.File]::Delete($staged.Staging)
        }
        throw
    }
}

function Get-BackupPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmssfff'
    $candidate = "$Path.incomplete-backup-$stamp"
    $counter = 0
    while (Test-Path -LiteralPath $candidate) {
        $counter++
        $candidate = "$Path.incomplete-backup-$stamp-$counter"
    }
    return $candidate
}

function Get-PayloadFiles {
    param([Parameter(Mandatory = $true)][string]$PayloadRoot)

    $files = New-Object System.Collections.Generic.List[object]
    $rootFile = Join-Path $PayloadRoot 'AGENTS.md'
    if (!(Test-Path -LiteralPath $rootFile -PathType Leaf)) {
        throw "Missing required payload file: $rootFile"
    }
    $files.Add([pscustomobject]@{ Source = $rootFile; Relative = 'AGENTS.md' })

    foreach ($folderName in @('agents', 'skills')) {
        $folder = Join-Path $PayloadRoot $folderName
        if (!(Test-Path -LiteralPath $folder -PathType Container)) {
            continue
        }
        Get-ChildItem -LiteralPath $folder -Force -Recurse | ForEach-Object {
            if ([bool]($_.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "Refusing reparse point in payload: $($_.FullName)"
            }
        }
        Get-ChildItem -LiteralPath $folder -Force -Recurse -File | ForEach-Object {
            $relative = $_.FullName.Substring($PayloadRoot.Length).TrimStart('\', '/')
            $segments = $relative -split '[\\/]'
            $blocked = $false
            foreach ($segment in $segments) {
                if (Get-BlockedReason -Name $segment) {
                    $blocked = $true
                    break
                }
            }
            if (!$blocked) {
                $files.Add([pscustomobject]@{ Source = $_.FullName; Relative = $relative })
            }
        }
    }
    return $files
}

if ([string]::IsNullOrWhiteSpace($CodexHome)) {
    $CodexHome = Join-Path $env:USERPROFILE '.codex'
}
$targetRoot = Get-NormalizedPath $CodexHome
$repoRoot = Get-NormalizedPath (Split-Path -Parent $MyInvocation.MyCommand.Path)
$payloadRoot = Get-NormalizedPath (Join-Path $repoRoot 'payload')
Assert-SafePath -Path $repoRoot -Root $repoRoot -Label 'repository root'
Assert-SafePath -Path $payloadRoot -Root $repoRoot -Label 'payload root'
Assert-SafePath -Path $targetRoot -Root $targetRoot -Label 'CodexHome'
$manifest = Read-ComponentManifest -RepoRoot $repoRoot -PayloadRoot $payloadRoot
if ($Apply -and [string]::IsNullOrWhiteSpace($Component)) {
    throw 'install -Apply requires -Component; preview all components first'
}
$selectedComponents = New-Object System.Collections.Generic.List[object]
if ([string]::IsNullOrWhiteSpace($Component)) {
    foreach ($componentItem in @($manifest.Components)) { [void]$selectedComponents.Add($componentItem) }
} else {
    $componentItem = Get-ComponentByName -Manifest $manifest -Name $Component
    if ($null -ne $componentItem) { [void]$selectedComponents.Add($componentItem) }
}
if ($selectedComponents.Count -eq 0) { throw "Unknown component: $Component" }
$files = New-Object System.Collections.Generic.List[object]
foreach ($selectedComponent in $selectedComponents) {
    $missingDependencies = @(Test-ComponentDependencies -Component $selectedComponent -CodexHome $targetRoot)
    if ($missingDependencies.Count -gt 0) {
        Write-Output "DEPENDENCY MISSING $($selectedComponent.Name): $($missingDependencies -join ', ')"
        if ($Apply) { throw "Cannot apply $($selectedComponent.Name): missing dependency $($missingDependencies -join ', ')" }
    } else {
        Write-Output "DEPENDENCY OK $($selectedComponent.Name)"
    }
    foreach ($excludedFile in @($selectedComponent.Excluded)) { Write-Output "EXCLUDED $($excludedFile.Relative) ($($excludedFile.Reason))" }
    foreach ($ownedFile in @($selectedComponent.Files)) {
        $files.Add([pscustomobject]@{ Source = $ownedFile.Source; Relative = $ownedFile.Relative; Component = $selectedComponent.Name })
    }
}

$operations = New-Object System.Collections.Generic.List[object]
foreach ($file in $files) {
    $destination = Get-NormalizedPath (Join-Path $targetRoot $file.Relative)
    Assert-SafePath -Path $file.Source -Root $payloadRoot -Label "payload source $($file.Relative)"
    Assert-SafePath -Path $destination -Root $targetRoot -Label "install destination $($file.Relative)"
    $destinationExists = Test-Path -LiteralPath $destination
    if ($destinationExists -and !(Test-Path -LiteralPath $destination -PathType Leaf)) {
        throw "Cannot install file over an existing directory: $destination"
    }

    $sourceHash = (Get-FileHash -LiteralPath $file.Source -Algorithm SHA256).Hash.ToLowerInvariant()
    $action = if (!$destinationExists) { 'ADD' } elseif (Test-FileSame -Source $file.Source -Destination $destination) { 'SAME' } else { 'UPDATE' }
    $backup = $null
    if ($action -eq 'UPDATE') {
        $backup = Get-BackupPath -Path $destination
        Assert-SafePath -Path $backup -Root $targetRoot -Label "backup destination $($file.Relative)"
    }
    $operations.Add([pscustomobject]@{ Source = $file.Source; Destination = $destination; Relative = $file.Relative; Component = $file.Component; Action = $action; Backup = $backup; SourceHash = $sourceHash })
}

$mode = if ($Apply) { 'APPLY' } else { 'PREVIEW' }
Write-Output "INSTALL $mode target=$targetRoot"
$changeCount = 0
$backupCount = 0
$lastComponent = $null
foreach ($operation in $operations) {
    if ($lastComponent -ne $operation.Component) {
        Write-Output "COMPONENT $($operation.Component)"
        $lastComponent = $operation.Component
    }
    if ($operation.Action -eq 'SAME') {
        Write-Output "SAME $($operation.Relative)"
        continue
    }
    $changeCount++
    if ($operation.Action -eq 'ADD') {
        Write-Output "ADD $($operation.Relative)"
    } else {
        Write-Output "UPDATE $($operation.Relative)"
    }
    if (!$Apply) {
        continue
    }

    Assert-SafePath -Path $operation.Source -Root $payloadRoot -Label "payload source $($operation.Relative)"
    Assert-SafePath -Path $operation.Destination -Root $targetRoot -Label "install destination $($operation.Relative)"
    if ($operation.Action -eq 'ADD' -and (Test-Path -LiteralPath $operation.Destination)) {
        throw "Install stopped: destination appeared after plan for $($operation.Relative)"
    }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $operation.Destination) | Out-Null
    if ($operation.Action -eq 'UPDATE') {
        Assert-SafePath -Path $operation.Backup -Root $targetRoot -Label "backup destination $($operation.Relative)"
        Copy-Item -LiteralPath $operation.Destination -Destination $operation.Backup
        Write-Output "BACKUP $($operation.Relative) -> $(Split-Path -Leaf $operation.Backup)"
        $backupCount++
    }
    if ($operation.Action -eq 'ADD') {
        Copy-SourceCreateNew -Source $operation.Source -Destination $operation.Destination -ExpectedHash $operation.SourceHash
    } else {
        Copy-Item -LiteralPath $operation.Source -Destination $operation.Destination -Force
    }
}

if (!$Apply) {
    Write-Output "PREVIEW ONLY; no files written. changes=$changeCount"
} else {
    Write-Output "APPLIED; changes=$changeCount backups=$backupCount; no target files deleted"
}
