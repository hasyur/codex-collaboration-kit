Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('codex-collaboration-kit-test-' + [guid]::NewGuid().ToString('N'))
$passed = 0
$junctions = New-Object System.Collections.Generic.List[string]

function Assert-True {
    param([Parameter(Mandatory = $true)][bool]$Condition, [Parameter(Mandatory = $true)][string]$Message)
    if (!$Condition) {
        throw "ASSERTION FAILED: $Message"
    }
    $script:passed++
}

function Assert-Contains {
    param([Parameter(Mandatory = $true)][object[]]$Output, [Parameter(Mandatory = $true)][string]$Text)
    Assert-True -Condition (($Output -join "`n") -match [regex]::Escape($Text)) -Message "output contains '$Text'"
}

function Assert-RoleModel {
    param(
        [Parameter(Mandatory = $true)][string]$Text,
        [Parameter(Mandatory = $true)][string]$Label,
        [Parameter(Mandatory = $true)][string]$Model,
        [Parameter(Mandatory = $true)][string]$Effort
    )
    Assert-True -Condition ($Text -match ('(?m)^model = "' + [regex]::Escape($Model) + '"\r?$')) -Message ("{0} model is {1}" -f $Label, $Model)
    Assert-True -Condition ($Text -match ('(?m)^model_reasoning_effort = "' + [regex]::Escape($Effort) + '"\r?$')) -Message ("{0} reasoning effort is {1}" -f $Label, $Effort)
}

function Get-TreeSnapshot {
    param([Parameter(Mandatory = $true)][string]$Root)
    if (!(Test-Path -LiteralPath $Root -PathType Container)) {
        return @()
    }
    return @(
        Get-ChildItem -LiteralPath $Root -Force -Recurse -File |
            Sort-Object FullName |
            ForEach-Object {
                $relative = $_.FullName.Substring($Root.Length).TrimStart('\', '/')
                '{0}|{1}' -f $relative, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            }
    )
}

function Invoke-Captured {
    param(
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [Parameter(Mandatory = $true)][string[]]$Arguments
    )
    $script:capturedOutput = @()
    $script:capturedError = $null
    $parameterMap = @{}
    for ($index = 0; $index -lt $Arguments.Count; $index++) {
        $token = $Arguments[$index]
        if ($token -notmatch '^-(.+)$') {
            throw "Test argument is not a named parameter: $token"
        }
        $name = $Matches[1]
        if ($name -eq 'Apply') {
            $parameterMap[$name] = $true
        } elseif (($index + 1) -lt $Arguments.Count -and $Arguments[$index + 1] -notmatch '^-.+') {
            $index++
            $parameterMap[$name] = $Arguments[$index]
        } else {
            $parameterMap[$name] = $true
        }
    }
    try {
        $buffer = New-Object System.Collections.Generic.List[object]
        & $ScriptPath @parameterMap 2>&1 | ForEach-Object { [void]$buffer.Add($_) }
        $script:capturedOutput = @($buffer.ToArray())
        return $true
    } catch {
        if ($null -ne $buffer) {
            $script:capturedOutput = @($buffer.ToArray())
        }
        $script:capturedError = $_.Exception.Message
        return $false
    }
}

function Get-PlanHashFromOutput {
    param([Parameter(Mandatory = $true)][object[]]$Output)
    $matches = @($Output | Where-Object { $_ -match '^PLANHASH [0-9a-f]{64}$' })
    Assert-True -Condition ($matches.Count -eq 1) -Message 'exactly one PLANHASH is printed'
    return ($matches[0] -split ' ')[1]
}

function Write-TestFile {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Content)
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
    [IO.File]::WriteAllText($Path, $Content)
}

function New-TestJunction {
    param([Parameter(Mandatory = $true)][string]$Link, [Parameter(Mandatory = $true)][string]$Target)
    New-Item -ItemType Junction -Path $Link -Target $Target -ErrorAction Stop | Out-Null
    $item = Get-Item -LiteralPath $Link -Force
    Assert-True -Condition ([bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) -Message "junction created: $Link"
    [void]$script:junctions.Add($Link)
}

function Assert-SixLineCard {
    param([Parameter(Mandatory = $true)][string]$Text, [Parameter(Mandatory = $true)][string]$Label)
    foreach ($field in @('可见结果：', '用户操作路径：', '唯一基线：', '允许范围：', '验收证据：', '交付权限：')) {
        Assert-True -Condition ($Text -match [regex]::Escape($field)) -Message "$Label contains six-line field $field"
    }
    Assert-Contains -Output @($Text) -Text '允许范围：（工作模式：探索 / 交付；含必须保留、明确不做）'
    foreach ($legacyField in @('决策版本：', '可观察结果：', '必须保留：', '禁止事项：', '验证方式：', '未确认的上层推断：', '写入授权：')) {
        Assert-True -Condition ($Text -notmatch ('(?m)^' + [regex]::Escape($legacyField))) -Message "$Label does not retain legacy field $legacyField"
    }
}

try {
    New-Item -ItemType Directory -Force -Path $testRoot | Out-Null
    $testRepo = Join-Path $testRoot 'repo'
    Copy-Item -LiteralPath $repoRoot -Destination $testRepo -Recurse -Force

    $d014Skill = [IO.File]::ReadAllText((Join-Path $testRepo 'payload\skills\decision-led-engineering\SKILL.md'))
    $d014Implementer = [IO.File]::ReadAllText((Join-Path $testRepo 'payload\agents\codesign_implementer.toml'))
    $d014Evidence = [IO.File]::ReadAllText((Join-Path $testRepo 'payload\agents\codesign_evidence.toml'))
    $d014Auditor = [IO.File]::ReadAllText((Join-Path $testRepo 'payload\agents\codesign_auditor.toml'))
    Assert-RoleModel -Text $d014Implementer -Label 'source implementer' -Model 'gpt-6-luna' -Effort 'max'
    Assert-RoleModel -Text $d014Evidence -Label 'source evidence' -Model 'gpt-6-luna' -Effort 'max'
    Assert-RoleModel -Text $d014Auditor -Label 'source auditor' -Model 'gpt-6.1-sol' -Effort 'high'
    Assert-Contains -Output @($d014Skill) -Text '每轮实施只能使用一个由主线程确认的有效架构基线'
    Assert-Contains -Output @($d014Skill) -Text '不得自动判优，立即停机并交由用户选定唯一基线'
    Assert-Contains -Output @($d014Skill) -Text '核心概念、模块职责、事实来源以及模型与代码的权威归属'
    Assert-Contains -Output @($d014Skill) -Text '每轮只推进一个用户可判断的端到端结果；跨出允许范围或同时解决其他问题时停机返回主线程'
    Assert-Contains -Output @($d014Skill) -Text '所有新增生产级机制（不限于字段）都必须同时有当前风险证据、当前生产者/写入者和当前消费者'
    Assert-Contains -Output @($d014Skill) -Text '任何审计账本、哈希、多重校验或其他生产级机制缺一不得加入或应判为范围偏离'
    Assert-Contains -Output @($d014Skill) -Text '组件安装、同步和破坏性卸载保护中的现有哈希安全例外必须保留'
    Assert-Contains -Output @($d014Skill) -Text '冻结后的任何写入都会使旧审查失效'
    Assert-SixLineCard -Text $d014Skill -Label 'source skill'
    Assert-Contains -Output @($d014Skill) -Text '唯一基线：（独立 / 补充 D-___ / 替代 D-___）'
    Assert-Contains -Output @($d014Skill) -Text '整卡是本轮唯一事实源，不与其他短包并存'
    Assert-Contains -Output @($d014Skill) -Text '新决定必须明确是独立、补充还是替代既有决定'
    Assert-Contains -Output @($d014Skill) -Text '验证阶梯固定为：纯逻辑定向测试 → 隔离数据端到端 → 性能/调用量 → 经授权真实数据烟测 → 全量测试 → 独立审查'
    Assert-Contains -Output @($d014Skill) -Text '失败先归类为产品缺陷、测试环境缺陷或网络故障'
    Assert-Contains -Output @($d014Skill) -Text '过程产物在创建时登记到当前任务快照的精确路径'
    Assert-Contains -Output @($d014Skill) -Text '最终报告固定五轴：代码、测试、真实数据、运行进程、Git'
    Assert-Contains -Output @($d014Skill) -Text '交付权限可以在一句话中组合确认，但执行和最终状态仍逐项记录'
    Assert-Contains -Output @($d014Implementer) -Text '发现架构来源冲突不得自动判优'
    Assert-Contains -Output @($d014Implementer) -Text 'model_reasoning_effort = "max"'
    Assert-Contains -Output @($d014Implementer) -Text '完整六行交付卡'
    Assert-Contains -Output @($d014Implementer) -Text 'description = "仅在主线程提供完整已确认六行交付卡后'
    Assert-True -Condition ($d014Implementer -notmatch 'description = .*实施短包') -Message 'source implementer description has no legacy short-package term'
    Assert-Contains -Output @($d014Implementer) -Text '唯一基线（独立 / 补充 D-___ / 替代 D-___）'
    Assert-Contains -Output @($d014Implementer) -Text '不存在未确认的上层推断'
    Assert-Contains -Output @($d014Implementer) -Text '不与旧八行短包拼接'
    Assert-Contains -Output @($d014Implementer) -Text '工作模式与当前阶段、执行权限正交'
    Assert-Contains -Output @($d014Implementer) -Text '探索：只做获批、可撤销的单次可运行实验切片'
    Assert-Contains -Output @($d014Implementer) -Text '只跑定向测试'
    Assert-Contains -Output @($d014Implementer) -Text '不要求全量测试、独立审查或提交'
    Assert-Contains -Output @($d014Implementer) -Text '交付：只有当行为已经由用户认可且主线程使用新六行卡确认交付时才执行'
    Assert-Contains -Output @($d014Implementer) -Text '纯逻辑定向测试 → 隔离数据端到端 → 性能/调用量 → 经授权真实数据烟测 → 全量测试'
    Assert-Contains -Output @($d014Implementer) -Text '真实数据烟测必须有明确授权和风险门控'
    Assert-Contains -Output @($d014Implementer) -Text '判断实际需要是随机性、相似性还是推理，选择满足需求的最小能力'
    Assert-Contains -Output @($d014Implementer) -Text '估算每次触发处理的对象数、外部调用次数及时间/成本上界'
    Assert-Contains -Output @($d014Implementer) -Text '先产出结构化决定，再执行写 Persona、发消息、查记忆或其他副作用'
    Assert-Contains -Output @($d014Implementer) -Text '每一阶段只注入明确允许清单中的上下文'
    Assert-Contains -Output @($d014Implementer) -Text '代码负责时间、随机数、ID、校验和持久化'
    Assert-Contains -Output @($d014Implementer) -Text '若主线程确认的新卡改变当前卡，立即停止旧实现'
    Assert-Contains -Output @($d014Implementer) -Text '前级失败立即停止并分类'
    Assert-Contains -Output @($d014Implementer) -Text '分类为产品缺陷、测试环境缺陷或网络故障'
    Assert-Contains -Output @($d014Implementer) -Text '过程产物创建时登记当前任务快照中的精确路径'
    Assert-Contains -Output @($d014Implementer) -Text '按代码、测试、真实数据、运行进程、Git五轴报告'
    Assert-Contains -Output @($d014Implementer) -Text '受影响边界的核心概念、模块职责、事实来源和模型/代码权威，任一项未闭合就不修改'
    Assert-Contains -Output @($d014Implementer) -Text '所有新增生产级机制（不限于字段）必须同时有当前风险证据、当前生产者/写入者和当前消费者'
    Assert-Contains -Output @($d014Implementer) -Text '探索和交付都必须在全部写入完成后停止写入并冻结同一工作树'
    Assert-Contains -Output @($d014Evidence) -Text '不得自动选择基线、补全职责或替主线程做决定'
    Assert-Contains -Output @($d014Evidence) -Text 'model_reasoning_effort = "max"'
    Assert-Contains -Output @($d014Evidence) -Text '只读收集当前代码、配置、日志和运行证据'
    Assert-Contains -Output @($d014Evidence) -Text '不要提出完整方案，不要做产品或架构决定'
    Assert-Contains -Output @($d014Evidence) -Text '只检查六行交付卡的字段是否完整、用户是否确认、是否存在未确认的上层推断'
    Assert-Contains -Output @($d014Auditor) -Text '只在交付模式的实现者完成全部写入和必要验证、并冻结同一工作树状态上审查'
    Assert-Contains -Output @($d014Auditor) -Text '六行交付卡是唯一事实源'
    Assert-Contains -Output @($d014Auditor) -Text '唯一基线（独立 / 补充 D-___ / 替代 D-___）'
    Assert-Contains -Output @($d014Auditor) -Text '若卡片不完整、未确认、工作模式不是交付、尚未冻结，或含未确认的上层推断，归类为决策缺口并停止审查'
    Assert-Contains -Output @($d014Auditor) -Text '若审查期间出现新确认卡且改变了本次冻结卡，当前审查立即失效并停止，等待新状态重新冻结；该生命周期失效不归类为决策缺口'
    Assert-True -Condition ($d014Auditor -notmatch '或新卡已改变旧卡，归类为决策缺口') -Message 'source auditor does not classify every changed card as a decision gap'
    Assert-Contains -Output @($d014Skill) -Text '工作模式与阶段及执行权限正交'
    Assert-Contains -Output @($d014Skill) -Text '探索不是正式版本交付'
    Assert-Contains -Output @($d014Skill) -Text '探索期不得调用 `codesign_auditor`'
    Assert-Contains -Output @($d014Auditor) -Text '工作模式不是交付、尚未冻结'
    Assert-Contains -Output @($d014Auditor) -Text '探索卡不进入审查'
    Assert-Contains -Output @($d014Auditor) -Text '核对交付验证是否按必要性遵循“纯逻辑定向测试 → 隔离数据端到端 → 性能/调用量 → 经授权真实数据烟测 → 全量测试”'
    Assert-Contains -Output @($d014Auditor) -Text '不要强迫不适用、未授权或被风险门控跳过的步骤'
    Assert-Contains -Output @($d014Auditor) -Text '所有新增生产级机制（不限于字段）都必须同时有当前风险证据、当前生产者/写入者和当前消费者'
    Assert-Contains -Output @($d014Auditor) -Text '组件安装、同步和破坏性卸载保护中的现有哈希安全例外必须保留'
    Assert-Contains -Output @($d014Auditor) -Text '决策缺口、实现缺陷或验证缺口'

    $installHome = Join-Path $testRoot 'install-home'
    New-Item -ItemType Directory -Force -Path $installHome | Out-Null
    Write-TestFile -Path (Join-Path $installHome 'AGENTS.md') -Content 'old-agents'
    Write-TestFile -Path (Join-Path $installHome 'keep.txt') -Content 'keep-extra'

    $installScript = Join-Path $testRepo 'install.ps1'
    $syncScript = Join-Path $testRepo 'sync.ps1'

    $installBefore = Get-TreeSnapshot -Root $installHome
    Assert-True -Condition (Invoke-Captured -ScriptPath $installScript -Arguments @('-Component', 'architecture-collaboration', '-CodexHome', $installHome)) -Message 'install preview succeeds'
    Assert-Contains -Output $capturedOutput -Text 'PREVIEW ONLY; no files written'
    Assert-True -Condition ((Get-TreeSnapshot -Root $installHome) -join "`n" -eq ($installBefore -join "`n")) -Message 'install preview writes nothing'

    Assert-True -Condition (Invoke-Captured -ScriptPath $installScript -Arguments @('-Apply', '-Component', 'architecture-collaboration', '-CodexHome', $installHome)) -Message 'install apply succeeds'
    Assert-Contains -Output $capturedOutput -Text 'BACKUP AGENTS.md'
    Assert-True -Condition (@(Get-ChildItem -LiteralPath $installHome -Filter 'AGENTS.md.incomplete-backup-*' -File).Count -eq 1) -Message 'install creates one timestamped backup'
    $backup = Get-ChildItem -LiteralPath $installHome -Filter 'AGENTS.md.incomplete-backup-*' -File | Select-Object -First 1
    Assert-True -Condition ([IO.File]::ReadAllText($backup.FullName) -eq 'old-agents') -Message 'backup preserves overwritten content'
    Assert-True -Condition ([IO.File]::ReadAllText((Join-Path $installHome 'keep.txt')) -eq 'keep-extra') -Message 'install preserves extra target files'
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path $installHome 'agents\codesign_auditor.toml')) -Message 'install adds agent payload'
    $installedD014 = @{
        skill = [IO.File]::ReadAllText((Join-Path $installHome 'skills\decision-led-engineering\SKILL.md'))
        implementer = [IO.File]::ReadAllText((Join-Path $installHome 'agents\codesign_implementer.toml'))
        evidence = [IO.File]::ReadAllText((Join-Path $installHome 'agents\codesign_evidence.toml'))
        auditor = [IO.File]::ReadAllText((Join-Path $installHome 'agents\codesign_auditor.toml'))
    }
    Assert-RoleModel -Text $installedD014.implementer -Label 'installed implementer' -Model 'gpt-6-luna' -Effort 'max'
    Assert-RoleModel -Text $installedD014.evidence -Label 'installed evidence' -Model 'gpt-6-luna' -Effort 'max'
    Assert-RoleModel -Text $installedD014.auditor -Label 'installed auditor' -Model 'gpt-6.1-sol' -Effort 'high'
    Assert-Contains -Output @($installedD014.skill) -Text '每轮实施只能使用一个由主线程确认的有效架构基线'
    Assert-Contains -Output @($installedD014.skill) -Text '不得自动判优，立即停机并交由用户选定唯一基线'
    Assert-Contains -Output @($installedD014.skill) -Text '核心概念、模块职责、事实来源以及模型与代码的权威归属'
    Assert-Contains -Output @($installedD014.skill) -Text '每轮只推进一个用户可判断的端到端结果；跨出允许范围或同时解决其他问题时停机返回主线程'
    Assert-Contains -Output @($installedD014.skill) -Text '所有新增生产级机制（不限于字段）都必须同时有当前风险证据、当前生产者/写入者和当前消费者'
    Assert-Contains -Output @($installedD014.skill) -Text '任何审计账本、哈希、多重校验或其他生产级机制缺一不得加入或应判为范围偏离'
    Assert-Contains -Output @($installedD014.skill) -Text '组件安装、同步和破坏性卸载保护中的现有哈希安全例外必须保留'
    Assert-Contains -Output @($installedD014.skill) -Text '冻结后的任何写入都会使旧审查失效'
    Assert-SixLineCard -Text $installedD014.skill -Label 'installed skill'
    Assert-Contains -Output @($installedD014.skill) -Text '唯一基线：（独立 / 补充 D-___ / 替代 D-___）'
    Assert-Contains -Output @($installedD014.skill) -Text '整卡是本轮唯一事实源，不与其他短包并存'
    Assert-Contains -Output @($installedD014.skill) -Text '新决定必须明确是独立、补充还是替代既有决定'
    Assert-Contains -Output @($installedD014.skill) -Text '验证阶梯固定为：纯逻辑定向测试 → 隔离数据端到端 → 性能/调用量 → 经授权真实数据烟测 → 全量测试 → 独立审查'
    Assert-Contains -Output @($installedD014.skill) -Text '失败先归类为产品缺陷、测试环境缺陷或网络故障'
    Assert-Contains -Output @($installedD014.skill) -Text '过程产物在创建时登记到当前任务快照的精确路径'
    Assert-Contains -Output @($installedD014.skill) -Text '最终报告固定五轴：代码、测试、真实数据、运行进程、Git'
    Assert-Contains -Output @($installedD014.skill) -Text '交付权限可以在一句话中组合确认，但执行和最终状态仍逐项记录'
    Assert-Contains -Output @($installedD014.implementer) -Text '发现架构来源冲突不得自动判优'
    Assert-Contains -Output @($installedD014.implementer) -Text 'model_reasoning_effort = "max"'
    Assert-Contains -Output @($installedD014.implementer) -Text '完整六行交付卡'
    Assert-Contains -Output @($installedD014.implementer) -Text 'description = "仅在主线程提供完整已确认六行交付卡后'
    Assert-True -Condition ($installedD014.implementer -notmatch 'description = .*实施短包') -Message 'installed implementer description has no legacy short-package term'
    Assert-Contains -Output @($installedD014.implementer) -Text '唯一基线（独立 / 补充 D-___ / 替代 D-___）'
    Assert-Contains -Output @($installedD014.implementer) -Text '不存在未确认的上层推断'
    Assert-Contains -Output @($installedD014.implementer) -Text '不与旧八行短包拼接'
    Assert-Contains -Output @($installedD014.implementer) -Text '工作模式与当前阶段、执行权限正交'
    Assert-Contains -Output @($installedD014.implementer) -Text '探索：只做获批、可撤销的单次可运行实验切片'
    Assert-Contains -Output @($installedD014.implementer) -Text '只跑定向测试'
    Assert-Contains -Output @($installedD014.implementer) -Text '不要求全量测试、独立审查或提交'
    Assert-Contains -Output @($installedD014.implementer) -Text '交付：只有当行为已经由用户认可且主线程使用新六行卡确认交付时才执行'
    Assert-Contains -Output @($installedD014.implementer) -Text '纯逻辑定向测试 → 隔离数据端到端 → 性能/调用量 → 经授权真实数据烟测 → 全量测试'
    Assert-Contains -Output @($installedD014.implementer) -Text '真实数据烟测必须有明确授权和风险门控'
    Assert-Contains -Output @($installedD014.implementer) -Text '判断实际需要是随机性、相似性还是推理，选择满足需求的最小能力'
    Assert-Contains -Output @($installedD014.implementer) -Text '估算每次触发处理的对象数、外部调用次数及时间/成本上界'
    Assert-Contains -Output @($installedD014.implementer) -Text '先产出结构化决定，再执行写 Persona、发消息、查记忆或其他副作用'
    Assert-Contains -Output @($installedD014.implementer) -Text '每一阶段只注入明确允许清单中的上下文'
    Assert-Contains -Output @($installedD014.implementer) -Text '代码负责时间、随机数、ID、校验和持久化'
    Assert-Contains -Output @($installedD014.implementer) -Text '若主线程确认的新卡改变当前卡，立即停止旧实现'
    Assert-Contains -Output @($installedD014.implementer) -Text '前级失败立即停止并分类'
    Assert-Contains -Output @($installedD014.implementer) -Text '分类为产品缺陷、测试环境缺陷或网络故障'
    Assert-Contains -Output @($installedD014.implementer) -Text '过程产物创建时登记当前任务快照中的精确路径'
    Assert-Contains -Output @($installedD014.implementer) -Text '按代码、测试、真实数据、运行进程、Git五轴报告'
    Assert-Contains -Output @($installedD014.implementer) -Text '受影响边界的核心概念、模块职责、事实来源和模型/代码权威，任一项未闭合就不修改'
    Assert-Contains -Output @($installedD014.implementer) -Text '所有新增生产级机制（不限于字段）必须同时有当前风险证据、当前生产者/写入者和当前消费者'
    Assert-Contains -Output @($installedD014.implementer) -Text '探索和交付都必须在全部写入完成后停止写入并冻结同一工作树'
    Assert-Contains -Output @($installedD014.implementer) -Text '每轮只实现一个用户可判断的端到端结果；发现范围扩散时立即停止'
    Assert-Contains -Output @($installedD014.evidence) -Text '不得自动选择基线、补全职责或替主线程做决定'
    Assert-Contains -Output @($installedD014.evidence) -Text 'model_reasoning_effort = "max"'
    Assert-Contains -Output @($installedD014.evidence) -Text '只读收集当前代码、配置、日志和运行证据'
    Assert-Contains -Output @($installedD014.evidence) -Text '不要提出完整方案，不要做产品或架构决定'
    Assert-Contains -Output @($installedD014.evidence) -Text '只检查六行交付卡的字段是否完整、用户是否确认、是否存在未确认的上层推断'
    Assert-Contains -Output @($installedD014.auditor) -Text '只在交付模式的实现者完成全部写入和必要验证、并冻结同一工作树状态上审查'
    Assert-Contains -Output @($installedD014.auditor) -Text '六行交付卡是唯一事实源'
    Assert-Contains -Output @($installedD014.auditor) -Text '唯一基线（独立 / 补充 D-___ / 替代 D-___）'
    Assert-Contains -Output @($installedD014.auditor) -Text '若卡片不完整、未确认、工作模式不是交付、尚未冻结，或含未确认的上层推断，归类为决策缺口并停止审查'
    Assert-Contains -Output @($installedD014.auditor) -Text '若审查期间出现新确认卡且改变了本次冻结卡，当前审查立即失效并停止，等待新状态重新冻结；该生命周期失效不归类为决策缺口'
    Assert-True -Condition ($installedD014.auditor -notmatch '或新卡已改变旧卡，归类为决策缺口') -Message 'installed auditor does not classify every changed card as a decision gap'
    Assert-Contains -Output @($installedD014.skill) -Text '工作模式与阶段及执行权限正交'
    Assert-Contains -Output @($installedD014.skill) -Text '探索不是正式版本交付'
    Assert-Contains -Output @($installedD014.skill) -Text '探索期不得调用 `codesign_auditor`'
    Assert-Contains -Output @($installedD014.auditor) -Text '工作模式不是交付、尚未冻结'
    Assert-Contains -Output @($installedD014.auditor) -Text '探索卡不进入审查'
    Assert-Contains -Output @($installedD014.auditor) -Text '核对交付验证是否按必要性遵循“纯逻辑定向测试 → 隔离数据端到端 → 性能/调用量 → 经授权真实数据烟测 → 全量测试”'
    Assert-Contains -Output @($installedD014.auditor) -Text '不要强迫不适用、未授权或被风险门控跳过的步骤'
    Assert-Contains -Output @($installedD014.auditor) -Text '所有新增生产级机制（不限于字段）都必须同时有当前风险证据、当前生产者/写入者和当前消费者'
    Assert-Contains -Output @($installedD014.auditor) -Text '组件安装、同步和破坏性卸载保护中的现有哈希安全例外必须保留'
    Assert-Contains -Output @($installedD014.auditor) -Text '决策缺口、实现缺陷或验证缺口'
    Assert-True -Condition ($installedD014.skill -eq $d014Skill) -Message 'installed skill payload matches source payload'
    Assert-True -Condition ($installedD014.implementer -eq $d014Implementer) -Message 'installed implementer payload matches source payload'
    Assert-True -Condition ($installedD014.evidence -eq $d014Evidence) -Message 'installed evidence payload matches source payload'
    Assert-True -Condition ($installedD014.auditor -eq $d014Auditor) -Message 'installed auditor payload matches source payload'

    $live = Join-Path $testRoot 'live'
    New-Item -ItemType Directory -Force -Path (Join-Path $live 'agents'),(Join-Path $live 'skills\decision-led-engineering'),(Join-Path $live 'skills\NewSkill') | Out-Null
    Copy-Item -LiteralPath (Join-Path $testRepo 'payload\AGENTS.md') -Destination (Join-Path $live 'AGENTS.md')
    Copy-Item -LiteralPath (Join-Path $testRepo 'payload\skills\decision-led-engineering\SKILL.md') -Destination (Join-Path $live 'skills\decision-led-engineering\SKILL.md')
    Write-TestFile -Path (Join-Path $live 'agents\new_agent.toml') -Content 'name = "new_agent"'
    Write-TestFile -Path (Join-Path $live 'skills\NewSkill\SKILL.md') -Content 'new skill'
    Write-TestFile -Path (Join-Path $live 'skills\NewSkill\assets\good.txt') -Content 'safe asset'

    foreach ($blocked in @(
        'agents\auth.toml', 'agents\credentials.toml', 'agents\token-store.toml',
        'skills\NewSkill\.env.local', 'skills\NewSkill\secrets.txt',
        'skills\NewSkill\tokens.db', 'skills\NewSkill\state.sqlite-wal',
        'skills\NewSkill\compiled.pyc', 'skills\NewSkill\__pycache__\module.pyc',
        'skills\NewSkill\debug.log', 'skills\NewSkill\state.tmp',
        'skills\NewSkill\run.temp', 'skills\NewSkill\resource.lock',
        'skills\NewSkill\debug.log.1', 'skills\NewSkill\state.tmp.part',
        'skills\NewSkill\run.temp-old', 'skills\NewSkill\resource.lock_old',
        'skills\NewSkill\cache\ignored.txt', 'skills\.system\SKILL.md',
        'skills\plugins\SKILL.md', 'skills\cache\SKILL.md',
        'skills\backup.incomplete-backup-1\SKILL.md'
    )) {
        Write-TestFile -Path (Join-Path $live $blocked) -Content 'must not enter repository'
    }

    $payloadBeforeSyncPreview = Get-TreeSnapshot -Root (Join-Path $testRepo 'payload')
    Assert-True -Condition (Invoke-Captured -ScriptPath $syncScript -Arguments @('-CodexHome', $live)) -Message 'all-components sync preview succeeds'
    Assert-Contains -Output $capturedOutput -Text 'ALL-COMPONENTS PREVIEW'
    Assert-True -Condition (@($capturedOutput | Where-Object { $_ -match '^PLANHASH ' }).Count -eq 0) -Message 'all-components preview has no apply PlanHash'
    Assert-True -Condition (Invoke-Captured -ScriptPath $syncScript -Arguments @('-Component', 'NewSkill', '-CodexHome', $live)) -Message 'new skill sync preview succeeds'
    Assert-Contains -Output $capturedOutput -Text 'PLANHASH '
    Assert-Contains -Output $capturedOutput -Text 'CANDIDATE NewSkill'
    Assert-Contains -Output $capturedOutput -Text 'EXCLUDED skills\NewSkill\.env.local'
    Assert-Contains -Output $capturedOutput -Text 'EXCLUDED skills\NewSkill\tokens.db'
    Assert-Contains -Output $capturedOutput -Text 'EXCLUDED skills\NewSkill\debug.log'
    Assert-Contains -Output $capturedOutput -Text 'EXCLUDED skills\NewSkill\state.tmp'
    Assert-Contains -Output $capturedOutput -Text 'EXCLUDED skills\NewSkill\run.temp'
    Assert-Contains -Output $capturedOutput -Text 'EXCLUDED skills\NewSkill\resource.lock'
    Assert-Contains -Output $capturedOutput -Text 'EXCLUDED skills\NewSkill\debug.log.1'
    Assert-Contains -Output $capturedOutput -Text 'EXCLUDED skills\NewSkill\state.tmp.part'
    Assert-Contains -Output $capturedOutput -Text 'EXCLUDED skills\NewSkill\run.temp-old'
    Assert-Contains -Output $capturedOutput -Text 'EXCLUDED skills\NewSkill\resource.lock_old'
    Assert-True -Condition ((Get-TreeSnapshot -Root (Join-Path $testRepo 'payload')) -join "`n" -eq ($payloadBeforeSyncPreview -join "`n")) -Message 'sync preview writes nothing'
    $firstPlanHash = Get-PlanHashFromOutput -Output $capturedOutput
    Assert-True -Condition (Invoke-Captured -ScriptPath $syncScript -Arguments @('-Component', 'NewSkill', '-CodexHome', $live)) -Message 'repeated sync preview succeeds'
    $repeatedPlanHash = Get-PlanHashFromOutput -Output $capturedOutput
    Assert-True -Condition ($repeatedPlanHash -eq $firstPlanHash) -Message 'repeated identical preview has stable PlanHash'

    $staleRepoBefore = Get-TreeSnapshot -Root $testRepo
    Write-TestFile -Path (Join-Path $live 'skills\NewSkill\assets\later.txt') -Content 'later'
    Assert-True -Condition (!(Invoke-Captured -ScriptPath $syncScript -Arguments @('-Apply', '-Component', 'NewSkill', '-PlanHash', $firstPlanHash, '-CodexHome', $live))) -Message 'changed live candidate rejects stale PlanHash'
    Assert-True -Condition ($capturedError -match 'PLANHASH mismatch') -Message 'stale PlanHash reports mismatch'
    Assert-True -Condition ((Get-TreeSnapshot -Root $testRepo) -join "`n" -eq ($staleRepoBefore -join "`n")) -Message 'stale PlanHash preserves complete repository'

    Assert-True -Condition (Invoke-Captured -ScriptPath $syncScript -Arguments @('-Component', 'NewSkill', '-CodexHome', $live)) -Message 'sync preview after change succeeds'
    $secondPlanHash = Get-PlanHashFromOutput -Output $capturedOutput
    Assert-True -Condition (Invoke-Captured -ScriptPath $syncScript -Arguments @('-Apply', '-Component', 'NewSkill', '-PlanHash', $secondPlanHash, '-CodexHome', $live)) -Message "sync apply with preview PlanHash succeeds: $capturedError"
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path $testRepo 'payload\skills\NewSkill\assets\good.txt')) -Message 'sync adds safe skill asset'
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path $testRepo 'payload\skills\NewSkill\assets\later.txt')) -Message 'sync adds newly confirmed skill file'
    Assert-True -Condition (Invoke-Captured -ScriptPath $syncScript -Arguments @('-Component', 'agent-new_agent', '-CodexHome', $live)) -Message 'unknown agent sync preview succeeds'
    $agentPlanHash = Get-PlanHashFromOutput -Output $capturedOutput
    Assert-True -Condition (Invoke-Captured -ScriptPath $syncScript -Arguments @('-Apply', '-Component', 'agent-new_agent', '-PlanHash', $agentPlanHash, '-CodexHome', $live)) -Message 'unknown agent sync apply succeeds'
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path $testRepo 'payload\agents\new_agent.toml')) -Message 'sync adds new agent'
    foreach ($blocked in @('auth.toml','credentials.toml','token-store.toml')) {
        Assert-True -Condition (!(Test-Path -LiteralPath (Join-Path $testRepo ('payload\agents\' + $blocked)))) -Message "sync excludes $blocked"
    }
    foreach ($blocked in @('.env.local','secrets.txt','tokens.db','state.sqlite-wal','compiled.pyc','debug.log','state.tmp','run.temp','resource.lock','debug.log.1','state.tmp.part','run.temp-old','resource.lock_old')) {
        Assert-True -Condition (!(Test-Path -LiteralPath (Join-Path $testRepo ('payload\skills\NewSkill\' + $blocked)))) -Message "sync excludes $blocked"
    }
    Assert-True -Condition (!(Test-Path -LiteralPath (Join-Path $testRepo 'payload\skills\NewSkill\__pycache__'))) -Message 'sync excludes __pycache__'
    Assert-True -Condition (!(Test-Path -LiteralPath (Join-Path $testRepo 'payload\skills\.system'))) -Message 'sync excludes .system'
    Assert-True -Condition (!(Test-Path -LiteralPath (Join-Path $testRepo 'payload\skills\plugins'))) -Message 'sync excludes plugins'
    Assert-True -Condition (!(Test-Path -LiteralPath (Join-Path $testRepo 'payload\skills\cache'))) -Message 'sync excludes cache'
    Assert-True -Condition (!(Test-Path -LiteralPath (Join-Path $testRepo 'payload\skills\backup.incomplete-backup-1'))) -Message 'sync excludes incomplete backups'

    $repoExtra = Join-Path $testRepo 'payload\skills\repo-only\keep.txt'
    Write-TestFile -Path $repoExtra -Content 'must remain'
    $liveAgents = Join-Path $live 'AGENTS.md'
    [IO.File]::Delete($liveAgents)
    Assert-True -Condition (Invoke-Captured -ScriptPath $syncScript -Arguments @('-Component', 'architecture-collaboration', '-CodexHome', $live)) -Message 'sync preview handles live deletion without repository deletion'
    Assert-Contains -Output $capturedOutput -Text 'EXCLUDED AGENTS.md (not present; repository content is not deleted)'
    $missingPlanHash = Get-PlanHashFromOutput -Output $capturedOutput
    Assert-True -Condition (Invoke-Captured -ScriptPath $syncScript -Arguments @('-Apply', '-Component', 'architecture-collaboration', '-PlanHash', $missingPlanHash, '-CodexHome', $live)) -Message 'sync apply handles live deletion without repository deletion'
    Assert-True -Condition (Test-Path -LiteralPath (Join-Path $testRepo 'payload\AGENTS.md')) -Message 'live deletion does not delete repository AGENTS'
    Assert-True -Condition (Test-Path -LiteralPath $repoExtra) -Message 'live deletion does not delete repository extras'

    $repoBeforeConflict = Get-TreeSnapshot -Root (Join-Path $testRepo 'payload')
    Write-TestFile -Path (Join-Path $live 'skills\NewSkill\SKILL.md') -Content 'changed after repository admission'
    Assert-True -Condition (!(Invoke-Captured -ScriptPath $syncScript -Arguments @('-Component', 'NewSkill', '-CodexHome', $live))) -Message 'existing repository difference is a conflict'
    Assert-Contains -Output $capturedOutput -Text 'CONFLICT skills\NewSkill\SKILL.md'
    $conflictHash = Get-PlanHashFromOutput -Output $capturedOutput
    Assert-True -Condition (!(Invoke-Captured -ScriptPath $syncScript -Arguments @('-Apply', '-Component', 'NewSkill', '-PlanHash', $conflictHash, '-CodexHome', $live))) -Message 'Apply refuses repository conflict'
    Assert-True -Condition ($capturedError -match 'repository conflict') -Message 'conflict Apply reports stop'
    Assert-True -Condition ((Get-TreeSnapshot -Root (Join-Path $testRepo 'payload')) -join "`n" -eq ($repoBeforeConflict -join "`n")) -Message 'conflict leaves repository content unchanged'

    $syncText = [IO.File]::ReadAllText($syncScript)
    $helperMarker = 'if ([string]::IsNullOrWhiteSpace($CodexHome))'
    $helperEnd = $syncText.IndexOf($helperMarker, [StringComparison]::Ordinal)
    Assert-True -Condition ($helperEnd -gt 0) -Message 'atomic helper definitions are available for direct verification'
    $helperStart = $syncText.IndexOf('function Get-NormalizedPath', [StringComparison]::Ordinal)
    Assert-True -Condition ($helperStart -gt 0 -and $helperStart -lt $helperEnd) -Message 'helper extraction skips entry bootstrap'
    $helperPrefix = $syncText.Substring($helperStart, $helperEnd - $helperStart)
    Invoke-Expression $helperPrefix
    $helperRoot = Join-Path $testRoot 'atomic-helper'
    New-Item -ItemType Directory -Force -Path $helperRoot | Out-Null
    $helperSource = Join-Path $helperRoot 'source.txt'
    $helperDestination = Join-Path $helperRoot 'destination.txt'
    Write-TestFile -Path $helperSource -Content 'atomic source'
    $helperHash = (Get-FileHash -LiteralPath $helperSource -Algorithm SHA256).Hash.ToLowerInvariant()
    $wrongHashSucceeded = $true
    try { New-StagedCopy -Source $helperSource -Destination $helperDestination -ExpectedHash ('0' * 64) | Out-Null } catch { $wrongHashSucceeded = $false }
    Assert-True -Condition (!$wrongHashSucceeded) -Message 'wrong ExpectedHash fails staging'
    Assert-True -Condition (!(Test-Path -LiteralPath $helperDestination)) -Message 'wrong ExpectedHash leaves final target absent'
    Assert-True -Condition (@(Get-ChildItem -LiteralPath $helperRoot -Force -Filter '.codex-collaboration-kit-staging-*').Count -eq 0) -Message 'wrong ExpectedHash cleans staging'
    Write-TestFile -Path $helperDestination -Content 'pre-existing'
    $stagedExisting = New-StagedCopy -Source $helperSource -Destination $helperDestination -ExpectedHash $helperHash
    $publishExistingSucceeded = $true
    try { Publish-StagedCopy -Staged $stagedExisting } catch { $publishExistingSucceeded = $false }
    Assert-True -Condition (!$publishExistingSucceeded) -Message 'publish refuses pre-existing target'
    Assert-True -Condition ([IO.File]::ReadAllText($helperDestination) -eq 'pre-existing') -Message 'pre-existing target is not overwritten'
    if (Test-Path -LiteralPath $stagedExisting.Staging) { [IO.File]::Delete($stagedExisting.Staging) }

    $payloadReparseRepo = Join-Path $testRoot 'payload-reparse-repo'
    Copy-Item -LiteralPath $repoRoot -Destination $payloadReparseRepo -Recurse -Force
    $payloadReparseTarget = Join-Path $testRoot 'payload-reparse-target'
    New-Item -ItemType Directory -Force -Path (Join-Path $payloadReparseTarget 'LinkedSkill') | Out-Null
    Write-TestFile -Path (Join-Path $payloadReparseTarget 'LinkedSkill\SKILL.md') -Content 'reparse source'
    Remove-Item -LiteralPath (Join-Path $payloadReparseRepo 'payload\skills\decision-led-engineering') -Recurse -Force
    New-TestJunction -Link (Join-Path $payloadReparseRepo 'payload\skills\decision-led-engineering') -Target (Join-Path $payloadReparseTarget 'LinkedSkill')
    $payloadReparseHome = Join-Path $testRoot 'payload-reparse-home'
    Assert-True -Condition (!(Invoke-Captured -ScriptPath (Join-Path $payloadReparseRepo 'install.ps1') -Arguments @('-Apply', '-Component', 'architecture-collaboration', '-CodexHome', $payloadReparseHome))) -Message 'install rejects reparse payload source'
    Assert-True -Condition ($capturedError -match 'reparse point') -Message 'install payload reparse rejection is explicit'

    $installRootReparseRepo = Join-Path $testRoot 'install-root-reparse-repo'
    Copy-Item -LiteralPath $repoRoot -Destination $installRootReparseRepo -Recurse -Force
    $installRootReal = Join-Path $testRoot 'install-root-real'
    New-Item -ItemType Directory -Force -Path $installRootReal | Out-Null
    $installRootLink = Join-Path $testRoot 'install-root-link'
    New-TestJunction -Link $installRootLink -Target $installRootReal
    Assert-True -Condition (!(Invoke-Captured -ScriptPath (Join-Path $installRootReparseRepo 'install.ps1') -Arguments @('-Apply', '-Component', 'architecture-collaboration', '-CodexHome', $installRootLink))) -Message 'install rejects reparse CodexHome root'
    Assert-True -Condition ($capturedError -match 'reparse point') -Message 'install CodexHome reparse rejection is explicit'

    $installParentRepo = Join-Path $testRoot 'install-parent-reparse-repo'
    Copy-Item -LiteralPath $repoRoot -Destination $installParentRepo -Recurse -Force
    $installParentHome = Join-Path $testRoot 'install-parent-home'
    New-Item -ItemType Directory -Force -Path $installParentHome | Out-Null
    $installParentReal = Join-Path $testRoot 'install-parent-real'
    New-Item -ItemType Directory -Force -Path (Join-Path $installParentReal 'agents') | Out-Null
    New-TestJunction -Link (Join-Path $installParentHome 'agents') -Target (Join-Path $installParentReal 'agents')
    Assert-True -Condition (!(Invoke-Captured -ScriptPath (Join-Path $installParentRepo 'install.ps1') -Arguments @('-Apply', '-Component', 'architecture-collaboration', '-CodexHome', $installParentHome))) -Message 'install rejects reparse target parent'
    Assert-True -Condition ($capturedError -match 'reparse point') -Message "install target parent reparse rejection is explicit: $capturedError"

    $syncRootRepo = Join-Path $testRoot 'sync-root-reparse-repo'
    Copy-Item -LiteralPath $repoRoot -Destination $syncRootRepo -Recurse -Force
    $syncRootReal = Join-Path $testRoot 'sync-root-real'
    New-Item -ItemType Directory -Force -Path $syncRootReal | Out-Null
    $syncRootLink = Join-Path $testRoot 'sync-root-link'
    New-TestJunction -Link $syncRootLink -Target $syncRootReal
    Assert-True -Condition (!(Invoke-Captured -ScriptPath (Join-Path $syncRootRepo 'sync.ps1') -Arguments @('-CodexHome', $syncRootLink))) -Message 'sync rejects reparse live root'
    Assert-True -Condition ($capturedError -match 'reparse point') -Message 'sync live root reparse rejection is explicit'

    $syncParentRepo = Join-Path $testRoot 'sync-parent-reparse-repo'
    Copy-Item -LiteralPath $repoRoot -Destination $syncParentRepo -Recurse -Force
    $syncParentLive = Join-Path $testRoot 'sync-parent-live'
    $syncParentReal = Join-Path $testRoot 'sync-parent-real'
    New-Item -ItemType Directory -Force -Path (Join-Path $syncParentReal 'skills\NewSkill') | Out-Null
    Write-TestFile -Path (Join-Path $syncParentReal 'skills\NewSkill\SKILL.md') -Content 'reparse parent'
    New-Item -ItemType Directory -Force -Path $syncParentLive | Out-Null
    New-TestJunction -Link (Join-Path $syncParentLive 'skills') -Target (Join-Path $syncParentReal 'skills')
    Assert-True -Condition (!(Invoke-Captured -ScriptPath (Join-Path $syncParentRepo 'sync.ps1') -Arguments @('-CodexHome', $syncParentLive))) -Message 'sync rejects reparse live parent'
    Assert-True -Condition ($capturedError -match 'reparse point') -Message 'sync live parent reparse rejection is explicit'

    $syncSourceRepo = Join-Path $testRoot 'sync-source-reparse-repo'
    Copy-Item -LiteralPath $repoRoot -Destination $syncSourceRepo -Recurse -Force
    $syncSourceLive = Join-Path $testRoot 'sync-source-live'
    $syncSourceReal = Join-Path $testRoot 'sync-source-real'
    New-Item -ItemType Directory -Force -Path (Join-Path $syncSourceReal 'LinkedSkill') | Out-Null
    Write-TestFile -Path (Join-Path $syncSourceReal 'LinkedSkill\SKILL.md') -Content 'reparse source skill'
    New-Item -ItemType Directory -Force -Path (Join-Path $syncSourceLive 'skills') | Out-Null
    New-TestJunction -Link (Join-Path $syncSourceLive 'skills\LinkedSkill') -Target (Join-Path $syncSourceReal 'LinkedSkill')
    Assert-True -Condition (!(Invoke-Captured -ScriptPath (Join-Path $syncSourceRepo 'sync.ps1') -Arguments @('-CodexHome', $syncSourceLive))) -Message 'sync rejects reparse live source skill'
    Assert-True -Condition ($capturedError -match 'reparse point') -Message 'sync live source reparse rejection is explicit'

    $syncPayloadRepo = Join-Path $testRoot 'sync-payload-reparse-repo'
    Copy-Item -LiteralPath $repoRoot -Destination $syncPayloadRepo -Recurse -Force
    $syncPayloadReal = Join-Path $testRoot 'sync-payload-real'
    New-Item -ItemType Directory -Force -Path $syncPayloadReal | Out-Null
    foreach ($payloadEntry in Get-ChildItem -LiteralPath (Join-Path $syncPayloadRepo 'payload') -Force) {
        Copy-Item -LiteralPath $payloadEntry.FullName -Destination $syncPayloadReal -Recurse -Force
    }
    Remove-Item -LiteralPath (Join-Path $syncPayloadRepo 'payload') -Recurse -Force -ErrorAction Stop
    New-TestJunction -Link (Join-Path $syncPayloadRepo 'payload') -Target $syncPayloadReal
    $syncPayloadLive = Join-Path $testRoot 'sync-payload-live'
    New-Item -ItemType Directory -Force -Path $syncPayloadLive | Out-Null
    Assert-True -Condition (!(Invoke-Captured -ScriptPath (Join-Path $syncPayloadRepo 'sync.ps1') -Arguments @('-CodexHome', $syncPayloadLive))) -Message 'sync rejects reparse repository payload root'
    Assert-True -Condition ($capturedError -match 'reparse point') -Message 'sync repository payload reparse rejection is explicit'

    $syncAgentsRepo = Join-Path $testRoot 'sync-agents-reparse-repo'
    Copy-Item -LiteralPath $repoRoot -Destination $syncAgentsRepo -Recurse -Force
    $syncAgentsReal = Join-Path $testRoot 'sync-agents-real'
    New-Item -ItemType Directory -Force -Path $syncAgentsReal | Out-Null
    foreach ($agentEntry in Get-ChildItem -LiteralPath (Join-Path $syncAgentsRepo 'payload\agents') -Force) {
        Copy-Item -LiteralPath $agentEntry.FullName -Destination $syncAgentsReal -Recurse -Force
    }
    Remove-Item -LiteralPath (Join-Path $syncAgentsRepo 'payload\agents') -Recurse -Force -ErrorAction Stop
    New-TestJunction -Link (Join-Path $syncAgentsRepo 'payload\agents') -Target $syncAgentsReal
    $syncAgentsLive = Join-Path $testRoot 'sync-agents-live'
    New-Item -ItemType Directory -Force -Path (Join-Path $syncAgentsLive 'agents') | Out-Null
    Write-TestFile -Path (Join-Path $syncAgentsLive 'agents\new_agent.toml') -Content 'new agent'
    Assert-True -Condition (!(Invoke-Captured -ScriptPath (Join-Path $syncAgentsRepo 'sync.ps1') -Arguments @('-CodexHome', $syncAgentsLive))) -Message 'sync rejects reparse repository agents parent'
    Assert-True -Condition ($capturedError -match 'reparse point') -Message 'sync repository agents reparse rejection is explicit'

    Write-Output ("PASS: {0} assertions" -f $passed)
} finally {
    foreach ($junction in @($junctions.ToArray() | Sort-Object Length -Descending)) {
        if (Test-Path -LiteralPath $junction) {
            $junctionFull = [IO.Path]::GetFullPath($junction)
            $testRootFull = [IO.Path]::GetFullPath($testRoot).TrimEnd('\') + '\'
            if (!$junctionFull.StartsWith($testRootFull, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Refusing cleanup outside test root: $junctionFull"
            }
            $junctionItem = Get-Item -LiteralPath $junctionFull -Force
            if (![bool]($junctionItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "Refusing cleanup of non-reparse path: $junctionFull"
            }
            $junctionItem.Delete()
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
