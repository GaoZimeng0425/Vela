# I7 Session 听写编排 + M1 集成验收

Type: implement
Status: resolved
Blocked by: I1, I2, I3, I4, I5, I6

## 任务

spec §3.2 听写数据流 + §5 M1 验收。建 `Sources/Session/` 并完成 AppShell 真组装(替换全部占位实现):

- `DictationFlow`:dictateDown → AudioIn.start + Transcriber.begin → partial 经 TextInjector 增量上屏(captureTarget 锚定 + 增量 diff)→ dictateUp → endAndFinalize → `replaceSinceCapture` 终稿替换 → 浮窗 5s 淡出。异常(ASR 失败/注入 failed)→ phase .error + 菜单可见。
- AppShell 接 Permissions:启动时缺关键权限 → 菜单红点 + 点击直达设置;齐备绿灯。
- selftest:`--selftest m1` 一键跑(各模块自检汇总打印)。

## 验收(HITL 清单,人在真机逐条打勾)

1. 三键真机:fn / ⌃⌥ 按住说话配对、⌘⌥Space 免提切换;
2. 备忘录、Safari 地址栏、微信:混合基准句子实时上屏 + 松手终稿替换;首字 ≤300ms、终稿 ≤1s(体感);
3. ASR 真人 30 句词表(日常+技术词)记录错字率;
4. 注入广覆盖矩阵(spec §4.5 HITL 栏);
5. 30 分钟连续按住/松开无泄漏;权限缺项引导一次走通。

## 参考

spec §3.2/§5 M1;全部前序工单的验收输出。
