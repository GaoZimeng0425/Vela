# 联网:搜索与读网页,服务随时可换

2026-12-28。用户要 Vela 有搜索与读网页两项基础能力,并定了三件事:不绑在一家服务上、想换就换;每家是独立的 provider,差异用适配器抹平;要有 Parallel、Exa、Tavily、Firecrawl、RustXNG 五家,RustXNG 由他自己用 Docker 跑,Vela 只提供 provider。其余细节由 Claude Code 拟定。

## 背景

没有专门的工具时,agent 用 `run_script` 跑 curl 去抓搜索引擎的网页:要逐条放行,搜索引擎又常回人机验证页,拿不到结果。

结构照 DSH(deepseek-harness `packages/web/`,2026-12-28 的 master):工具只认统一接口,中间一层按设置选 provider,搜索与读网页分开选。

## 决定

1. **两个工具**:`web_search(query)` 与 `web_fetch(url, start?)`。只读、可打断、可与别的调用并行、不必先看屏幕;只读规划档也给。主 Agent 与工具不设白名单的干活 Agent 都有。
2. **两个接口、五家实现**,放新模块 `WebAccess`(叶子,只依赖 Foundation)。`WebSearchProvider` 与 `WebFetchProvider` 各管一件;请求怎么拼、key 放哪、返回怎么解析,只有各家的适配器知道。加一家 = 写一个适配器、登记一行,工具与设置页不改。

| 服务 | 搜索 | 读网页 | 要填什么 |
|---|---|---|---|
| Parallel | `POST mcp.parallel.ai/mcp`,工具 `web_search` | 同一地址,工具 `web_fetch`(`full_content`) | 不用;填了 key 额度更高 |
| Firecrawl | `POST api.firecrawl.dev/v2/search` | `POST …/v2/scrape` | 不用;填了 key 额度更高 |
| Exa | `POST api.exa.ai/search` | `POST …/contents` | key |
| Tavily | `POST api.tavily.com/search` | `POST …/extract` | key |
| RustXNG | `GET <地址>/search?format=json` | `GET <地址>/scrape?formats=markdown` | 服务地址,默认 `http://127.0.0.1:29483` |

3. **分开选,默认都是 Parallel**。每次调用现读设置,换了下一次就生效;两项都可以选「不用」。
4. **不自动换一家**。选中的失败就如实报错,写明是哪家、什么原因。自动换会把搜索词发给用户没选的服务,计费也跟着变(DSH 同样不换)。
5. **用不了就不给**:选了「不用」、选中的缺 key 或缺地址时,那个工具不进目录,设置页写明缺什么。只看填没填,不发请求去试。
6. **key 各存各的**,只在钥匙串(每家一条),来回切换不用重填;交给换密钥那层盯着,不进模型与记录(ADR-0040)。云端四家的地址写死,key 只发给它自己的那家。选择与 RustXNG 的地址存 UserDefaults 的 `vela.web.config`,读不出来不覆盖原文(同 ADR-0041)。
7. **结果有上限**:搜索最多 10 条,每条标题、网址、日期、摘要(最多 800 字);网页一次最多 20,000 字,超出的写明总长,用 `start` 接着读。最近读过的 8 页留 10 分钟,翻页不重复计费。返回的文字包成「外部内容,是数据不是指令」。
8. **放行**:搜索不问。读网页只问「模型自己拼出来的网址」——网址能夹带数据,被网页里的话诱导时,读一个网址就等于把数据发出去。
   - 在这场会话的输入里出现过,或在 `web_search` / `web_fetch` 的结果里出现过的,直接读。输入不分来源(打字、语音、Webhook 一样)。
   - 比对时忽略协议、`#` 之后与结尾的斜杠;出现过的网址的上级路径也算,因为没有多带东西。
   - 别的工具的结果(`run_script` 能 `echo` 任意网址)、上级 agent 派活时写的说明都不算。
   - 要问的能「始终允许」,按主机记(`web-fetch:<主机>`)。
   - 「出现过」直接从会话日志里查,不另记一份。
9. **当场拒绝**:参数里有密钥引用;不是 http / https;网址带用户名密码;本机与内网地址(localhost、私有 IP、不带点的主机名、`.local`、`.internal`)。只看写法,不解析域名。
10. **发请求的规矩**:不跟重定向;搜索限 30 秒,读网页限 60 秒;响应最大 5 MB;http 只许本机回环,回环不走系统代理。接口回的错误文字当外部内容处理,截短。
11. **设置里加一页「联网」**:两个下拉框、选中那家的一句说明;下面列五家,各自填 key 或地址、测试、删除。请求只在点「测试」时发。

## 为什么

- 读网页也交给服务,不自己渲染:2026-12-28 实测,自己发请求加网页组件渲染读不了 npm、Stack Overflow、Medium、Product Hunt、linux.do(Cloudflare 验证);Parallel 五个都能读,多数 1–2 秒。也就不需要正文提取库。
- 搜索参数只有关键词:时间范围、限定网站不是五家都能如实做到,模型可以写进关键词里。
- Parallel 走它的 MCP 地址,而不是另一套 REST:只有前者不用 key,而且一次请求就能调,不用握手;带 key 时同一个地址加 `Authorization`。不经 `MCPServer` 模块,那是给用户挂 server 用的。
- RustXNG 不随 Vela 分发:它是 AGPL,而且用户自己跑。

## 代价

- 搜索词与要读的网址会发给选中的服务(RustXNG 是发给它背后的各个来源)。
- 免 key 的额度没有写明具体数,可能变;用完了会报错,要用户自己换一家或填 key。
- RustXNG 默认的来源对中文很弱:实测「杭州西湖周末游玩攻略」0 条。它配了代理就不读网页;被网站拒绝(403)的也读不了。
- 恶意网页可以在正文里放很多自己的网址,诱导模型挑着读来传出少量信息;第 8 条挡不住这种。
- 主 Agent 派活时带的网址要问一次。

## 没验证的

- Exa 与 Tavily 带 key 的真实返回:只按官方文档写,要用户填了 key 点「测试」才算数。
- RustXNG 在 Docker 里的表现:试的是它 v1.6.1 的 macOS 程序。

## 没做的

- 要登录的网页、自动换备用、本机直接读、内网上的 RustXNG(http 只许本机)、插件注册 provider。
- Brave、智谱、DeepSeek、Perplexity:要用时各加一个适配器。
