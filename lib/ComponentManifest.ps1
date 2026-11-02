function ConvertTo-ComponentRelative {
    param([Parameter(Mandatory = $true)][string]$Path)

    $relative = $Path.Replace('\', '/').Trim()
    if ([string]::IsNullOrWhiteSpace($relative) -or [IO.Path]::IsPathRooted($relative) -or $relative.StartsWith('/') -or $relative -match '^[A-Za-z]:') {
        throw "Manifest path must be relative to payload: $Path"
    }
    $parts = $relative -split '/'
    if ($parts | Where-Object { [string]::IsNullOrWhiteSpace($_) -or $_ -eq '.' -or $_ -eq '..' -or $_.Contains(':') }) {
        throw "Manifest path contains an invalid segment: $Path"
    }
    return ($parts -join '/')
}

function Get-BlockedReason {
    param([Parameter(Mandatory = $true)][string]$Name, [string]$Relative)
    # These two audited Remotion files export public colors and timing values.
    # Keep token/credential exclusions everywhere else, including tokens.ts.
    if ($Name -eq 'tokens.ts' -and $Relative -and $Relative.Replace('\', '/') -in @(
        'skills/remotion-best-practices/remotion-maps/techniques/maptiler/assets/tokens.ts',
        'skills/remotion-best-practices/remotion-markup/remotion-maps/techniques/maptiler/assets/tokens.ts'
    )) { return $null }
    if ($Name.StartsWith('.env', [StringComparison]::OrdinalIgnoreCase)) { return 'environment file' }
    if ($Name.StartsWith('.')) { return 'hidden/system path' }
    if ($Name -match '(?i)\.incomplete-backup-') { return 'incomplete backup' }
    $lower = $Name.ToLowerInvariant()
    $blockedNames = @('auth.json','history.jsonl','credentials','credential','secrets','secret','tokens','token','token-store','token_store','tokenstore','plugin','plugins','cache','caches','log','logs','session','sessions','tmp','temp','attachments','sqlite','__pycache__')
    if ($blockedNames -contains $lower) { return 'sensitive or runtime data' }
    if ($Name -match '(?i)\.(log|tmp|temp|lock)(?:$|[._-])|\.pyc$|\.db(?:$|[._-])|\.sqlite') { return 'log, temporary, or runtime file' }
    if ($Name -match '(?i)^(auth|credentials?|secrets?|tokens?|history|session|cache|log|tmp|temp)(?:$|[-_.])') { return 'sensitive or runtime data' }
    return $null
}

function Test-ComponentManifestShape {
    param([Parameter(Mandatory = $true)][object]$Document)
    if ($null -eq $Document -or [int]$Document.schema -ne 1) { throw 'components.json schema must be 1' }
    $names = @{}; $specs = New-Object System.Collections.Generic.List[object]
    foreach ($component in @($Document.components)) {
        $name = [string]$component.name
        if ([string]::IsNullOrWhiteSpace($name) -or $name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { throw "Invalid component name: $name" }
        $key = $name.ToLowerInvariant(); if ($names.ContainsKey($key)) { throw "Duplicate component name: $name" }; $names[$key] = $true
        if ($null -eq $component.owned -or @($component.owned).Count -eq 0) { throw "Component must own at least one path: $name" }
        $dependencyKeys = @{}
        if ($null -ne $component.dependencies) {
            foreach ($rawDependency in @($component.dependencies)) {
                if ($rawDependency -isnot [string] -or ([string]$rawDependency) -notmatch '^system:([A-Za-z0-9][A-Za-z0-9._-]*)$') { throw "Invalid dependency in component $name" }
                $dependencyKey = ([string]$rawDependency).ToLowerInvariant()
                if ($dependencyKeys.ContainsKey($dependencyKey)) { throw "Duplicate dependency in component $($name): $rawDependency" }
                $dependencyKeys[$dependencyKey] = $true
            }
        }
        foreach ($rawPath in @($component.owned)) {
            $relative = ConvertTo-ComponentRelative -Path ([string]$rawPath)
            $blockedSpec = $null
            foreach ($segment in ($relative -split '/')) { $blockedSpec = Get-BlockedReason -Name $segment; if ($blockedSpec) { break } }
            if ($blockedSpec) { throw "Component cannot own blocked path: $relative ($blockedSpec)" }
            foreach ($prior in $specs.ToArray()) {
                $nested = $relative.StartsWith($prior.Path + '/', [StringComparison]::OrdinalIgnoreCase) -or $prior.Path.StartsWith($relative + '/', [StringComparison]::OrdinalIgnoreCase)
                if ($relative.Equals($prior.Path, [StringComparison]::OrdinalIgnoreCase) -or $nested) { throw "Component owned paths overlap: $relative and $($prior.Path)" }
            }
            [void]$specs.Add([pscustomobject]@{ Path = $relative; IsDirectory = $false; Component = $name })
        }
    }
    return $true
}

function Read-ComponentManifest {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$PayloadRoot,
        [object]$ManifestDocument
    )

    $manifestPath = Join-Path $RepoRoot 'components.json'
    if (!(Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        throw "Missing components manifest: $manifestPath"
    }
    Assert-SafePath -Path $manifestPath -Root $RepoRoot -Label 'components manifest'
    try { $document = if ($null -ne $ManifestDocument) { $ManifestDocument } else { Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json } } catch { throw "Invalid components manifest: $($_.Exception.Message)" }
    if ($null -eq $document -or [int]$document.schema -ne 1) { throw 'components.json schema must be 1' }
    $components = New-Object System.Collections.Generic.List[object]
    $componentNames = @{}
    $owners = @{}
    $specRegistry = New-Object System.Collections.Generic.List[object]
    foreach ($rawComponent in @($document.components)) {
        if ($null -eq $rawComponent -or [string]::IsNullOrWhiteSpace([string]$rawComponent.name)) { throw 'Each component needs a name' }
        $name = [string]$rawComponent.name
        if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { throw "Invalid component name: $name" }
        $nameKey = $name.ToLowerInvariant()
        if ($componentNames.ContainsKey($nameKey)) { throw "Duplicate component name: $name" }
        $componentNames[$nameKey] = $true
        $specs = New-Object System.Collections.Generic.List[object]
        $files = New-Object System.Collections.Generic.List[object]
        $excluded = New-Object System.Collections.Generic.List[object]
        if ($null -eq $rawComponent.owned -or @($rawComponent.owned).Count -eq 0) { throw "Component must own at least one path: $name" }
        foreach ($rawPath in @($rawComponent.owned)) {
            $relative = ConvertTo-ComponentRelative -Path ([string]$rawPath)
            $blockedSpec = $null
            foreach ($segment in ($relative -split '/')) { $blockedSpec = Get-BlockedReason -Name $segment; if ($blockedSpec) { break } }
            if ($blockedSpec) { throw "Component cannot own blocked path: $relative ($blockedSpec)" }
            $full = Get-NormalizedPath (Join-Path $PayloadRoot ($relative -replace '/', '\'))
            Assert-SafePath -Path $full -Root $PayloadRoot -Label "manifest owner $relative"
            $isDirectory = Test-Path -LiteralPath $full -PathType Container
            foreach ($priorSpec in $specRegistry.ToArray()) {
                $nested = $relative.StartsWith($priorSpec.Path + '/', [StringComparison]::OrdinalIgnoreCase) -or $priorSpec.Path.StartsWith($relative + '/', [StringComparison]::OrdinalIgnoreCase)
                $overlap = $relative.Equals($priorSpec.Path, [StringComparison]::OrdinalIgnoreCase) -or (($isDirectory -or $priorSpec.IsDirectory) -and $nested)
                if ($overlap) { throw "Component owned paths overlap: $relative and $($priorSpec.Path)" }
            }
            $specRegistry.Add([pscustomobject]@{ Path = $relative; IsDirectory = $isDirectory; Component = $name })
            if ($isDirectory) {
                Get-ChildItem -LiteralPath $full -Force -Recurse | ForEach-Object {
                    if ([bool]($_.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "Manifest owner contains reparse point: $($_.FullName)" }
                }
                $specs.Add([pscustomobject]@{ Path = $relative; IsDirectory = $true })
                Get-ChildItem -LiteralPath $full -Force -Recurse -File | ForEach-Object {
                    $fileRelative = $_.FullName.Substring($PayloadRoot.Length).TrimStart('\', '/').Replace('\', '/')
                    $blockedFile = $null
                    foreach ($segment in ($fileRelative -split '/')) { $blockedFile = Get-BlockedReason -Name $segment -Relative $fileRelative; if ($blockedFile) { break } }
                    if ($blockedFile) { $excluded.Add([pscustomobject]@{ Relative = $fileRelative; Reason = $blockedFile }); return }
                    $fileKey = $fileRelative.ToLowerInvariant()
                    if ($owners.ContainsKey($fileKey)) { throw "Path has multiple component owners: $fileRelative" }
                    $owners[$fileKey] = $name
                    $files.Add([pscustomobject]@{ Relative = $fileRelative; Source = $_.FullName })
                }
            } elseif (Test-Path -LiteralPath $full -PathType Leaf) {
                $specs.Add([pscustomobject]@{ Path = $relative; IsDirectory = $false })
                $fileKey = $relative.ToLowerInvariant()
                if ($owners.ContainsKey($fileKey)) { throw "Path has multiple component owners: $relative" }
                $owners[$fileKey] = $name
                $files.Add([pscustomobject]@{ Relative = $relative; Source = $full })
            } else {
                throw "Manifest owner does not exist in payload: $relative"
            }
        }
        $dependencies = New-Object System.Collections.Generic.List[string]
        $dependencyKeys = @{}
        if ($null -ne $rawComponent.dependencies) {
            foreach ($rawDependency in @($rawComponent.dependencies)) {
                if ($rawDependency -isnot [string] -or ([string]$rawDependency) -notmatch '^system:([A-Za-z0-9][A-Za-z0-9._-]*)$') { throw "Invalid dependency in component $name" }
                $dependencyKey = ([string]$rawDependency).ToLowerInvariant()
                if ($dependencyKeys.ContainsKey($dependencyKey)) { throw "Duplicate dependency in component $($name): $rawDependency" }
                $dependencyKeys[$dependencyKey] = $true
                [void]$dependencies.Add([string]$rawDependency)
            }
        }
        $components.Add([pscustomobject]@{ Name = $name; Dependencies = $dependencies.ToArray(); OwnedSpecs = $specs.ToArray(); Files = $files.ToArray(); Excluded = $excluded.ToArray() })
    }
    return [pscustomobject]@{ Schema = 1; Components = $components.ToArray(); Owners = $owners; Path = $manifestPath }
}

function Get-ComponentByName {
    param([Parameter(Mandatory = $true)][object]$Manifest, [Parameter(Mandatory = $true)][string]$Name)
    return @($Manifest.Components | Where-Object { $_.Name.Equals($Name, [StringComparison]::OrdinalIgnoreCase) }) | Select-Object -First 1
}

function Test-ComponentOwnsRelative {
    param([Parameter(Mandatory = $true)][object]$Component, [Parameter(Mandatory = $true)][string]$Relative)
    $candidate = ConvertTo-ComponentRelative -Path $Relative
    foreach ($spec in $Component.OwnedSpecs) {
        if (!$spec.IsDirectory -and $candidate.Equals($spec.Path, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        if ($spec.IsDirectory -and ($candidate.Equals($spec.Path, [StringComparison]::OrdinalIgnoreCase) -or $candidate.StartsWith($spec.Path + '/', [StringComparison]::OrdinalIgnoreCase))) { return $true }
    }
    return $false
}

function Get-UnknownCandidateName {
    param([Parameter(Mandatory = $true)][string]$Relative)
    $normalized = ConvertTo-ComponentRelative -Path $Relative
    if ($normalized -match '^skills/([^/]+)/') { return $Matches[1] }
    if ($normalized -match '^agents/([^/]+)\.toml$') { return 'agent-' + $Matches[1] }
    return $null
}

function Test-ComponentDependencies {
    param([Parameter(Mandatory = $true)][object]$Component, [Parameter(Mandatory = $true)][string]$CodexHome)
    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($dependency in @($Component.Dependencies)) {
        if ($dependency -isnot [string] -or $dependency -notmatch '^system:([A-Za-z0-9][A-Za-z0-9._-]*)$') { throw "Invalid dependency in component $($Component.Name)" }
        $dependencyPath = Get-NormalizedPath (Join-Path $CodexHome (Join-Path 'skills\.system' $Matches[1]))
        Assert-SafePath -Path $dependencyPath -Root (Get-NormalizedPath $CodexHome) -Label "dependency $dependency"
        $dependencyFile = Get-NormalizedPath (Join-Path $dependencyPath 'SKILL.md')
        Assert-SafePath -Path $dependencyFile -Root (Get-NormalizedPath $CodexHome) -Label "dependency file $dependency"
        if (!(Test-Path -LiteralPath $dependencyFile -PathType Leaf)) { [void]$missing.Add($dependency) }
    }
    return @($missing)
}
