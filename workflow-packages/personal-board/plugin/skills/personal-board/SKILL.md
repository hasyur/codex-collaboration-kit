---
name: personal-board
description: 打开、查看或管理个人跨项目本地看板，登记明确目标、核验与交付结论。仅在用户需要看板或明确记录结论时使用；普通设计、开发、调研任务无需额外加载，后台Hooks独立记录活动。
---

Personal Board自动记录各聊天工作目录的执行元数据，独立展示显式任务结论。技能不规定项目方法、模型或分工。

脚本为本技能旁的 [scripts/personal_board.py](scripts/personal_board.py)，使用绝对路径运行。`start --open`启动/复用后立即给用户返回的URL，`status`查看，`stop`停止并保留数据。默认沿用已有`Documents/Codex/design-studio-data`；没有旧数据库时使用`personal-board-data`。显式`--data-dir`放在子命令前；Hooks使用`PERSONAL_BOARD_DATA_DIR`（兼容旧`DESIGN_STUDIO_DATA_DIR`）。

无需首次登记，受信任Hooks收到事件后，各工作目录自动出现。首次使用由用户在`/hooks`信任新插件；不能代为信任。只记录执行元数据，不读聊天正文、命令、代码、原始工具输出或历史rollout，不调用模型或要求定时上报。事件可能乱序/遗漏，Hosted WebSearch不属于本地工具Hooks覆盖。工具、子智能体、回合结束不等于目标完成或核验通过。

需要具体目标时才`create --project <显示别名> --project-path <实际项目根> --title <明确目标> --description <范围>`；已有任务沿用ID。目录路径是项目身份，相同显示名的不同目录互不混合，同目录多个任务共用活动。不从活动猜任务标题、阶段或百分比。

需要明确结论时读取 [references/commands.md](references/commands.md)。用`evidence`登记真实资料检查、测试或其他核验文本/文件，再用`verify <ID> --result pass|fail --evidence <ID> --summary <范围和结果>`关联当前版本；`self-test`为兼容别名。调研可提交核对的一手来源、URL和判断范围，无需编造代码测试。`test`是保留的核验证据类型，名称不限定代码测试。运行真实命令可用`--command-json`，结果按启动版本绑定，旧输出不用于新版本。

`review <ID> approve|reject --actor main --note <实际复核意见>`显式记录复核；main是声明复核方，不绑定任何模型，也不提供身份认证。新实现/修订清除旧通过结论；活动永不改变这些状态。Design Studio的设计方向、自测与主线程验收约束仍遵循其设计技能。
