# 竞品参考(2026-10 调研)

**语音+桌面代理(最直接同类)**

| 产品 | 路线 | 借鉴点 |
|---|---|---|
| [Fazm](https://fazm.ai/macos-ai-agent) | AX+DOM+语音 | 文件知识图谱、定时任务、模型 failover、技能同步 |
| [mrmr](https://getmrmr.com/blog/ai-agent-for-mac) | API 集成+语音 | Fn/Fn+Shift 双模式、语音跑脚本、后台子代理、读免确认写必确认、提示注入防护、追问不瞎猜 |
| [Wispr Flow](https://wisprflow.ai/features) | 听写 | 润色层、Backtrack、个人词典、句中语种切换、字数统计 |
| [Aqua Voice](https://aquavoice.com/blog/introducing-edit-mode) | 听写+编辑 | **Edit Mode**、上下文感知落位 |

**computer-use 代理(操作电脑主战场)**

| 产品 | 路线 | 借鉴点 |
|---|---|---|
| [Claude Cowork](https://platform.claude.com/docs/en/agents-and-tools/tool-use/computer-use-tool) | **API 优先、屏幕兜底** | 与我们的门控/工具分级同构,验证 ADR 方向 |
| [UI-TARS Desktop](https://github.com/bytedance/ui-tars-desktop)(39.3k★) | 视觉 GUI,可离线 | 离线自足卖点 → 我们的本地 LLM 开关 |
| [Agent S3](https://www.simular.ai/alternatives/computer-use-agents) | 视觉+反思 | **GUI 走不通回落 Python/Bash** = run_script |
| [AutoClaw/AutoGLM](https://www.zhipuai.cn/v1/autoglm) | 桌面+手机 | 技能系统(50+ skills) |
| [OpenAdapt](https://www.turingpost.com/p/computer-use-ai-agents) | 录制→回放 | 演示固化为确定性流程 |
| [CUA(trycua)](https://www.turingpost.com/p/computer-use-ai-agents) | 云沙箱 VM | 高危任务沙箱预演 |

**判别式模型新赛道**

| 模型 | 说明 |
|---|---|
| [Jev](https://typesafe.ai/blog/introducing-system-one-models-and-jev)(TypeSafe AI,2026-09) | System One 判别式,Choice/Score/Box 类型输出,200× 快 400× 便宜;[1.14 加图像+Box](https://www.marktechpost.com/2026/10/14/typesafe-ai-jev-1-14-images-box-long-context) |
| [Liquid AI d1](https://www.marktechpost.com/2026/10/14/typesafe-ai-jev-1-14-images-box-long-context)(2026-10) | 首个对标 Jev 的带视觉判别模型 |

**我们的定位**:语音入口 × 本地优先(ASR/注入已本地,LLM 可切本地)× AX+截图混合操控真机——巨头(纯视觉/云端)与听写工具(无操控)都没占住的缝。
