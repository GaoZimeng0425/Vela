# 02: 权限巡检测试稳定化

**What to build:** 权限巡检的生命周期测试改为「等条件成立(带超时)」,不再靠固定睡眠;全量测试在并发负载下不再偶发失败。

**Blocked by:** None (can start immediately)

**Status:** resolved

- [x] 语义不变(等条件成立后仍断言 latest 非空 + stopPatrol 安全)
- [x] 固定 50ms 睡眠改为轮询条件等待(5ms 步进,2s 超时)
- [x] 全量测试连跑 5 轮无失败(335 tests × 5)

2026-10-21 实现:`patrolLifecycleIsSafe` 改条件等待(带 2s 超时的轮询),不再赌调度时序;断言语义不变。
