# 自定义 Codex 工作流

本仓库是用户自定义技能及配套角色的唯一日常维护入口。先在这里修改、验证并提交，再按组件安装到运行目录；运行副本不另建 Git 仓库。第三方技能（例如 Remotion）、系统技能和官方插件由各自来源维护。用户已接管的本地派生版按本库的自定义技能维护。

本次整理日期：2026-11-03。保留远程已有的七套自定义工作流；LED 与 LED v2 使用本次已确认的精确修改、方案确认和越界停机规则。

| 工作流 | 维护路径 |
| --- | --- |
| LED | `payload/skills/decision-led-engineering/`，角色为 `payload/agents/codesign_*.toml` |
| LED v2 | `payload/skills/decision-led-engineering-v2/`，角色为 `payload/agents/led_v2_*.toml` |
| LED v2.1 | `payload/skills/decision-led-engineering-v2-1/`，配套实施、产品验收和代码审查角色 |
| 取证 | `payload/skills/gather-evidence/`，角色为 `payload/agents/evidence_collector.toml` |
| 视觉设计工作流 | `payload/skills/visual-design-workflow/` |
| 跨领域技术顾问 | `payload/skills/technical-advisor/` |
| Grill | `payload/skills/grill/` |
| Architect | `payload/skills/architect/` |
| Hatch Pet | `payload/skills/hatch-pet/` |
| 本地 Worktree 预览交付 | `payload/skills/local-worktree-preview/` |
| Personal Board | `workflow-packages/personal-board/` |
| Video Story Studio | `workflow-packages/video-story-studio/` |

`payload/AGENTS.md` 保存全局维护约定。`sync-manifest.json` 记录这次提交中 58 个工作流源文件的字节数与 SHA-256，用于核对归档和恢复；它不执行自动同步。

## 安装独立组件

PowerShell 安装器默认只预览，组件名见 `components.json`。

```powershell
.\install.ps1 -Component architecture-collaboration-v2 -CodexHome "$env:USERPROFILE\.codex"
.\install.ps1 -Apply -Component architecture-collaboration-v2 -CodexHome "$env:USERPROFILE\.codex"
```

`grill`、`architect` 和 `architecture-collaboration-v2-1` 可分别安装。主线程可直接使用 `$grill` 或 `$architect` 讨论设计，选用 `$decision-led-engineering-v2-1` 时可直接接续对话、已有设计文档或前两个技能的结论。LED v2 的入口是 `$decision-led-engineering-v2`。

`gather-evidence` 独立安装，包含 `$gather-evidence` 技能和 `evidence_collector` 角色。启用技能后默认先派取证者。LED v2.1 调查跨文件或运行证据时默认使用该技能，`architecture-collaboration-v2-1` 安装实施、产品验收与代码审查角色。

从含旧取证角色的 v2.1 升级时，先安装 `gather-evidence`，再更新 v2.1。确认运行目录中的 `agents/led_v21_evidence.toml` 与旧版 kit 一致后可移除该旧副本。

Hatch Pet 依赖目标环境已有的系统 `imagegen` 技能。其他组件的角色文件随组件保存，目标环境按已有配置注册所需角色。本库不包含账户配置与完整 `config.toml`。

技术顾问保留远程已有的恢复副本；本次不修改外部项目及现有目录链接。需要恢复时，安装器将其安装到 `.codex/skills/technical-advisor`，不会重建外部项目链接。

## Nagi 技能的本地维护

`grill` 和 `architect` 以 [nagi-studio/skills 的 b7bb3ee](https://github.com/nagi-studio/skills/tree/b7bb3ee09f502ffd68cee984b8344b2af3b616e6) 为首次接管基线。上游目录分别是 `skills/pondering/grill` 和 `skills/rookie/architect`。许可证随各自组件安装。

Nagi 有更新时，先比较上游新版本与上次记录的上游版本，再对照本库的改动决定取舍。在本库提交选定的改动并记录取用的上游提交，然后按对应组件安装。

## 安装自定义插件

两个自定义插件在本库维护源码，使用各自的安装器；插件缓存保留运行用途。

```powershell
Set-Location workflow-packages/personal-board
python install.py --plan
# 需要安装时执行：python install.py --install
```

Video Story Studio 位于 `workflow-packages/video-story-studio`，同样先执行 `python install.py --plan`。工程角色位于该包 `agents/design_engineer.toml`；安装器不会覆盖或注册全局角色。具体行为见各包说明。

## 历史与边界

日常 Git 远程使用 `hasyur/codex-collaboration-kit`。独立仓库与旧 Design Studio 的完整历史另行归档，不将旧入口重新加入当前工作流。

本机归档位于 `C:/Users/27029/Documents/Codex/2026-11-03/wo/outputs/skill-history-archive-2026-11-03`，其中 `github/` 保存独立 GitHub 仓库的镜像、已验证 bundle 和元数据。本库不上传个人看板数据库、作品素材、凭据、会话、日志、安装回执或历史不完整备份。

`sync.ps1` 仅保留作显式迁移或恢复工具，不作为日常维护入口。运行副本与源码出现冲突时先核对差异，不自动反向覆盖。
