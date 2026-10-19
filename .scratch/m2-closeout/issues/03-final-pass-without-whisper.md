# 03: 终稿去 whisper 化

**What to build:** 松手后的听写终稿就是系统识别在会话结束时 finalize 出的定稿,状态如实:只有识别引擎出错、回落到未定稿文本时才标「降级」。终稿第二段改成中立命名的可替换适配器,第一版装直通实现,给以后的方案(whisper、NemoNoise、云端)留位。

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

- [ ] 第二段适配器去掉 whisper 命名,协议形状不变(整段录音 + 实时末值 → 终稿)
- [ ] 默认装配直通实现:终稿 = 系统定稿,不标降级
- [ ] 识别引擎 finalize 出错时如实标降级
- [ ] 空录音仍短路为空终稿
- [ ] `--selftest` 不再报「whisper 未接入 / 降级」
- [ ] ADR-0005 修订:第一版只用 macOS 自带识别,第二段适配器留位
- [ ] 混合转写单测覆盖以上语义
- [ ] 全量测试连跑 3 轮全绿
