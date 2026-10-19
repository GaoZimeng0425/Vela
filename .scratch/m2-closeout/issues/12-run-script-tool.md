# 12: run_script 工具

**What to build:** Agent 可以用 run_script 在用户的 shell 里执行命令并读回输出。每条命令执行前状态浮窗显示完整命令、等用户放行,同一条命令本会话放行一次后不再问;超时终止;打断 Agent 时终止正在跑的脚本;输出只回读尾部。

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

- [ ] 进程执行藏在新的 ScriptRunning 协议后(照 ShortcutsRunning 的模式)
- [ ] 工作目录为用户主目录;stdout/stderr 合并;回喂尾部 ≤2K 字符 + 退出码
- [ ] 超时默认 30s、上限 120s,超时终止并以失败结果回喂
- [ ] 工具可打断:会话取消时终止子进程
- [ ] 门控规则:每条命令都要放行,放行记忆按命令文本区分;放行面板显示完整命令
- [ ] 工具与门控单测(假 ScriptRunning):截断、超时、退出码、打断终止、同命令记忆 / 换命令重问
- [ ] ADR-0011 工具清单更新为 7 个动作工具 + look
- [ ] 全量测试连跑 3 轮全绿
