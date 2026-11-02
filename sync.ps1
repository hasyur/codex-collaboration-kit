param(
    [switch]$Apply,
    [string]$CodexHome,
    [string]$PlanHash,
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

function New-StagedContent {
    param(
        [Parameter(Mandatory = $true)][string]$Destination,
        [Parameter(Mandatory = $true)][string]$Content,
        [Parameter(Mandatory = $true)][string]$ExpectedHash
    )
    $bytes = [Text.Encoding]::UTF8.GetBytes($Content)
    $staging = Join-Path (Split-Path -Parent $Destination) ('.codex-collaboration-kit-staging-' + [guid]::NewGuid().ToString('N') + '-' + [IO.Path]::GetFileName($Destination))
    $stream = $null
    try {
        $stream = New-Object -TypeName System.IO.FileStream -ArgumentList @($staging, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
        $stream.Dispose()
        $stream = $null
        $sha = (Get-FileHash -LiteralPath $staging -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($sha -ne $ExpectedHash.ToLowerInvariant()) { throw "Staged manifest hash mismatch for $Destination" }
        return [pscustomobject]@{ Staging = $staging; Destination = $Destination; SourceHash = $sha }
    } catch {
        if ($null -ne $stream) { $stream.Dispose() }
        if (Test-Path -LiteralPath $staging) { [IO.File]::Delete($staging) }
        throw
    }
}

function Publish-ManifestUpdate {
    param([Parameter(Mandatory = $true)][object]$Staged)
    if (!(Test-Path -LiteralPath $Staged.Destination -PathType Leaf)) {
        throw "Manifest disappeared before atomic publish: $($Staged.Destination)"
    }
    $backup = $Staged.Destination + '.codex-collaboration-kit-manifest-backup-' + [guid]::NewGuid().ToString('N')
    try {
        [IO.File]::Replace($Staged.Staging, $Staged.Destination, $backup, $false)
    } finally {
        if (Test-Path -LiteralPath $backup) {
            try { [IO.File]::Delete($backup) } catch { Write-Warning "Manifest replacement backup requires manual cleanup: $backup" }
        }
    }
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

function Add-Candidate {
    param(
        [Parameter(Mandatory = $true)][object]$Candidates,
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Relative,
        [Parameter(Mandatory = $true)][string]$SourceRoot
    )

    Assert-SafePath -Path $Source -Root $SourceRoot -Label "live source $Relative"
    $Candidates.Add([pscustomobject]@{ Source = (Get-NormalizedPath $Source); Relative = $Relative })
}

function Get-PlanHash {
    param([Parameter(Mandatory = $true)][object]$Plan)

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('codex-collaboration-kit-sync-plan-v1')
    foreach ($record in @($Plan | Sort-Object Relative)) {
        $lines.Add(('{0}|{1}|{2}|{3}|{4}' -f $record.Component, $record.Relative, $record.Action, $record.SourceHash, $record.DestinationHash))
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes(($lines -join "`n"))
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

if ([string]::IsNullOrWhiteSpace($CodexHome)) {
    $CodexHome = Join-Path $env:USERPROFILE '.codex'
}
if ($Apply -and [string]::IsNullOrWhiteSpace($PlanHash)) {
    throw 'sync -Apply requires the PLANHASH printed by a prior preview; no files were written'
}
if ($Apply -and $PlanHash -notmatch '^[0-9a-fA-F]{64}$') {
    throw 'sync -Apply requires a 64-character hexadecimal -PlanHash; no files were written'
}

$liveRoot = Get-NormalizedPath $CodexHome
$repoRoot = Get-NormalizedPath (Split-Path -Parent $MyInvocation.MyCommand.Path)
$payloadRoot = Get-NormalizedPath (Join-Path $repoRoot 'payload')
Assert-SafePath -Path $liveRoot -Root $liveRoot -Label 'CodexHome'
Assert-SafePath -Path $repoRoot -Root $repoRoot -Label 'repository root'
Assert-SafePath -Path $payloadRoot -Root $repoRoot -Label 'payload root'
$manifest = Read-ComponentManifest -RepoRoot $repoRoot -PayloadRoot $payloadRoot
if ($Apply -and [string]::IsNullOrWhiteSpace($Component)) {
    throw 'sync -Apply requires -Component; preview components first'
}

$candidates = New-Object System.Collections.Generic.List[object]
$mode = if ($Apply) { 'APPLY' } else { 'PREVIEW' }
Write-Output ("SYNC {0} source={1}" -f $mode, $liveRoot)

$agentsSource = Join-Path $liveRoot 'AGENTS.md'
if (Test-Path -LiteralPath $agentsSource -PathType Leaf) {
    Add-Candidate -Candidates $candidates -Source $agentsSource -Relative 'AGENTS.md' -SourceRoot $liveRoot
} else {
    Write-Output 'EXCLUDED AGENTS.md (not present; repository content is not deleted)'
}

$agentsRoot = Join-Path $liveRoot 'agents'
if (Test-Path -LiteralPath $agentsRoot -PathType Container) {
    Assert-SafePath -Path $agentsRoot -Root $liveRoot -Label 'live agents root'
    Get-ChildItem -LiteralPath $agentsRoot -Force -File -Filter '*.toml' | ForEach-Object {
        $reason = Get-BlockedReason -Name $_.Name
        if ($reason) {
            Write-Output "EXCLUDED agents\$($_.Name) ($reason)"
            return
        }
        Add-Candidate -Candidates $candidates -Source $_.FullName -Relative (Join-Path 'agents' $_.Name) -SourceRoot $liveRoot
    }
}

$skillsRoot = Join-Path $liveRoot 'skills'
if (Test-Path -LiteralPath $skillsRoot -PathType Container) {
    Assert-SafePath -Path $skillsRoot -Root $liveRoot -Label 'live skills root'
    Get-ChildItem -LiteralPath $skillsRoot -Force -Directory | ForEach-Object {
        $skillName = $_.Name
        $skillReason = Get-BlockedReason -Name $skillName
        if ($skillReason) {
            Write-Output "EXCLUDED skills\$skillName ($skillReason)"
            return
        }

        $skillRootPath = $_.FullName
        Assert-SafePath -Path $skillRootPath -Root $skillsRoot -Label "live skill root $skillName"
        $skillFile = Join-Path $skillRootPath 'SKILL.md'
        if (!(Test-Path -LiteralPath $skillFile -PathType Leaf)) {
            Write-Output "EXCLUDED skills\$skillName (no direct SKILL.md)"
            return
        }

        Get-ChildItem -LiteralPath $skillRootPath -Force -Recurse | ForEach-Object {
            if ([bool]($_.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "Refusing reparse point in live skill: $($_.FullName)"
            }
        }
        Get-ChildItem -LiteralPath $skillRootPath -Force -Recurse -File | ForEach-Object {
            $relativeInsideSkill = $_.FullName.Substring($skillRootPath.Length).TrimStart('\', '/')
            $relative = Join-Path (Join-Path 'skills' $skillName) $relativeInsideSkill
            $segments = $relative -split '[\\/]'
            $blocked = $false
            $blockedReason = $null
            foreach ($segment in $segments) {
                $candidateReason = Get-BlockedReason -Name $segment -Relative $relative
                if ($candidateReason) {
                    $blocked = $true
                    $blockedReason = $candidateReason
                    break
                }
            }
            if ($blocked) {
                Write-Output "EXCLUDED $relative ($blockedReason)"
                return
            }
            Add-Candidate -Candidates $candidates -Source $_.FullName -Relative $relative -SourceRoot $liveRoot
        }
    }
}

$selectedComponent = $null
$unknownComponent = $false
$candidateScope = New-Object System.Collections.Generic.List[object]
if ([string]::IsNullOrWhiteSpace($Component)) {
    foreach ($candidate in $candidates.ToArray()) {
        $owner = @($manifest.Components | Where-Object { Test-ComponentOwnsRelative -Component $_ -Relative $candidate.Relative }) | Select-Object -First 1
        $candidateName = if ($null -ne $owner) { $owner.Name } else { Get-UnknownCandidateName -Relative $candidate.Relative }
        if ($null -ne $candidateName) {
            $candidateScope.Add([pscustomobject]@{ Source = $candidate.Source; Relative = $candidate.Relative; Component = $candidateName })
        }
    }
} else {
    $selectedComponent = Get-ComponentByName -Manifest $manifest -Name $Component
    if ($null -ne $selectedComponent) {
        foreach ($candidate in $candidates.ToArray()) {
            $candidateOwner = @($manifest.Components | Where-Object { Test-ComponentOwnsRelative -Component $_ -Relative $candidate.Relative }) | Select-Object -First 1
            $candidateName = Get-UnknownCandidateName -Relative $candidate.Relative
            if ($null -eq $candidateOwner -and $null -ne $candidateName -and $candidateName.Equals($selectedComponent.Name, [StringComparison]::OrdinalIgnoreCase)) {
                Write-Output "CANDIDATE-NAME-CONFLICT $candidate.Relative -> $candidateName (existing component name; no implicit merge)"
                throw "Sync stopped: candidate name conflicts with existing component $($selectedComponent.Name)"
            }
            if (Test-ComponentOwnsRelative -Component $selectedComponent -Relative $candidate.Relative) {
                $candidateScope.Add([pscustomobject]@{ Source = $candidate.Source; Relative = $candidate.Relative; Component = $selectedComponent.Name })
            }
        }
        $missingDependencies = @(Test-ComponentDependencies -Component $selectedComponent -CodexHome $liveRoot)
        if ($missingDependencies.Count -gt 0) {
            Write-Output "DEPENDENCY MISSING $($selectedComponent.Name): $($missingDependencies -join ', ')"
            if ($Apply) { throw "Cannot apply $($selectedComponent.Name): missing dependency $($missingDependencies -join ', ')" }
        } else {
            Write-Output "DEPENDENCY OK $($selectedComponent.Name)"
        }
    } else {
        $unknownComponent = $true
        foreach ($candidate in $candidates.ToArray()) {
            $candidateOwner = @($manifest.Components | Where-Object { Test-ComponentOwnsRelative -Component $_ -Relative $candidate.Relative }) | Select-Object -First 1
            if ($null -ne $candidateOwner) { continue }
            $candidateName = Get-UnknownCandidateName -Relative $candidate.Relative
            if ($null -eq $candidateName -or $candidateName -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
                if ($candidateName -eq $Component) { throw "CANDIDATE-NAME-CONFLICT $candidate.Relative has invalid component name" }
                continue
            }
            if ($candidateName -eq $Component) {
                $candidateScope.Add([pscustomobject]@{ Source = $candidate.Source; Relative = $candidate.Relative; Component = $Component })
            }
        }
        if ($candidateScope.Count -eq 0) { throw "Unknown component or candidate: $Component" }
        if ($null -ne (Get-ComponentByName -Manifest $manifest -Name $Component)) { throw "CANDIDATE-NAME-CONFLICT $Component already exists" }
        Write-Output "CANDIDATE $Component (new component; manifest entry included on Apply)"
    }
}

$plan = New-Object System.Collections.Generic.List[object]
foreach ($candidate in $candidateScope.ToArray()) {
    $destination = Get-NormalizedPath (Join-Path $payloadRoot $candidate.Relative)
    Assert-SafePath -Path $candidate.Source -Root $liveRoot -Label "live source $($candidate.Relative)"
    Assert-SafePath -Path $destination -Root $payloadRoot -Label "repository destination $($candidate.Relative)"
    $sourceHash = (Get-FileHash -LiteralPath $candidate.Source -Algorithm SHA256).Hash.ToLowerInvariant()
    $destinationExists = Test-Path -LiteralPath $destination
    $destinationHash = '<missing>'
    $action = 'ADD'
    if ($destinationExists) {
        if (Test-Path -LiteralPath $destination -PathType Leaf) {
            $destinationHash = (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash.ToLowerInvariant()
            $action = if ($sourceHash -eq $destinationHash) { 'SAME' } else { 'CONFLICT' }
        } else {
            $destinationHash = '<directory>'
            $action = 'CONFLICT'
        }
    }
    $plan.Add([pscustomobject]@{ Source = $candidate.Source; Destination = $destination; Relative = $candidate.Relative; Component = $candidate.Component; SourceHash = $sourceHash; DestinationHash = $destinationHash; Action = $action })
}

$manifestUpdate = $null
if ($unknownComponent) {
    $firstRelative = $candidateScope[0].Relative.Replace('\', '/')
    $ownedPath = if ($firstRelative -match '^skills/([^/]+)/') { 'skills/' + $Matches[1] } else { $firstRelative }
    $manifestDocument = Get-Content -LiteralPath $manifest.Path -Raw | ConvertFrom-Json
    $updatedComponents = @($manifestDocument.components) + @([pscustomobject]@{ name = $Component; owned = @($ownedPath); dependencies = @() })
    $manifestContent = ([ordered]@{ schema = 1; components = $updatedComponents } | ConvertTo-Json -Depth 12) + "`n"
    $updatedDocument = $manifestContent | ConvertFrom-Json
    Test-ComponentManifestShape -Document $updatedDocument | Out-Null
    $manifestDestination = Get-NormalizedPath $manifest.Path
    Assert-SafePath -Path $manifestDestination -Root $repoRoot -Label 'components manifest'
    $manifestOldHash = (Get-FileHash -LiteralPath $manifestDestination -Algorithm SHA256).Hash.ToLowerInvariant()
    $manifestHasher = [Security.Cryptography.SHA256]::Create()
    try { $manifestFutureHash = $manifestHasher.ComputeHash([Text.Encoding]::UTF8.GetBytes($manifestContent)) } finally { $manifestHasher.Dispose() }
    $manifestFutureHash = ([BitConverter]::ToString($manifestFutureHash)).Replace('-', '').ToLowerInvariant()
    $manifestUpdate = [pscustomobject]@{ Destination = $manifestDestination; Content = $manifestContent; Relative = 'components.json'; Component = $Component; SourceHash = $manifestFutureHash; DestinationHash = $manifestOldHash; Action = 'MANIFEST' }
    $plan.Add($manifestUpdate)
}

$allComponentsPreview = [string]::IsNullOrWhiteSpace($Component)
if (!$allComponentsPreview -and !$unknownComponent) {
    $manifestStateHash = (Get-FileHash -LiteralPath $manifest.Path -Algorithm SHA256).Hash.ToLowerInvariant()
    $plan.Add([pscustomobject]@{ Source = $manifest.Path; Destination = $manifest.Path; Relative = 'components.json'; Component = $selectedComponent.Name; SourceHash = $manifestStateHash; DestinationHash = $manifestStateHash; Action = 'MANIFEST-STATE' })
}

$currentPlanHash = Get-PlanHash -Plan $plan
if ($allComponentsPreview) {
    $displayNames = New-Object System.Collections.Generic.List[string]
    foreach ($knownComponent in @($manifest.Components)) { [void]$displayNames.Add($knownComponent.Name) }
    foreach ($candidate in $candidateScope.ToArray()) { if (!$displayNames.Contains($candidate.Component)) { [void]$displayNames.Add($candidate.Component) } }
    foreach ($displayName in $displayNames.ToArray()) {
        Write-Output "COMPONENT $displayName"
        foreach ($record in @($plan | Where-Object { $_.Component -eq $displayName } | Sort-Object Relative)) {
            if ($record.Action -eq 'MANIFEST-STATE') { continue }
            if ($record.Action -eq 'CONFLICT') { Write-Output "CONFLICT $($record.Relative) (repository differs; live will not overwrite it)" }
            elseif ($record.Action -eq 'SAME') { Write-Output "SAME $($record.Relative)" }
            else { Write-Output "ADD $($record.Relative)" }
        }
    }
} else {
    foreach ($record in @($plan | Sort-Object Relative)) {
        if ($record.Action -eq 'MANIFEST') { Write-Output "MANIFEST ADD component $($record.Component)" }
        elseif ($record.Action -eq 'MANIFEST-STATE') { continue }
        elseif ($record.Action -eq 'CONFLICT') { Write-Output "CONFLICT $($record.Relative) (repository differs; live will not overwrite it)" }
        elseif ($record.Action -eq 'SAME') { Write-Output "SAME $($record.Relative)" }
        else { Write-Output "ADD $($record.Relative)" }
    }
}

if ($allComponentsPreview) {
    Write-Output "ALL-COMPONENTS PREVIEW; select -Component and use that component's PlanHash for Apply"
    Write-Output ("PREVIEW ONLY; no files written or deleted. additions={0}" -f (@($plan | Where-Object { $_.Action -eq 'ADD' }).Count))
    return
}
Write-Output "PLANHASH $currentPlanHash"

$conflicts = @($plan | Where-Object { $_.Action -eq 'CONFLICT' })
if ($conflicts.Count -gt 0) {
    throw "Sync stopped: $($conflicts.Count) repository conflict(s); no files were written"
}
if (!$Apply) {
    Write-Output ("PREVIEW ONLY; no files written or deleted. additions={0}" -f (@($plan | Where-Object { $_.Action -eq 'ADD' }).Count))
    return
}
if (!$PlanHash.Equals($currentPlanHash, [StringComparison]::OrdinalIgnoreCase)) {
    throw "Sync stopped: PLANHASH mismatch (preview=$PlanHash current=$currentPlanHash); no files were written"
}

$additions = @($plan | Where-Object { $_.Action -eq 'ADD' })
foreach ($record in $additions) {
    Assert-SafePath -Path $record.Source -Root $liveRoot -Label "live source $($record.Relative)"
    Assert-SafePath -Path $record.Destination -Root $payloadRoot -Label "repository destination $($record.Relative)"
    if (Test-Path -LiteralPath $record.Destination) {
        throw "Sync stopped: destination changed after plan for $($record.Relative); no files were written"
    }
}
$stagedCopies = New-Object System.Collections.Generic.List[object]
$publishedCopies = New-Object System.Collections.Generic.List[object]
$manifestStaged = $null
try {
    foreach ($record in $additions) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $record.Destination) | Out-Null
        $stagedCopies.Add((New-StagedCopy -Source $record.Source -Destination $record.Destination -ExpectedHash $record.SourceHash))
    }
    if ($null -ne $manifestUpdate) {
        Assert-SafePath -Path $manifestUpdate.Destination -Root $repoRoot -Label 'components manifest'
        $currentManifestHash = (Get-FileHash -LiteralPath $manifestUpdate.Destination -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($currentManifestHash -ne $manifestUpdate.DestinationHash) { throw 'Sync stopped: components manifest changed after plan; no files were written' }
        $manifestStaged = New-StagedContent -Destination $manifestUpdate.Destination -Content $manifestUpdate.Content -ExpectedHash $manifestUpdate.SourceHash
    }
    foreach ($staged in $stagedCopies.ToArray()) {
        Publish-StagedCopy -Staged $staged
        $publishedCopies.Add($staged)
    }
    if ($null -ne $manifestStaged) { Publish-ManifestUpdate -Staged $manifestStaged }
} catch {
    $manual = New-Object System.Collections.Generic.List[string]
    foreach ($staged in $stagedCopies.ToArray()) {
        if (Test-Path -LiteralPath $staged.Staging) {
            try { [IO.File]::Delete($staged.Staging) } catch { [void]$manual.Add("staging: $($staged.Staging)") }
        }
    }
    if ($null -ne $manifestStaged -and (Test-Path -LiteralPath $manifestStaged.Staging)) {
        try { [IO.File]::Delete($manifestStaged.Staging) } catch { [void]$manual.Add("staging: $($manifestStaged.Staging)") }
    }
    foreach ($published in $publishedCopies.ToArray()) {
        $safeToRollback = $false
        try {
            Assert-SafePath -Path $published.Destination -Root $payloadRoot -Label "rollback destination $($published.Destination)"
            $safeToRollback = (Test-Path -LiteralPath $published.Destination -PathType Leaf) -and ((Get-FileHash -LiteralPath $published.Destination -Algorithm SHA256).Hash -eq $published.SourceHash)
        } catch {
            $safeToRollback = $false
        }
        if ($safeToRollback) {
            try { [IO.File]::Delete($published.Destination) } catch { [void]$manual.Add($published.Destination) }
        } else {
            [void]$manual.Add($published.Destination)
        }
    }
    $manualText = if ($manual.Count -eq 0) { 'none' } else { $manual -join ', ' }
    throw "Sync batch failed and stopped; published additions were rolled back when unchanged. Manual review: $manualText. Cause: $($_.Exception.Message)"
}
Write-Output ("APPLIED; additions={0}; no repository files deleted" -f $additions.Count)
