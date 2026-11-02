# Personal Board

设计、开发、调研等项目共用的个人本地看板。后台Hooks记录执行元数据；需要具体目标、核验或交付结论时再显式登记。无需模型定时汇报、API key或云端服务。

双击`start-board.cmd`，或运行`python plugin/skills/personal-board/scripts/personal_board.py start --open`。默认网址端口43821；用`status`查看、`stop`或双击`stop-board.cmd`停止。服务后台隐藏、HTTP只读，仅本机访问。Python 3.11+ stdlib即可。

安装：`python install.py --plan`查看目标，`python install.py --install`通过Codex CLI安装personal-board@personal-board-personal，不改主模型、agents、其他Hooks或信任。**首次使用需用户在 /hooks 信任Personal Board Hooks**；安装不代为信任。未受信任的真实自动触发须在你的会话中核验；事件回放/CLI解析测试不等于真实触发。

已安装Design Studio的电脑继续使用`Documents/Codex/design-studio-data`，任务ID、证据和活动均不搬移；这个目录名只是历史名称。没有旧数据库的新安装使用`personal-board-data`。自定义目录用CLI `--data-dir`，Codex启动环境设`PERSONAL_BOARD_DATA_DIR`为同一路径（兼容旧DESIGN_STUDIO_DATA_DIR）。升级前先用旧服务stop，再start，防止复用旧Design Studio界面。

所有有效聊天工作目录收到事件后自动出现，按规范化路径区分；同名不同目录各自独立。已有明确项目根保持对子目录的兼容；同目录多个目标共用活动。显示名可来自明确task.project别名，活动不猜目标标题、阶段或完成百分比。任务区空态表示尚未登记具体目标，而非工作停止。

只存会话/目录、事件/工具名、接收时间、提供的模型/子智能体标识和可靠退出码；不保存正文、命令、代码、tool_input、原始tool_response或历史rollout。回合结束、退出码0、子智能体结束都不等于核验/交付通过。异步事件可能乱序/取消，Hosted WebSearch未覆盖；有少量本地进程和SQLite IO开销，不能视为完整日志。

Design Studio 1.2保留设计协作和旧CLI薄代理，显式空Hooks配置，Personal Board为唯一新采集提供者。旧活跃聊天可能仍持有1.1缓存Hooks；有稳定事件标识时SQLite唯一键去重，缺少标识的旧事件无法保证完全去重。重开旧聊天可结束旧provider并存。安装不修改旧缓存或旧信任记录。

用`$personal-board`查看/管理看板，普通任务不用加载该技能。资料核对可提交实际一手来源与检查范围作为test兼容核验证据，然后verify；无需伪造代码测试。Design Studio继续保留设计特定真实自测/验收要求。更详细命令在技能references/commands.md。

卸载：`python install.py --uninstall`，保留数据、source、agents和其他Hooks；看板单独stop。卸载Personal Board后Design Studio看板代理需重新安装它才能运行。
