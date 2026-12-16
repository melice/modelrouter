# modelrouter 架构设计（v0.2 / M2）

## 1. 目标与非目标

**目标**

1. 用一份配置登记多个渠道购买的 coding plan（供应商、端点、密钥、可用模型、优先级、额度）。
2. 在本机暴露 OpenAI 兼容（`/v1/models`、`/v1/chat/completions`）与 Anthropic 兼容（`/v1/messages`）接口，本地 agent 可直接使用，不需要改 SDK。
3. 路由：按模型/别名选择 plan，失败自动切换，限流与冷却，超时可控。
4. 可维护：单进程、单配置、模块边界清晰，能在一台 Windows 上跑起来。

**非目标（v0.2 仍然不做）**

- 多用户、多租户、配额计费。
- 公网部署与高可用；默认只监听 `127.0.0.1`。
- GUI / 安装包 / 服务化。

---

## 2. 技术选型

| 关注点 | 选择 | 备选与取舍 |
| --- | --- | --- |
| 编译器 | Delphi 12 Athens | 兼容 11.x；不使用 12 专有语法 |
| 程序形态 | 控制台 | VCL 托盘需引入窗口消息循环，骨架阶段收益低 |
| 本地 HTTP 服务 | Indy `TIdHTTPServer` | Horse/DelphiMVC 会引入第三方包，违背“自用、零依赖” |
| 上游客户端 | RTL `THTTPClient` | Indy `TIdHTTP` 需要 OpenSSL DLL；THTTPClient 用系统 TLS |
| JSON | `System.JSON` | 无需 superobject 等第三方库 |
| 配置 | `config.json` | SQLite 更适合历史数据；配置类数据用文件更易手改 |
| 日志 | 控制台 + 按天 JSONL | 便于 `jq` 分析；不引入日志框架 |
| 时间/并发 | 每连接一个 Indy 线程，请求内同步调用上游 | 省略异步状态机；配合 `MaxConnections` 限制并发 |

**线程模型**

```
客户端 --TCP--> TIdHTTPServer 连接线程
                   |
                   +-- 解析/鉴权（同线程）
                   +-- MR.Router.Execute（同线程，同步调用上游，带超时）
                   +-- 序列化并写回响应
```

- 上游调用是阻塞的，线程数即并发上限（`server.max_threads`）。
- 共享状态只有三处，均用 `TCriticalSection` 保护：日志写入、plan 运行期计数、配置（只读，无锁）。
- 不做请求排队；超预算直接返回 504/503。

---

## 3. 统一内部模型

入口协议 → `TMRRequest` →（选 plan）→ 上游协议 → 上游响应 → `TMRResponse` → 客户端协议。

```pascal
TMRRequest = record
  RawModel: string;              // 客户端请求里的 model（可能是 alias）
  Messages: TArray<TMRMessage>;  // 含 mrSystem / mrTool 消息
  MaxTokens: Integer;
  Temperature, TopP: Double;     // 带 Has* 标记，区分“未传”和“传了 0”
  Stop: TArray<string>;
  Stream: Boolean;
  Tools: TArray<TMRToolDef>;
end;

TMRResponse = record
  Id, Model, Text: string;
  ToolCalls: TArray<TMRToolCall>;
  FinishReason: TMRFinishReason; // stop / length / tool_use / content_filter / unknown
  Usage: TMRUsage;               // InputTokens / OutputTokens
end;
```

消息用 `TMRMessage { Role, Content: TArray<TMRContentPart> }`，内容块类型：

| 内部类型 | 含义 | OpenAI 表示 | Anthropic 表示 |
| --- | --- | --- | --- |
| `ckText` | 文本 | `content: "..."` 或 `{type:"text"}` | `{type:"text"}` |
| `ckImageUrl` | 图片 | `{type:"image_url",image_url:{url}}` | `{type:"image",source:{...}}` |
| `ckToolUse` | 模型发起工具调用 | `message.tool_calls[]` | `{type:"tool_use"}` |
| `ckToolResult` | 工具执行结果 | `role:"tool"` 消息 | user 消息中的 `{type:"tool_result"}` |

三类结构性差异在转换层吸收：

1. **system**：OpenAI 是消息；Anthropic 是顶层 `system` 字段（字符串或块数组）。
2. **tool_result**：OpenAI 是独立 `role:"tool"` 消息；Anthropic 是 user 消息里的内容块。
3. **工具定义**：OpenAI `{"type":"function","function":{name,description,parameters}}`；Anthropic `{name,description,input_schema}`。

---

## 4. 协议转换规则

### 4.1 请求

| 内部字段 | OpenAI | Anthropic |
| --- | --- | --- |
| `RawModel` | `model` | `model` |
| `MaxTokens` | `max_tokens`（另读 `max_completion_tokens`） | `max_tokens`（必填，缺省 4096） |
| `Temperature` / `TopP` | 同名 | 同名 |
| `Stop` | `stop`（字符串或数组） | `stop_sequences`（数组） |
| `Tools` | `tools[]` | `tools[]` |
| `Stream` | `stream` | `stream` |

Anthropic 要求 user/assistant 交替，且 tool_result 必须紧跟对应的 tool_use，因此**构造 Anthropic 请求时合并相邻同角色消息**；system 消息提升到顶层，按空行拼接。

### 4.2 响应

| 内部字段 | OpenAI | Anthropic |
| --- | --- | --- |
| 文本 | `choices[0].message.content` | `content[]` 中 `type:"text"` 的拼接 |
| 工具调用 | `choices[0].message.tool_calls[]` | `content[]` 中 `type:"tool_use"` |
| 结束原因 | `finish_reason`：`stop`/`length`/`tool_calls` | `stop_reason`：`end_turn`/`max_tokens`/`tool_use` |
| 用量 | `usage.prompt_tokens` / `completion_tokens` | `usage.input_tokens` / `output_tokens` |

### 4.3 错误

OpenAI：

```json
{"error":{"message":"...","type":"invalid_request_error","param":null,"code":"upstream_error"}}
```

Anthropic：

```json
{"type":"error","error":{"type":"invalid_request_error","message":"..."}}
```

状态码映射（网关 → 客户端）：

| 场景 | 返回 |
| --- | --- |
| 请求体非法 / 缺 model | 400 `invalid_request_error` |
| 本地鉴权失败 | 401 |
| 没有任何 plan 提供该模型 | 404 `model_not_found` |
| 所有 plan 都在冷却/限流 | 503 `no_available_plan` |
| 总超时预算耗尽 | 504 `router_timeout` |
| 上游 401/403/404（该 plan 用不了） | 502 `upstream_error`（客户端密钥没问题，不冒充 401） |
| 上游 429 | 429（让 agent 自行退避） |
| 上游 5xx / 连接失败 | 502 |

### 4.4 流式（M2）

**同协议（入口协议 = 上游协议）**

- 请求体只替换 `model`，上游 SSE 行原样转发，保留供应商专有字段与事件。
- 不做解析，`data:` / `event:` / 注释行都直接写回客户端。

**跨协议（OpenAI ↔ Anthropic）**

- 请求方向：不再复用客户端原始 JSON，而是先用入口协议解析成 `TMRRequest`，再用上游协议重新构造请求体（与已有的非流式跨协议请求转换共用代码）。
- 响应方向：`MR.Sse` 解析上游事件，`MR.Wire.Stream.TMRStreamTranslator` 逐事件翻译，再由 `MR.Server` 写 chunked 帧。

| 上游事件 | 客户端事件 | 说明 |
| --- | --- | --- |
| OpenAI `delta.content` | Anthropic `content_block_delta(text_delta)` | 文本逐块转发 |
| OpenAI `delta.tool_calls[]` | Anthropic `content_block_start(tool_use)` + `input_json_delta` + `content_block_stop` | 工具参数先缓存，流结束时按顺序整体输出 |
| OpenAI `finish_reason` | Anthropic `message_delta.stop_reason` | `length→max_tokens`、`tool_calls→tool_use`、其它→`end_turn` |
| OpenAI `[DONE]` | Anthropic `message_stop` | 缺失时由流结束补发 |
| Anthropic `content_block(text)` | OpenAI `delta.content` | 文本逐块转发 |
| Anthropic `content_block(tool_use)` | OpenAI `delta.tool_calls[]` | `input_json_delta` 作为 `function.arguments` 分片 |
| Anthropic `message_delta.stop_reason` | OpenAI `finish_reason` | `max_tokens→length`、`tool_use→tool_calls`、其它→`stop` |
| Anthropic `message_stop` | OpenAI `data: [DONE]` | 缺失时由流结束补发 |

- 翻译层会补上协议必需但上游没有显式给出的事件：Anthropic 的 `message_start` / `message_stop`，OpenAI 的首个 `role:"assistant"` chunk 与 `[DONE]`。
- Anthropic 的 `thinking` / `redacted_thinking` 没有 OpenAI 等价物，翻译时丢弃；上游的 SSE 注释/心跳行跨协议时也会被忽略。
- 上游 SSE 内的 `error` 事件会翻译成客户端协议的流式错误对象，然后结束流。
- 跨协议翻译时，OpenAI → Anthropic 的工具调用参数会在内存中累积到流结束再一次性输出，避免 Anthropic 内容块必须顺序开闭与 OpenAI 多个 tool_call 交错分片的结构冲突。

**失败转移与断连**

- 失败转移只在“尚未向客户端写出任何事件”时发生；一旦写出首块，出错只能截断结束。
- 响应头延迟到第一块数据再发，保证失败时可以回退成普通 JSON 错误。
- 客户端断连检测：写 chunk 失败或 Indy `Connection.Connected` 变为 False 时，回调返回 False，`TMRUpstreamClient.PostStream` 立即中止上游读取并释放连接；路由层记录 `client_disconnected`，返回状态 499，不惩罚该 plan。
- 断连只在下一次写客户端或检查连接状态时被发现；如果上游长时间没有输出，仍可能等到上游超时才结束（单线程同步模型，见 §7）。

---

## 5. coding plan 数据模型

```pascal
TMRPlan = class
  Id, DisplayName, Vendor: string;
  Wire: TMRWireFormat;        // openai | anthropic
  BaseUrl, ApiKey: string;    // BaseUrl 必须带 /v1 之类前缀
  DefaultModel: string;       // 该 plan 实际调用的模型
  Models: TArray<string>;     // 可提供的模型名，用于路由与 /v1/models
  Priority: Integer;          // 越大越优先
  Enabled: Boolean;
  TimeoutMs: Integer;         // 单次尝试超时
  MaxRetries: Integer;        // 预留：同一 plan 内重试次数
  RpmLimit, DailyTokenLimit;  // 0 = 不限
  ExtraHeaders: TDictionary<string,string>;
end;
```

运行期状态（与配置分离，`TMRPlanRuntime`）：

| 字段 | 用途 |
| --- | --- |
| `WindowStart` / `WindowCount` | 60 秒滑动窗口内的请求数（RPM） |
| `CooldownUntil` | 冷却截止时间，冷却中的 plan 不参与选择 |
| `DayKey` / `DayTokens` | 当日 token 累计（本地日期切换时清零） |
| `Failures` | 连续失败次数，用于冷却时长的指数退避 |

**模型与路由**

- `plans[].models` 声明“这个 plan 能跑哪些模型”。
- `routes[]` 声明 alias → 有序 plan 列表，用于“同一个名字优先走 A，挂了走 B”。
- 解析顺序：alias 列表（保持顺序）→ 其余声明该模型的 plan（按 priority 降序）→ 去重 → 过滤 disabled。

---

## 6. 路由与失败转移

```
请求 model
  ├─ 无候选 → 404
  ├─ 候选按顺序遍历：
  │    ├─ 冷却中 / RPM 满 / 日额度满 → 跳过（记日志）
  │    ├─ 池内重试次数已达 max_attempts → 停止
  │    ├─ 单次超时 = min(plan.timeout_ms, 剩余总预算)
  │    ├─ 上游 2xx → 解析成功即返回
  │    ├─ 上游 2xx 但解析失败 → 记失败，试下一个
  │    ├─ 上游 401/403/404/408/409/425/429/5xx/连接失败 → 记失败，试下一个
  │    └─ 上游其它 4xx（请求本身有问题）→ 立即返回，不换 plan
  └─ 全部失败 → 返回最后一次错误（无候选可用则 503）
```

**冷却策略**（`TMRPlanRuntime.NoteFailure`）

| 上游状态 | 基础冷却 |
| --- | --- |
| 429 | 60s |
| 连接失败 / 超时 | 15s |
| 401 / 403 | 120s（多半是密钥或额度问题） |
| 其它可重试错误 | 30s |

连续失败按 2 倍递增，上限 300s；任一成功清零。

**为什么不做“固定主备”**：coding plan 的额度是硬约束，按优先级+健康度动态选择更实用；alias 顺序本身已经表达了“主备”语义。

---

## 7. 超时预算

```
total_timeout_ms（默认 120s）
  └─ 每次尝试 timeout = min(plan.timeout_ms, 剩余预算)
```

- 预算耗尽即返回 504，不再尝试下一个 plan。
- 上游超时由 `THTTPClient.ConnectionTimeout/ResponseTimeout` 实现（含连接阶段）。
- 流式：单次尝试同样受 `plan.timeout_ms` 限制（RTL 的响应超时作用于两次读之间的等待）。
- 客户端断连后，`PostStream` 通过回调返回值中止读取；但若上游长时间无数据，断连只能等到下一次写入/连接状态检查才被发现。

---

## 8. 限流与额度

- **RPM**：每 plan 独立 60 秒窗口计数，`rpm_limit=0` 表示不限。窗口是“固定窗口”，实现简单，误差可接受。
- **日 token**：`usage` 回填后累加；`daily_token_limit=0` 表示不限。跨日按本地日期清零。
- 计数仅在内存，进程重启归零；持久化留给 SQLite 阶段。
- 网关自身不做并发排队：并发上来时靠上游 429 + 冷却自然退让。

---

## 9. 日志与可观测性

- 输出：控制台 + `logs/modelrouter-YYYY-MM-DD.jsonl`（UTF-8 无 BOM，一行一个 JSON）。
- 事件：

| event | 关键字段 |
| --- | --- |
| `server_started` | listen, plans |
| `upstream_attempt` | plan, wire, model, upstream_status, timeout_ms, attempt |
| `plan_skipped` | plan, reason（cooldown/rpm_limit/daily_token_limit） |
| `request_done` | model, ok, status, plan, attempts, latency_ms, input/output_tokens |
| `client_disconnected` | plan, model, emitted（客户端断开时是否有事件已写出） |
| `auth_failed` / `bad_request` / `unhandled_exception` | — |

- 默认不记录请求/响应体；`log_bodies=true` 仅用于排障，注意含用户内容。
- 上游密钥、Authorization 头永不落日志。

---

## 10. 安全

- 默认只监听 `127.0.0.1`；改 `0.0.0.0` 前必须设置 `client_api_key`。
- 密钥当前明文存 `config.json`（已 `.gitignore`）。DPAPI（`CryptProtectData`）加密列为待定项，见 open-questions。
- 不在日志中输出密钥；`extra_headers` 原样发送，使用者自行确认无敏感值。
- 无 TLS：本机回环，不引证书管理。

---

## 11. 模块依赖

```
ModelRouter.dpr
  ├─ MR.Config ── MR.Types, MR.JsonUtil
  ├─ MR.Logger
  ├─ MR.Routing ── MR.Config
  ├─ MR.Sse ── 仅 RTL
  ├─ MR.Wire.Stream ── MR.Types, MR.JsonUtil, MR.Sse
  ├─ MR.Router ── MR.Config, MR.Routing, MR.Logger, MR.Upstream,
  │                MR.Wire.OpenAI, MR.Wire.Anthropic, MR.Wire.Stream
  └─ MR.Server ── MR.Router, MR.Wire.*（只做协议编解码与 HTTP 细节）
```

约束：

- `MR.Wire.*` 只依赖 `MR.Types`、`MR.JsonUtil` 与 `MR.Sse`，不感知路由、配置、日志。
- `MR.Wire.Stream` 只做事件翻译，不处理 HTTP 状态码、失败转移或客户端断连。
- `MR.Router` 不感知 HTTP 细节，只处理内部模型与 plan 选择。
- `MR.Upstream` 是唯一发出网络请求的单元；`MR.Sse` 是唯一解析 SSE 行的单元。

---

## 12. 给开发 Agent 的接口契约

| 单元 | 对外接口 | 说明 |
| --- | --- | --- |
| `MR.Config` | `TMRConfig.LoadFromFile`、`CandidatesForModel` | 配置不可变；热加载后续再说 |
| `MR.Routing` | `TMRPlanRuntime.TryAcquire/NoteSuccess/NoteFailure/AddTokens`、`TMRRegistry.Candidates` | 所有方法线程安全 |
| `MR.Sse` | `TMRSseReader.Feed/Finish`、`MRSseFrame`、`TMRChunkProc` | 行级 SSE 解析/序列化，纯内存 |
| `MR.Upstream` | `TMRUpstreamClient.PostJson`、`PostStream` | 返回状态而不是抛异常；`StatusCode=0` 表示网络失败；`AClientAborted=True` 表示客户端断开 |
| `MR.Wire.OpenAI` | `ParseOpenAIChatRequest`、`BuildOpenAIChatRequest`、`ParseOpenAIChatResponse`、`BuildOpenAIChatCompletion`、`BuildOpenAIError` | 纯函数，无状态 |
| `MR.Wire.Anthropic` | 同上对应 Anthropic 版本 | 纯函数，无状态 |
| `MR.Wire.Stream` | `TMRStreamTranslator.FeedLine/Finish` | 跨协议 SSE 事件翻译，纯内存 |
| `MR.Router` | `Execute`、`ExecuteStream` | 不写 HTTP；流式通过回调交出 SSE 文本，并报告客户端是否断开 |
| `MR.Server` | `Start` / `Stop` / `Run` | 只做端点分发、鉴权、SSE 帧与错误序列化 |

新增一个供应商时只需：配置里加一条 plan（`wire` 选 openai 或 anthropic）。只有当供应商协议不兼容这两者时，才需要新增 `MR.Wire.*` 单元。

---

## 13. 里程碑

| 阶段 | 内容 | 验收 |
| --- | --- | --- |
| M1 | 骨架 + 非流式全链路 + 同协议流式透传 | Windows 编译通过，curl 打通两条协议 |
| M2（本次） | 跨协议 SSE 翻译、客户端断连检测 | Codex/Claude 风格 agent 流式可用 |
| M3 | SQLite 用量与请求记录、额度校准 | 重启后额度不丢 |
| M4 | DPAPI 密钥、VCL 托盘外壳、简单管理接口 | 双击即用 |
