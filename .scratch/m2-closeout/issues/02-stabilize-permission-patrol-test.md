# 02: 权限巡检测试稳定化

**What to build:** 权限巡检的生命周期测试改为「等条件成立(带超时)」,不再靠固定睡眠;全量测试在并发负载下不再偶发失败。

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

- [ ] 测试断言的语义不变:巡检至少跑过一轮,停止后安全
- [ ] 不再依赖固定睡眠
- [ ] 全量测试连跑 5 轮无失败
