# 技能与角色的统一维护入口

本仓库仅维护用户自定义技能及其配套角色，是这些内容的唯一日常维护入口。技能源码位于 `payload/skills`，角色源码位于 `payload/agents`，组件归属由 `components.json` 定义。自定义插件型技能源码位于 `workflow-packages`，同样只在本仓库维护；插件缓存保留运行用途。

- 仅在本仓库修改源码、审查差异和提交；不在运行目录建立单技能 Git 仓库。统一仓库不扩大单次任务范围。
- 安装目录 `C:/Users/27029/.codex/skills` 和 `C:/Users/27029/.codex/agents` 保留运行文件。已确认修改完成后，用 `install.ps1 -Component <组件名> -CodexHome C:/Users/27029/.codex` 先预览，再按已有权限用 `-Apply` 安装；每次只处理本轮组件。
- `sync.ps1` 保留作显式迁移或恢复工具，不是日常维护入口；运行副本与源码有差异时先核对来源，不自动反向覆盖。
- 第三方技能（例如 Remotion）、插件缓存、系统技能及其他项目提供的技能链接由各自来源维护。经用户接管的 `grill` 和 `architect` 本地派生版按本仓库的自定义技能维护。上游来源和比对基线见 [Nagi 技能的本地维护](README.md#nagi-技能的本地维护)。
- 独立 LED 仓库历史及旧工作树归档至 `C:/Users/27029/Documents/Codex/2026-11-03/wo/outputs/skill-history-archive-2026-11-03`，归档不是新的维护入口。
- 项目所有改动提交 Git；push、部署及修改其他项目仍按各自授权。不要为了归并而改变技能正文中的已确认产品或工程规则。
