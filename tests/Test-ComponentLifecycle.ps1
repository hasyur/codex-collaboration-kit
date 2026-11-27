Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('codex-component-lifecycle-' + [guid]::NewGuid().ToString('N'))
$junctions = New-Object System.Collections.Generic.List[string]
$passed = 0

function Assert-True {
    param([Parameter(Mandatory = $true)][bool]$Condition, [Parameter(Mandatory = $true)][string]$Message)
    if (!$Condition) { throw "ASSERTION FAILED: $Message" }
    $script:passed++
}
function Assert-Contains {
    param([Parameter(Mandatory = $true)][object[]]$Output, [Parameter(Mandatory = $true)][string]$Text)
    Assert-True -Condition (($Output -join "`n") -match [regex]::Escape($Text)) -Message "output contains '$Text'"
}
function Write-TestFile {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Content)
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
    [IO.File]::WriteAllText($Path, $Content)
}
function Get-TreeSnapshot {
    param([Parameter(Mandatory = $true)][string]$Root)
    if (!(Test-Path -LiteralPath $Root -PathType Container)) { return @() }
    return @(Get-ChildItem -LiteralPath $Root -Force -Recurse -File | Sort-Object FullName | ForEach-Object {
        $relative = $_.FullName.Substring($Root.Length).TrimStart('\', '/')
        '{0}|{1}' -f $relative, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
    })
}
function Invoke-Captured {
    param([Parameter(Mandatory = $true)][string]$ScriptPath, [Parameter(Mandatory = $true)][string[]]$Arguments)
    $script:capturedOutput = @(); $script:capturedError = $null
    $map = @{}
    for ($i = 0; $i -lt $Arguments.Count; $i++) {
        $token = $Arguments[$i]; if ($token -notmatch '^-(.+)$') { throw "invalid test argument: $token" }
        $name = $Matches[1]
        if (($i + 1) -lt $Arguments.Count -and $Arguments[$i + 1] -notmatch '^-.+') { $i++; $map[$name] = $Arguments[$i] } else { $map[$name] = $true }
    }
    try {
        $buffer = New-Object System.Collections.Generic.List[object]
        & $ScriptPath @map 2>&1 | ForEach-Object { [void]$buffer.Add($_) }
        $script:capturedOutput = @($buffer.ToArray()); return $true
    } catch {
        if ($null -ne $buffer) { $script:capturedOutput = @($buffer.ToArray()) }
        $script:capturedError = $_.Exception.Message; return $false
    }
}
function Get-PlanHash {
    param([Parameter(Mandatory = $true)][object[]]$Output)
    $found = @($Output | Where-Object { $_ -match '^PLANHASH [0-9a-f]{64}$' })
    Assert-True -Condition ($found.Count -eq 1) -Message 'one component PLANHASH'
    return ($found[0] -split ' ')[1]
}
function Assert-FileTreesEqual {
    param([Parameter(Mandatory = $true)][string]$Left, [Parameter(Mandatory = $true)][string]$Right, [Parameter(Mandatory = $true)][string]$Message)
    Assert-True -Condition (((Get-TreeSnapshot $Left) -join "`n") -eq ((Get-TreeSnapshot $Right) -join "`n")) -Message $Message
}
function New-TestJunction {
    param([Parameter(Mandatory = $true)][string]$Link, [Parameter(Mandatory = $true)][string]$Target)
    New-Item -ItemType Junction -Path $Link -Target $Target -ErrorAction Stop | Out-Null
    $item = Get-Item -LiteralPath $Link -Force
    Assert-True -Condition ([bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) -Message "junction created: $Link"
    [void]$script:junctions.Add($Link)
}
function Set-Manifest {
    param([Parameter(Mandatory = $true)][string]$Repo, [Parameter(Mandatory = $true)][object]$Components)
    $document = [ordered]@{ schema = 1; components = $Components }
    [IO.File]::WriteAllText((Join-Path $Repo 'components.json'), (([pscustomobject]$document | ConvertTo-Json -Depth 12) + "`n"))
}

try {
    New-Item -ItemType Directory -Force -Path $testRoot | Out-Null
    $testRepo = Join-Path $testRoot 'repo'
    Copy-Item -LiteralPath $repoRoot -Destination $testRepo -Recurse -Force
    $testHome = Join-Path $testRoot 'home'
    New-Item -ItemType Directory -Force -Path $testHome | Out-Null
    $installScript = Join-Path $testRepo 'install.ps1'; $syncScript = Join-Path $testRepo 'sync.ps1'; $uninstallScript = Join-Path $testRepo 'uninstall.ps1'
    $manifestPath = Join-Path $testRepo 'components.json'
    $manifestJson = Get-Content -LiteralPath $manifestPath -Raw
    $manifest = $manifestJson | ConvertFrom-Json
    $initialComponentCount = @($manifest.components).Count
    $sharedManifest = @($manifest.components | Where-Object { $_.name -eq 'shared-configuration' })[0]
    $hatchManifest = @($manifest.components | Where-Object { $_.name -eq 'hatch-pet' })[0]
    Assert-True -Condition (@($sharedManifest.owned).Count -eq 1 -and $sharedManifest.owned[0] -eq 'AGENTS.md' -and @($hatchManifest.owned).Count -eq 1) -Message 'manifest ownership boundaries are exact'
    Assert-True -Condition ([string]$hatchManifest.owned[0] -eq 'skills/hatch-pet' -and @($hatchManifest.dependencies) -contains 'system:imagegen') -Message 'hatch ownership and dependency are exact'
    $expectedHatchFiles = @('LICENSE.txt','SKILL.md','agents/openai.yaml','references/animation-rows.md','references/codex-pet-contract.md','references/qa-rubric.md','scripts/compose_atlas.py','scripts/derive_running_left_from_running_right.py','scripts/extract_strip_frames.py','scripts/inspect_frames.py','scripts/make_contact_sheet.py','scripts/prepare_pet_run.py','scripts/render_animation_previews.py','scripts/validate_atlas.py')
    $payloadHatch = Join-Path $testRepo 'payload\skills\hatch-pet'
    $payloadFiles = @(Get-ChildItem -LiteralPath $payloadHatch -Force -Recurse -File)
    Assert-True -Condition ($payloadFiles.Count -eq $expectedHatchFiles.Count) -Message 'payload hatch-pet has exactly 14 files'
    foreach ($relative in $expectedHatchFiles) { Assert-True -Condition (Test-Path -LiteralPath (Join-Path $payloadHatch ($relative -replace '/', '\')) -PathType Leaf) -Message "payload hatch file $relative" }

    $homeBefore = Get-TreeSnapshot $testHome
    $repoBeforeNoComponent = Get-TreeSnapshot $testRepo
    Assert-True -Condition (Invoke-Captured $installScript @('-CodexHome', $testHome)) -Message 'install all-components preview succeeds'
    Assert-Contains $capturedOutput 'COMPONENT shared-configuration'; Assert-Contains $capturedOutput 'COMPONENT hatch-pet'
    Assert-True -Condition (((Get-TreeSnapshot $testHome) -join "`n") -eq ($homeBefore -join "`n")) -Message 'all install preview writes nothing'
    Assert-True -Condition (!(Invoke-Captured $installScript @('-Apply', '-CodexHome', $testHome))) -Message 'install Apply without component rejects'
    Assert-True -Condition ($capturedError -match 'requires -Component') -Message 'install missing component error is explicit'
    Assert-True -Condition (((Get-TreeSnapshot $testHome) -join "`n") -eq ($homeBefore -join "`n")) -Message 'install missing component writes nothing'
    Assert-True -Condition (!(Invoke-Captured $syncScript @('-Apply', '-PlanHash', ('0' * 64), '-CodexHome', $testHome))) -Message 'sync Apply without component rejects'
    Assert-True -Condition ($capturedError -match 'requires -Component') -Message 'sync missing component error is explicit'
    Assert-True -Condition (!(Invoke-Captured $uninstallScript @('-Apply', '-PlanHash', ('0' * 64), '-CodexHome', $testHome))) -Message 'uninstall Apply without component rejects'
    Assert-Contains $capturedOutput 'COMPONENT shared-configuration'; Assert-Contains $capturedOutput 'COMPONENT hatch-pet'
    Assert-True -Condition ($capturedError -match 'requires -Component') -Message 'uninstall missing component error is explicit'
    Assert-True -Condition (((Get-TreeSnapshot $testHome) -join "`n") -eq ($homeBefore -join "`n") -and ((Get-TreeSnapshot $testRepo) -join "`n") -eq ($repoBeforeNoComponent -join "`n")) -Message 'no-component Apply preserves home and repo'

    Set-Manifest -Repo $testRepo -Components @([pscustomobject]@{ name='a'; owned=@('skills/decision-led-engineering-v2-1'); dependencies=@() }, [pscustomobject]@{ name='b'; owned=@('skills/decision-led-engineering-v2-1/SKILL.md'); dependencies=@() })
    Assert-True -Condition (!(Invoke-Captured $installScript @('-Component','a','-CodexHome',$testHome))) -Message 'nested owned paths reject'
    [IO.File]::WriteAllText($manifestPath, $manifestJson)
    Set-Manifest -Repo $testRepo -Components @([pscustomobject]@{ name='a'; owned=@('AGENTS.md'); dependencies=@() }, [pscustomobject]@{ name='b'; owned=@('agents/../AGENTS.md'); dependencies=@() })
    Assert-True -Condition (!(Invoke-Captured $installScript @('-Component','a','-CodexHome',$testHome))) -Message 'out-of-bound manifest path rejects'
    [IO.File]::WriteAllText($manifestPath, $manifestJson)
    foreach ($overlapComponents in @(
        @([pscustomobject]@{ name='A'; owned=@('AGENTS.md'); dependencies=@() }, [pscustomobject]@{ name='a'; owned=@('agents/evidence_collector.toml'); dependencies=@() }),
        @([pscustomobject]@{ name='A'; owned=@('skills/decision-led-engineering-v2-1'); dependencies=@() }, [pscustomobject]@{ name='B'; owned=@('SKILLS/DECISION-LED-ENGINEERING-V2-1'); dependencies=@() }),
        @([pscustomobject]@{ name='A'; owned=@('skills/decision-led-engineering-v2-1'); dependencies=@() }, [pscustomobject]@{ name='B'; owned=@('SKILLS/DECISION-LED-ENGINEERING-V2-1/SKILL.md'); dependencies=@() })
    )) {
        Set-Manifest -Repo $testRepo -Components $overlapComponents
        Assert-True -Condition (!(Invoke-Captured $installScript @('-Component','A','-CodexHome',$testHome))) -Message 'case-insensitive component/path overlap rejects'
    }
    [IO.File]::WriteAllText($manifestPath, $manifestJson)
    foreach ($invalidDependencies in @(
        @('other:imagegen'),
        @('system:imagegen','system:IMAGEGEN'),
        @('system:bad/name'),
        @([int]1)
    )) {
        Set-Manifest -Repo $testRepo -Components @([pscustomobject]@{ name='bad-dependency'; owned=@('AGENTS.md'); dependencies=$invalidDependencies })
        Assert-True -Condition (!(Invoke-Captured $installScript @('-Component','bad-dependency','-CodexHome',$testHome))) -Message 'invalid dependency rejects fail closed'
    }
    [IO.File]::WriteAllText($manifestPath, $manifestJson)

    Assert-True -Condition (Invoke-Captured $installScript @('-Apply','-Component','shared-configuration','-CodexHome',$testHome)) -Message 'shared configuration installs alone'
    $sharedConfigHash = (Get-FileHash -LiteralPath (Join-Path $testRepo 'payload\AGENTS.md')).Hash
    Assert-True -Condition ((@(Get-TreeSnapshot $testHome) -join ',') -eq "AGENTS.md|$sharedConfigHash") -Message 'shared component installs only the global AGENTS file'

    $ledHome = Join-Path $testRoot 'led-home'
    foreach ($retired in @('architecture-collaboration','architecture-collaboration-v2')) {
        Assert-True -Condition (!(Invoke-Captured $installScript @('-Apply','-Component',$retired,'-CodexHome',$ledHome))) -Message "retired component $retired cannot install"
        Assert-True -Condition ($capturedError -match 'Unknown component') -Message "retired component $retired is absent from the manifest"
    }
    Assert-True -Condition (Invoke-Captured $installScript @('-Apply','-Component','architecture-collaboration-v2-1','-CodexHome',$ledHome)) -Message 'LED v2.1 installs independently'
    $ledV21Paths = @(
        'skills\decision-led-engineering-v2-1\SKILL.md',
        'skills\decision-led-engineering-v2-1\agents\openai.yaml'
    )
    $ledV21Files = @(foreach ($relative in $ledV21Paths) {
        $payloadFile = Join-Path $testRepo "payload\$relative"
        '{0}|{1}' -f $relative, (Get-FileHash -LiteralPath $payloadFile -Algorithm SHA256).Hash
    })
    $ledDifferences = @(Compare-Object -ReferenceObject $ledV21Files -DifferenceObject @(Get-TreeSnapshot $ledHome))
    Assert-True -Condition ($ledDifferences.Count -eq 0) -Message 'LED v2.1 installs only its skill files'

    $ledUpgradeHome = Join-Path $testRoot 'led-upgrade-home'
    $ledUpgradeSkill = Join-Path $ledUpgradeHome 'skills\decision-led-engineering-v2-1\SKILL.md'
    Write-TestFile $ledUpgradeSkill 'previous LED skill'
    $legacyAgents = Join-Path $ledUpgradeHome 'agents'
    foreach ($legacyRole in @('led_v21_implementer', 'led_v21_acceptance', 'led_v21_auditor')) {
        Write-TestFile (Join-Path $legacyAgents "$legacyRole.toml") "local instructions for $legacyRole"
    }
    $legacyRolesBefore = Get-TreeSnapshot $legacyAgents
    Assert-True -Condition (Invoke-Captured $installScript @('-Apply','-Component','architecture-collaboration-v2-1','-CodexHome',$ledUpgradeHome)) -Message 'LED v2.1 upgrades over a previous skill and role files'
    Assert-Contains $capturedOutput 'UPDATE skills/decision-led-engineering-v2-1/SKILL.md'
    Assert-True -Condition ((Get-FileHash -LiteralPath $ledUpgradeSkill -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath (Join-Path $ledHome 'skills\decision-led-engineering-v2-1\SKILL.md') -Algorithm SHA256).Hash) -Message 'upgraded LED skill matches the fresh install'
    $legacyRoleChanges = @(Compare-Object -ReferenceObject $legacyRolesBefore -DifferenceObject @(Get-TreeSnapshot $legacyAgents))
    Assert-True -Condition ($legacyRoleChanges.Count -eq 0) -Message 'LED v2.1 upgrade preserves legacy role files for manual cleanup'

    $evidenceHome = Join-Path $testRoot 'evidence-home'
    Assert-True -Condition (Invoke-Captured $installScript @('-Apply','-Component','gather-evidence','-CodexHome',$evidenceHome)) -Message 'evidence skill installs without LED'
    $evidencePaths = @(
        'agents\evidence_collector.toml',
        'skills\gather-evidence\SKILL.md',
        'skills\gather-evidence\agents\openai.yaml'
    )
    $expectedEvidenceFiles = @(foreach ($relative in $evidencePaths) {
        $payloadFile = Join-Path $testRepo "payload\$relative"
        '{0}|{1}' -f $relative, (Get-FileHash -LiteralPath $payloadFile -Algorithm SHA256).Hash
    })
    $evidenceDifferences = @(Compare-Object -ReferenceObject $expectedEvidenceFiles -DifferenceObject @(Get-TreeSnapshot $evidenceHome))
    Assert-True -Condition ($evidenceDifferences.Count -eq 0) -Message 'independent evidence install contains exactly its skill and collector role'

    $hatchHome = Join-Path $testRoot 'hatch-home'; New-Item -ItemType Directory -Force -Path $hatchHome | Out-Null
    $hatchMissingBefore = Get-TreeSnapshot $hatchHome
    Assert-True -Condition (Invoke-Captured $installScript @('-Component','hatch-pet','-CodexHome',$hatchHome)) -Message 'hatch missing-dependency preview succeeds'
    Assert-Contains $capturedOutput 'DEPENDENCY MISSING hatch-pet'
    Assert-True -Condition (!(Invoke-Captured $installScript @('-Apply','-Component','hatch-pet','-CodexHome',$hatchHome))) -Message 'hatch missing dependency blocks Apply'
    Assert-True -Condition (((Get-TreeSnapshot $hatchHome) -join "`n") -eq ($hatchMissingBefore -join "`n")) -Message 'missing dependency writes nothing'
    Assert-True -Condition (Invoke-Captured $syncScript @('-Component','hatch-pet','-CodexHome',$hatchHome)) -Message 'sync missing-dependency preview succeeds'
    Assert-Contains $capturedOutput 'DEPENDENCY MISSING hatch-pet'
    Assert-True -Condition (!(Invoke-Captured $syncScript @('-Apply','-Component','hatch-pet','-PlanHash',('0' * 64),'-CodexHome',$hatchHome))) -Message 'sync missing dependency blocks Apply'
    Assert-True -Condition (((Get-TreeSnapshot $hatchHome) -join "`n") -eq ($hatchMissingBefore -join "`n")) -Message 'sync missing dependency writes nothing'
    $dependencyReparseHome = Join-Path $testRoot 'dependency-reparse-home'; $dependencyReparseTarget = Join-Path $testRoot 'dependency-reparse-target'
    New-Item -ItemType Directory -Force -Path (Join-Path $dependencyReparseHome 'skills\.system\imagegen'),$dependencyReparseTarget | Out-Null
    Write-TestFile (Join-Path $dependencyReparseTarget 'target.txt') 'dependency target'
    New-TestJunction (Join-Path $dependencyReparseHome 'skills\.system\imagegen\SKILL.md') $dependencyReparseTarget
    $dependencyRepoBefore = Get-TreeSnapshot $testRepo; $dependencyHomeBefore = Get-TreeSnapshot $dependencyReparseHome; $dependencyTargetBefore = Get-TreeSnapshot $dependencyReparseTarget
    Assert-True -Condition (!(Invoke-Captured $installScript @('-Apply','-Component','hatch-pet','-CodexHome',$dependencyReparseHome))) -Message 'install rejects dependency leaf reparse'
    Assert-True -Condition ($capturedError -match 'reparse point') -Message 'install dependency leaf reparse error is explicit'
    Assert-True -Condition (!(Invoke-Captured $syncScript @('-Apply','-Component','hatch-pet','-PlanHash',('0' * 64),'-CodexHome',$dependencyReparseHome))) -Message 'sync rejects dependency leaf reparse'
    Assert-True -Condition ($capturedError -match 'reparse point') -Message 'sync dependency leaf reparse error is explicit'
    Assert-True -Condition (((Get-TreeSnapshot $testRepo) -join "`n") -eq ($dependencyRepoBefore -join "`n") -and ((Get-TreeSnapshot $dependencyReparseHome) -join "`n") -eq ($dependencyHomeBefore -join "`n")) -Message 'dependency leaf reparse preserves repo and live files'
    Assert-True -Condition (((Get-TreeSnapshot $dependencyReparseTarget) -join "`n") -eq ($dependencyTargetBefore -join "`n")) -Message 'dependency reparse target is unchanged'
    $imagegen = Join-Path $hatchHome 'skills\.system\imagegen\SKILL.md'; Write-TestFile $imagegen 'test imagegen dependency'
    $imagegenHash = (Get-FileHash $imagegen -Algorithm SHA256).Hash
    Assert-True -Condition (Invoke-Captured $installScript @('-Apply','-Component','hatch-pet','-CodexHome',$hatchHome)) -Message 'hatch installs with dependency'
    Assert-True -Condition ((Get-ChildItem -LiteralPath (Join-Path $hatchHome 'skills\hatch-pet') -Force -Recurse -File).Count -eq 14) -Message 'hatch installs 14 files'
    foreach ($relative in $expectedHatchFiles) { $installed = Join-Path $hatchHome ('skills\hatch-pet\' + ($relative -replace '/', '\')); $payload = Join-Path $testRepo ('payload\skills\hatch-pet\' + ($relative -replace '/', '\')); Assert-True -Condition ((Get-FileHash $installed -Algorithm SHA256).Hash -eq (Get-FileHash $payload -Algorithm SHA256).Hash) -Message "hatch installed hash $relative" }
    Assert-True -Condition ((Get-FileHash $imagegen -Algorithm SHA256).Hash -eq $imagegenHash) -Message 'system dependency is unchanged'
    foreach ($otherComponentPath in @('AGENTS.md','agents/evidence_collector.toml','skills/decision-led-engineering-v2-1/SKILL.md')) { Assert-True -Condition (!(Test-Path (Join-Path $hatchHome ($otherComponentPath -replace '/', '\')))) -Message "hatch excludes $otherComponentPath" }

    foreach ($blockedName in @('credentials.txt','debug.log','.codex-collaboration-kit-staging-test','token-store.db')) { Write-TestFile (Join-Path $testRepo ('payload\skills\hatch-pet\' + $blockedName)) 'blocked' }
    $blockedHome = Join-Path $testRoot 'blocked-home'; Write-TestFile (Join-Path $blockedHome 'skills\.system\imagegen\SKILL.md') 'dependency'
    Assert-True -Condition (Invoke-Captured $installScript @('-Component','hatch-pet','-CodexHome',$blockedHome)) -Message 'blocked payload preview succeeds'
    Assert-Contains $capturedOutput 'EXCLUDED skills/hatch-pet/credentials.txt'; Assert-Contains $capturedOutput 'EXCLUDED skills/hatch-pet/debug.log'
    Assert-True -Condition (Invoke-Captured $installScript @('-Apply','-Component','hatch-pet','-CodexHome',$blockedHome)) -Message 'blocked payload apply succeeds'
    foreach ($blockedName in @('credentials.txt','debug.log','.codex-collaboration-kit-staging-test','token-store.db')) { Assert-True -Condition (!(Test-Path (Join-Path $blockedHome ('skills\hatch-pet\' + $blockedName)))) -Message "blocked payload $blockedName is not deployed" }

    $repoBeforeSync = Get-TreeSnapshot $testRepo
    Write-TestFile (Join-Path $hatchHome 'skills\hatch-pet\new-safe.txt') 'new safe'
    Assert-True -Condition (Invoke-Captured $syncScript @('-CodexHome',$hatchHome)) -Message 'sync all preview succeeds'
    Assert-Contains $capturedOutput 'COMPONENT shared-configuration'; Assert-Contains $capturedOutput 'COMPONENT hatch-pet'
    Assert-True -Condition (@($capturedOutput | Where-Object { $_ -match '^PLANHASH ' }).Count -eq 0) -Message 'all sync preview has no global PlanHash'
    Assert-True -Condition (((Get-TreeSnapshot $testRepo) -join "`n") -eq ($repoBeforeSync -join "`n")) -Message 'all sync preview writes nothing'
    Assert-True -Condition (Invoke-Captured $syncScript @('-Component','hatch-pet','-CodexHome',$hatchHome)) -Message 'owned hatch preview succeeds'
    Assert-Contains $capturedOutput 'ADD skills\hatch-pet\new-safe.txt'
    $hatchPlan = Get-PlanHash $capturedOutput; $componentsHash = (Get-FileHash $manifestPath -Algorithm SHA256).Hash
    Assert-True -Condition (Invoke-Captured $syncScript @('-Apply','-Component','hatch-pet','-PlanHash',$hatchPlan,'-CodexHome',$hatchHome)) -Message 'owned hatch add applies'
    Assert-True -Condition ((Get-FileHash $manifestPath -Algorithm SHA256).Hash -eq $componentsHash) -Message 'owned hatch add does not change manifest'
    Assert-True -Condition ((Get-FileHash (Join-Path $hatchHome 'skills\hatch-pet\new-safe.txt') -Algorithm SHA256).Hash -eq (Get-FileHash (Join-Path $testRepo 'payload\skills\hatch-pet\new-safe.txt') -Algorithm SHA256).Hash) -Message 'owned hatch add payload hash matches live'

    Write-TestFile (Join-Path $hatchHome 'skills\FreshSkill\SKILL.md') 'fresh skill'; Write-TestFile (Join-Path $hatchHome 'skills\FreshSkill\safe.txt') 'safe'
    Write-TestFile (Join-Path $hatchHome 'agents\fresh_agent.toml') 'name = "fresh"'
    $unknownBefore = Get-TreeSnapshot $testRepo
    Assert-True -Condition (Invoke-Captured $syncScript @('-CodexHome',$hatchHome)) -Message 'unknown all preview succeeds'
    Assert-Contains $capturedOutput 'COMPONENT FreshSkill'; Assert-Contains $capturedOutput 'COMPONENT agent-fresh_agent'
    Assert-True -Condition (((Get-TreeSnapshot $testRepo) -join "`n") -eq ($unknownBefore -join "`n")) -Message 'unknown preview writes nothing'
    $freshSkillPreviewRepo = Get-TreeSnapshot $testRepo
    Assert-True -Condition (Invoke-Captured $syncScript @('-Component','FreshSkill','-CodexHome',$hatchHome)) -Message 'unknown skill preview succeeds'
    $freshSkillHash = Get-PlanHash $capturedOutput
    Assert-True -Condition (((Get-TreeSnapshot $testRepo) -join "`n") -eq ($freshSkillPreviewRepo -join "`n")) -Message 'unknown skill preview preserves full repo'
    Assert-True -Condition (Invoke-Captured $syncScript @('-Apply','-Component','FreshSkill','-PlanHash',$freshSkillHash,'-CodexHome',$hatchHome)) -Message 'unknown skill applies'
    $freshAgentPreviewRepo = Get-TreeSnapshot $testRepo
    Assert-True -Condition (Invoke-Captured $syncScript @('-Component','agent-fresh_agent','-CodexHome',$hatchHome)) -Message 'unknown agent preview succeeds'
    $freshAgentHash = Get-PlanHash $capturedOutput
    Assert-True -Condition (((Get-TreeSnapshot $testRepo) -join "`n") -eq ($freshAgentPreviewRepo -join "`n")) -Message 'unknown agent preview preserves full repo'
    Assert-True -Condition (Invoke-Captured $syncScript @('-Apply','-Component','agent-fresh_agent','-PlanHash',$freshAgentHash,'-CodexHome',$hatchHome)) -Message 'unknown agent applies'
    $manifestAfterUnknown = Get-Content $manifestPath -Raw | ConvertFrom-Json
    Assert-True -Condition (@($manifestAfterUnknown.components).Count -eq ($initialComponentCount + 2) -and @($manifestAfterUnknown.components | Where-Object name -eq 'FreshSkill').Count -eq 1 -and @($manifestAfterUnknown.components | Where-Object name -eq 'agent-fresh_agent').Count -eq 1) -Message 'unknown components are separate manifest entries'
    Assert-True -Condition ((@($manifestAfterUnknown.components | Where-Object name -eq 'shared-configuration').Count -eq 1) -and (@($manifestAfterUnknown.components | Where-Object name -eq 'hatch-pet').Count -eq 1)) -Message 'original components remain complete'
    $freshSkillEntry = @($manifestAfterUnknown.components | Where-Object name -eq 'FreshSkill')[0]; $freshAgentEntry = @($manifestAfterUnknown.components | Where-Object name -eq 'agent-fresh_agent')[0]
    Assert-True -Condition ([string]$freshSkillEntry.owned[0] -eq 'skills/FreshSkill' -and @($freshSkillEntry.dependencies).Count -eq 0 -and [string]$freshAgentEntry.owned[0] -eq 'agents/fresh_agent.toml' -and @($freshAgentEntry.dependencies).Count -eq 0) -Message 'unknown owned specs and dependencies are exact'
    Assert-True -Condition ((Test-Path (Join-Path $testRepo 'payload\skills\FreshSkill\SKILL.md')) -and (Test-Path (Join-Path $testRepo 'payload\agents\fresh_agent.toml'))) -Message 'unknown payload files are present'
    Assert-True -Condition ((Get-FileHash (Join-Path $testRepo 'payload\skills\FreshSkill\SKILL.md') -Algorithm SHA256).Hash -eq (Get-FileHash (Join-Path $hatchHome 'skills\FreshSkill\SKILL.md') -Algorithm SHA256).Hash) -Message 'unknown skill payload hash matches live'
    Assert-True -Condition ((Get-FileHash (Join-Path $testRepo 'payload\agents\fresh_agent.toml') -Algorithm SHA256).Hash -eq (Get-FileHash (Join-Path $hatchHome 'agents\fresh_agent.toml') -Algorithm SHA256).Hash) -Message 'unknown agent payload hash matches live'

    Write-TestFile (Join-Path $hatchHome 'skills\StaleSkill\SKILL.md') 'stale original'
    Assert-True -Condition (Invoke-Captured $syncScript @('-Component','StaleSkill','-CodexHome',$hatchHome)) -Message 'stale skill preview succeeds'
    $staleHash = Get-PlanHash $capturedOutput; $staleRepoBefore = Get-TreeSnapshot $testRepo
    Write-TestFile (Join-Path $hatchHome 'skills\StaleSkill\SKILL.md') 'stale changed'
    Assert-True -Condition (!(Invoke-Captured $syncScript @('-Apply','-Component','StaleSkill','-PlanHash',$staleHash,'-CodexHome',$hatchHome))) -Message 'stale hash rejects changed candidate'
    Assert-True -Condition ($capturedError -match 'PLANHASH mismatch') -Message 'stale hash reports mismatch'
    Assert-True -Condition (((Get-TreeSnapshot $testRepo) -join "`n") -eq ($staleRepoBefore -join "`n")) -Message 'stale hash preserves complete repo'
    Write-TestFile (Join-Path $hatchHome 'skills\shared-configuration\SKILL.md') 'collision'
    $collisionRepoBefore = Get-TreeSnapshot $testRepo
    Assert-True -Condition (!(Invoke-Captured $syncScript @('-Component','shared-configuration','-CodexHome',$hatchHome))) -Message 'candidate component name collision blocks'
    Assert-Contains $capturedOutput 'CANDIDATE-NAME-CONFLICT'; Assert-True -Condition (((Get-TreeSnapshot $testRepo) -join "`n") -eq ($collisionRepoBefore -join "`n")) -Message 'collision preserves repo'
    Assert-True -Condition (Invoke-Captured $syncScript @('-Component','hatch-pet','-CodexHome',$hatchHome)) -Message 'manifest remains readable after candidate rejection'

    $dualRepo = Join-Path $testRoot 'dual-repo'; Copy-Item $repoRoot $dualRepo -Recurse -Force
    $dualHome = Join-Path $testRoot 'dual-home'; New-Item -ItemType Directory -Force -Path $dualHome | Out-Null
    Write-TestFile (Join-Path $dualHome 'skills\.system\imagegen\SKILL.md') 'dependency'
    Assert-True -Condition (Invoke-Captured (Join-Path $dualRepo 'install.ps1') @('-Apply','-Component','shared-configuration','-CodexHome',$dualHome)) -Message "dual shared configuration install: $capturedError"
    Assert-True -Condition (Invoke-Captured (Join-Path $dualRepo 'install.ps1') @('-Apply','-Component','architecture-collaboration-v2-1','-CodexHome',$dualHome)) -Message 'dual LED v2.1 install'
    Assert-True -Condition (Test-Path (Join-Path $dualHome 'AGENTS.md')) -Message 'dual shared configuration file exists'
    Assert-True -Condition (Invoke-Captured (Join-Path $dualRepo 'install.ps1') @('-Apply','-Component','hatch-pet','-CodexHome',$dualHome)) -Message "dual hatch install: $capturedError"
    Assert-True -Condition (Test-Path (Join-Path $dualHome 'skills\hatch-pet\SKILL.md')) -Message 'dual hatch owned file exists'
    $extraPath = Join-Path $dualHome 'skills\hatch-pet\extra.txt'; Write-TestFile $extraPath 'extra'; $extraHash = (Get-FileHash $extraPath -Algorithm SHA256).Hash
    $dualArchSnapshot = @(Get-TreeSnapshot $dualHome | Where-Object { $_ -match '^(AGENTS\.md\||skills\\decision-led-engineering-v2-1\\)' })
    Assert-True -Condition ($dualArchSnapshot.Count -eq (1 + $ledV21Paths.Count)) -Message 'combined install includes the shared configuration and LED v2.1 skill'
    $imagegenSnapshot = Get-TreeSnapshot (Join-Path $dualHome 'skills\.system\imagegen')
    $dualBeforeUninstall = Get-TreeSnapshot $dualHome
    Assert-True -Condition (Invoke-Captured (Join-Path $dualRepo 'uninstall.ps1') @('-Component','hatch-pet','-CodexHome',$dualHome)) -Message 'hatch uninstall preview succeeds'
    $uninstallHash1 = Get-PlanHash $capturedOutput
    Assert-True -Condition (Invoke-Captured (Join-Path $dualRepo 'uninstall.ps1') @('-Component','hatch-pet','-CodexHome',$dualHome)) -Message 'hatch uninstall repeated preview succeeds'
    Assert-True -Condition ((Get-PlanHash $capturedOutput) -eq $uninstallHash1) -Message 'uninstall PlanHash stable'
    Assert-True -Condition (((Get-TreeSnapshot $dualHome) -join "`n") -eq ($dualBeforeUninstall -join "`n")) -Message 'uninstall preview writes nothing'
    Assert-True -Condition (Invoke-Captured (Join-Path $dualRepo 'uninstall.ps1') @('-Apply','-Component','hatch-pet','-PlanHash',$uninstallHash1,'-CodexHome',$dualHome)) -Message 'hatch uninstall applies alone'
    Assert-True -Condition (@(Get-TreeSnapshot $dualHome | Where-Object { $_ -match 'skills\\hatch-pet\\' }).Count -eq 1) -Message 'extra hatch file preserved'
    $dualArchAfter = @(Get-TreeSnapshot $dualHome | Where-Object { $_ -match '^(AGENTS\.md\||skills\\decision-led-engineering-v2-1\\)' })
    Assert-True -Condition (($dualArchAfter -join "`n") -eq ($dualArchSnapshot -join "`n")) -Message 'architecture hashes preserved on hatch uninstall'
    Assert-True -Condition ((Test-Path $extraPath) -and ((Get-FileHash $extraPath -Algorithm SHA256).Hash -eq $extraHash)) -Message 'extra hatch file and hash preserved'
    Assert-True -Condition (((Get-TreeSnapshot (Join-Path $dualHome 'skills\.system\imagegen')) -join "`n") -eq ($imagegenSnapshot -join "`n")) -Message 'dependency hashes preserved on uninstall'

    $cleanRepo = Join-Path $testRoot 'clean-repo'; Copy-Item $repoRoot $cleanRepo -Recurse -Force
    $cleanHome = Join-Path $testRoot 'clean-home'; New-Item -ItemType Directory -Force -Path $cleanHome | Out-Null
    Write-TestFile (Join-Path $cleanHome 'skills\.system\imagegen\SKILL.md') 'dependency'
    Assert-True -Condition (Invoke-Captured (Join-Path $cleanRepo 'install.ps1') @('-Apply','-Component','hatch-pet','-CodexHome',$cleanHome)) -Message "clean hatch install: $capturedError"
    Assert-True -Condition (Test-Path (Join-Path $cleanHome 'skills\hatch-pet\SKILL.md')) -Message 'clean hatch owned file exists'
    Assert-True -Condition (Invoke-Captured (Join-Path $cleanRepo 'uninstall.ps1') @('-Component','hatch-pet','-CodexHome',$cleanHome)) -Message 'clean hatch uninstall preview'
    $cleanHash = Get-PlanHash $capturedOutput
    Assert-True -Condition (Invoke-Captured (Join-Path $cleanRepo 'uninstall.ps1') @('-Apply','-Component','hatch-pet','-PlanHash',$cleanHash,'-CodexHome',$cleanHome)) -Message 'clean hatch uninstall apply'
    Assert-True -Condition (!(Test-Path (Join-Path $cleanHome 'skills\hatch-pet')) -and (Test-Path (Join-Path $cleanHome 'skills'))) -Message 'empty hatch tree removed but skills root retained'

    $conflictRepo = Join-Path $testRoot 'conflict-repo'; Copy-Item $repoRoot $conflictRepo -Recurse -Force
    $conflictHome = Join-Path $testRoot 'conflict-home'; New-Item -ItemType Directory -Force -Path $conflictHome | Out-Null; Write-TestFile (Join-Path $conflictHome 'skills\.system\imagegen\SKILL.md') 'dependency'
    Assert-True -Condition (Invoke-Captured (Join-Path $conflictRepo 'install.ps1') @('-Apply','-Component','hatch-pet','-CodexHome',$conflictHome)) -Message "conflict hatch install: $capturedError"
    Assert-True -Condition (Test-Path (Join-Path $conflictHome 'skills\hatch-pet\SKILL.md')) -Message 'conflict hatch owned file exists'
    $modified = Join-Path $conflictHome 'skills\hatch-pet\SKILL.md'; Write-TestFile $modified 'modified'
    $conflictBefore = Get-TreeSnapshot $conflictHome
    Assert-True -Condition (!(Invoke-Captured (Join-Path $conflictRepo 'uninstall.ps1') @('-Component','hatch-pet','-CodexHome',$conflictHome))) -Message 'modified uninstall preview conflicts'
    Assert-True -Condition ((($capturedError -match 'CONFLICT') -or (($capturedOutput -join "`n") -match 'CONFLICT'))) -Message 'conflict uninstall reports CONFLICT'
    $conflictPlan = Get-PlanHash $capturedOutput
    Assert-True -Condition (!(Invoke-Captured (Join-Path $conflictRepo 'uninstall.ps1') @('-Apply','-Component','hatch-pet','-PlanHash',$conflictPlan,'-CodexHome',$conflictHome))) -Message 'modified uninstall Apply conflicts'
    Assert-True -Condition (((Get-TreeSnapshot $conflictHome) -join "`n") -eq ($conflictBefore -join "`n")) -Message 'conflict uninstall removes nothing'

    $missingRepo = Join-Path $testRoot 'missing-repo'; Copy-Item $repoRoot $missingRepo -Recurse -Force
    $missingHome = Join-Path $testRoot 'missing-home'; New-Item -ItemType Directory -Force -Path $missingHome | Out-Null; Write-TestFile (Join-Path $missingHome 'skills\.system\imagegen\SKILL.md') 'dependency'
    Assert-True -Condition (Invoke-Captured (Join-Path $missingRepo 'install.ps1') @('-Apply','-Component','hatch-pet','-CodexHome',$missingHome)) -Message "missing hatch install: $capturedError"
    Assert-True -Condition (Test-Path (Join-Path $missingHome 'skills\hatch-pet\LICENSE.txt')) -Message 'missing stale setup owned file exists'
    Assert-True -Condition (Invoke-Captured (Join-Path $missingRepo 'uninstall.ps1') @('-Component','hatch-pet','-CodexHome',$missingHome)) -Message 'missing uninstall preview'
    $missingPlan = Get-PlanHash $capturedOutput; [IO.File]::Delete((Join-Path $missingHome 'skills\hatch-pet\LICENSE.txt')); $missingBefore = Get-TreeSnapshot $missingHome
    Assert-True -Condition (!(Invoke-Captured (Join-Path $missingRepo 'uninstall.ps1') @('-Apply','-Component','hatch-pet','-PlanHash',$missingPlan,'-CodexHome',$missingHome))) -Message 'missing stale uninstall rejects'
    Assert-True -Condition ($capturedError -match 'PLANHASH mismatch') -Message 'stale uninstall reports PLANHASH mismatch'
    Assert-True -Condition (((Get-TreeSnapshot $missingHome) -join "`n") -eq ($missingBefore -join "`n")) -Message 'missing stale uninstall preserves remaining files'

    $externalLib = Join-Path $testRoot 'external-lib'; New-Item -ItemType Directory -Force -Path $externalLib | Out-Null
    $marker = Join-Path $testRoot 'bootstrap-marker.txt'; Write-TestFile (Join-Path $externalLib 'ComponentManifest.ps1') "[IO.File]::WriteAllText('$marker','executed')"
    foreach ($entry in @('install.ps1','sync.ps1','uninstall.ps1')) {
        $bootstrapRepo = Join-Path $testRoot ('bootstrap-' + $entry.Replace('.ps1','')); Copy-Item $repoRoot $bootstrapRepo -Recurse -Force
        Remove-Item -LiteralPath (Join-Path $bootstrapRepo 'lib') -Recurse -Force
        New-TestJunction -Link (Join-Path $bootstrapRepo 'lib') -Target $externalLib
        Assert-True -Condition (!(Invoke-Captured (Join-Path $bootstrapRepo $entry) @('-Component','shared-configuration','-CodexHome',(Join-Path $testRoot 'bootstrap-home')))) -Message "$entry rejects external helper"
        Assert-True -Condition (!(Test-Path $marker)) -Message "$entry does not execute external helper"
    }
    $rootLinkTarget = Join-Path $testRoot 'root-link-target'; New-Item -ItemType Directory -Force -Path $rootLinkTarget | Out-Null
    $rootLink = Join-Path $testRoot 'root-link'; New-TestJunction $rootLink $rootLinkTarget
    Assert-True -Condition (!(Invoke-Captured $uninstallScript @('-Component','shared-configuration','-CodexHome',$rootLink))) -Message 'uninstall rejects CodexHome junction'
    $liveJunctionHome = Join-Path $testRoot 'live-junction-home'; New-Item -ItemType Directory -Force -Path $liveJunctionHome | Out-Null; Write-TestFile (Join-Path $liveJunctionHome 'skills\.system\imagegen\SKILL.md') 'dependency'
    $liveTarget = Join-Path $testRoot 'live-hatch-target'; New-Item -ItemType Directory -Force -Path $liveTarget | Out-Null; Write-TestFile (Join-Path $liveTarget 'SKILL.md') 'untouched'
    New-Item -ItemType Directory -Force -Path (Join-Path $liveJunctionHome 'skills') | Out-Null; New-TestJunction (Join-Path $liveJunctionHome 'skills\hatch-pet') $liveTarget
    Assert-True -Condition (!(Invoke-Captured $uninstallScript @('-Component','hatch-pet','-CodexHome',$liveJunctionHome))) -Message 'uninstall rejects live owned junction'
    Assert-True -Condition ([IO.File]::ReadAllText((Join-Path $liveTarget 'SKILL.md')) -eq 'untouched') -Message 'junction target is untouched'
    Write-Output ("PASS: {0} assertions" -f $passed)
} finally {
    foreach ($junction in @($junctions.ToArray() | Sort-Object Length -Descending)) {
        if (Test-Path -LiteralPath $junction) {
            $full = [IO.Path]::GetFullPath($junction); $root = [IO.Path]::GetFullPath($testRoot).TrimEnd('\') + '\'
            if (!$full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { throw "Refusing cleanup outside test root: $full" }
            $item = Get-Item -LiteralPath $full -Force
            if (![bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "Refusing non-reparse cleanup: $full" }
            $item.Delete()
        }
    }
    if ([IO.Directory]::Exists($testRoot)) {
        $readOnly = [IO.FileAttributes]::ReadOnly
        foreach ($entry in @(Get-ChildItem -LiteralPath $testRoot -Force -Recurse -ErrorAction Stop)) {
            if (($entry.Attributes -band $readOnly) -ne 0) {
                $entry.Attributes = $entry.Attributes -bxor $readOnly
            }
        }
        $testRootItem = Get-Item -LiteralPath $testRoot -Force -ErrorAction Stop
        if (($testRootItem.Attributes -band $readOnly) -ne 0) {
            $testRootItem.Attributes = $testRootItem.Attributes -bxor $readOnly
        }
        [IO.Directory]::Delete($testRoot, $true)
    }
}
