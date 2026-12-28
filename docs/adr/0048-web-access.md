# 联网:搜索与读网页,服务随时可换

2026-12-28。用户要 Vela 有搜索与读网页两项基础能力:不绑在一家服务上、想换就换;每家是独立的 provider,差异用适配器抹平;要有 Parallel、Exa、Tavily、Firecrawl、RustXNG 五家,RustXNG 由他自己用 Docker 跑,Vela 只提供 provider。

同一天先做了一版 2145 行的,带一整套网址检查与放行规则,用户嫌重(「我就让你加个 Provider, 一个 tool, 对接一个 url+token 组合的 web 请求」「这跟安全有个屁关系」),当天重写成现在这版。

## 决定

1. **两个工具**:`web_search(query)` 与 `web_fetch(url, start?)`,只读,不问,只读规划档也给。网页一次最多 20,000 字,更长的用 `start` 接着读。
2. **一个接口、五家适配器**,在模块 `WebAccess`(只依赖 Foundation)。加一家 = 写一个适配器,在 `WebService` 里添一项。

| 服务 | 搜索 | 读网页 | 要填什么 |
|---|---|---|---|
| Parallel | `POST mcp.parallel.ai/mcp`,工具 `web_search` | 同一地址,工具 `web_fetch` | 不用;填了 key 额度更高 |
| Firecrawl | `POST api.firecrawl.dev/v2/search` | `POST …/v2/scrape` | 不用;填了 key 额度更高 |
| Exa | `POST api.exa.ai/search` | `POST …/contents` | key |
| Tavily | `POST api.tavily.com/search` | `POST …/extract` | key |
| RustXNG | `GET <地址>/search` | `GET <地址>/scrape` | 服务地址,默认 `http://127.0.0.1:29483` |

3. **搜索与读网页分开选,默认都是 Parallel**。每次调用现读设置,换了下一次就生效。
4. **不自动换一家**:选中的失败就如实报错,写明是哪家、什么原因。
5. **key 在钥匙串**,每家一条,来回切换不用重填。选择与地址在 UserDefaults(`vela.web.search`、`vela.web.fetch`、`vela.web.rustxng`)。
6. **参数里有密钥引用(`⟦secret:N⟧`)就拒**:不拒的话,换真值那层会把用户存的密钥填进去发给外面的服务。

## 为什么

- 读网页也交给服务,不自己渲染:2026-12-28 实测,自己发请求加网页组件读不了 npm、Stack Overflow、Medium 这些有 Cloudflare 验证的,Parallel 都能读。
- Parallel 走它的 MCP 地址:只有这个地址不用 key,而且一次请求就能调。

## 代价

- 搜索词与要读的网址会发给选中的服务。
- 读网页不问,也不查网址:恶意网页有可能诱导模型打开某个网址,带出少量信息。
- 翻页会重新请求一次。
- Exa、Tavily 只按官方文档写,没用真 key 试过。
