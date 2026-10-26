# 自定义 Codex 工作流

此私有仓库保存当前本地自定义工作流的源文件。最近一次手动同步：2026-10-27；共 7 套工作流、58 个源文件，另有本仓库的组件清单、安装工具与测试。

| 工作流 | 路径 | 同步内容 |
| --- | --- | --- |
| LED：决策驱动工程协作 | `payload/skills/decision-led-engineering/` | 技能正文，`payload/agents/codesign_*.toml` 三个角色 |
| LED v2：决策驱动工程协作 | `payload/skills/decision-led-engineering-v2/` | 技能正文、四份参考文档、UI 元数据，`payload/agents/led_v2_*.toml` 三个角色 |
| 视觉设计工作流 | `payload/skills/visual-design-workflow/` | 技能正文、UI 元数据 |
| 跨领域技术顾问 | `payload/skills/technical-advisor/` | 技能正文、咨询记录模板、UI 元数据；从本地链接的实际目录读取 |
| Hatch Pet | `payload/skills/hatch-pet/` | 技能正文、许可、参考文档、制作与验证脚本、UI 元数据 |
| Personal Board 1.0.0 | `workflow-packages/personal-board/` | 技能、看板页面与脚本、Hooks、插件及 marketplace 清单、安装器、测试与说明 |
| Video Story Studio 1.3.0 | `workflow-packages/video-story-studio/` | 技能、插件及 marketplace 清单、安装器、测试、说明、`agents/design_engineer.toml` 工程角色 |

`payload/AGENTS.md` 同步本地全局协作约定。`sync-manifest.json` 记录逐文件路径、所属工作流、字节数及 SHA-256，便于核对与恢复。

## 恢复独立技能

本仓库原有安装器以组件为单位操作，默认只预览。可用组件为 `architecture-collaboration`（LED 与全局约定）、`hatch-pet`、`decision-led-engineering-v2`、`visual-design-workflow`、`technical-advisor`。

```powershell
.\install.ps1 -Component decision-led-engineering-v2 -CodexHome "$env:USERPROFILE\.codex"
.\install.ps1 -Apply -Component decision-led-engineering-v2 -CodexHome "$env:USERPROFILE\.codex"
```

根据需要逐个选择组件。Hatch Pet 依赖目标环境已有的系统 `imagegen` 技能，本仓库不复制系统技能。技术顾问在原机器通过 `.agents/skills` 的目录链接提供；这里保存实际文件，安装器会将其恢复到 `.codex/skills/technical-advisor`，不会重建原机器的链接。

角色 TOML 随源文件保存。目标环境还需按其已有 Codex 配置注册需要的角色；账户配置与完整 `config.toml` 不在本仓库中。

## 恢复插件工作流

两个插件保留各自独立的安装器，不经过根目录的 PowerShell 安装器。先进入对应目录，再按该包 README 操作：

```powershell
Set-Location workflow-packages/personal-board
python install.py --plan
# 需要安装时执行：python install.py --install
```

Video Story Studio 位于 `workflow-packages/video-story-studio`，同样先执行 `python install.py --plan`。其工程角色另存于该包 `agents/design_engineer.toml`；插件安装器不会自动覆盖或注册全局角色。

## 同步范围

本次保存当前有效源文件，未收录历史不完整备份、Git 内部目录、Python 字节码、安装回执、官方插件、系统技能、账户凭据、会话、日志、看板数据库与作品素材。Personal Board 的代码与 Hooks 已同步，个人看板中的任务和活动数据未上传。

这是一次手动快照；原有 `sync.ps1` 只处理独立组件，不采集两个插件包，也不会自动定时上传。后续更新应重新核对本地文件与 `sync-manifest.json` 后提交。
