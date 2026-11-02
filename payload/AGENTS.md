
项目所有改动需要提交到git仓库。
复杂编程项目，推进需要参考Led工作流，主线程需要根据自己的模型选择对应工作流(GPT5.6系列对应led，GPT6.1/GPT6对应ed v2)。

用户自定义技能和配套角色的唯一维护入口是 C:/Users/27029/Documents/Codex/codex-collaboration-kit，源码分别位于 payload/skills 和 payload/agents；修改先在总库完成并提交，再按组件安装到运行目录。
.codex/skills 和 .codex/agents 保留运行文件，不直接维护或初始化单技能 Git 仓库；发现运行副本与总库冲突时先报告差异，不自动覆盖任一方。
第三方或上游提供的技能（例如 Remotion）、插件缓存、系统技能及其他项目提供的技能链接继续由其原始来源管理，不纳入自定义技能总库，不因本规则迁移或修改其所属项目。
