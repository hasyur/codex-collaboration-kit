# 看板命令

下例 `SCRIPT` 表示技能旁 `scripts/personal_board.py` 的绝对路径。全局参数 `--data-dir` 必须放在子命令前；平常不指定，跨项目共享默认数据库。

```text
python SCRIPT start --open
python SCRIPT status
python SCRIPT stop
python SCRIPT create --project 项目名 --project-path 项目绝对路径 --title 标题 --description 已确认范围
python SCRIPT list
python SCRIPT list --project 项目名
python SCRIPT show 任务ID
python SCRIPT update 任务ID --actor engineering --status implementing --note 开始实现代表页
python SCRIPT update 任务ID --actor engineering --status blocked --blocker 具体阻碍 --note 等待设计决策
python SCRIPT update 任务ID --actor engineering --preview-url http://127.0.0.1:3000 --note 代表页可预览
python SCRIPT evidence 任务ID --actor engineering --kind screenshot --title 代表页桌面截图 --file 截图绝对路径
python SCRIPT evidence 任务ID --actor engineering --kind test --title 真实测试输出 --file 测试日志绝对路径
python SCRIPT verify 任务ID --result pass --evidence 当前版本测试证据ID --summary 测试范围和实际结果
python SCRIPT review 任务ID approve --actor main --note 实际运行及截图复核后的意见
python SCRIPT review 任务ID reject --actor main --note 需要修正的具体问题
```

命令执行核验：`verify 任务ID --command-json '["python","test.py"]' --cwd 项目目录 --summary 实际检查范围`。`command-json` 是非空字符串数组，不经过 shell。自动保存退出码与输出；退出码 0 对应通过，其他退出码及超时对应失败。命令超时默认 300 秒，可用 `--timeout` 调整。用外部工具得到测试结果时，登记真实输出后关联证据。

文件证据支持 PNG/JPG/WebP/GIF 和 TXT/MD/LOG/JSON，单文件最多 12 MB；复制入数据目录后原文件移动不影响查看。不接受 HTML/SVG 或任意路径 HTTP 请求。链接证据用 `--url http(s)://...`。所有输出为 JSON，成功退出 0；核验失败退出 1，参数/服务/关卡错误退出 2。

`update` 不能直接设置 `accepted` 或 `awaiting_review`。改变标题、描述、预览入口或进入新一轮实现/返工会使旧测试失效；请在最终测试前登记交付入口。单纯用 `--note` 更新进度不清除测试。验收退回会进入新版本；重新实现后补充新证据。

调研核验可先用 evidence --kind test --title 来源核对 --url https://example.org/source --text 实际核对范围与判断，随后 verify --result pass|fail --evidence 对应ID --summary 结论。test为兼容类型，不表示必须运行代码测试。项目自动活动不需要create；仅具体目标需要明确登记。
