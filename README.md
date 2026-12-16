# modelrouter

本地大模型网关（Windows / Delphi）。把你在不同渠道购买的 coding plan（账号、密钥、端点、额度）登记到一个配置文件里，在本机暴露成 **OpenAI 兼容** 与 **Anthropic 兼容** 接口，供本地 agent 直接调用；网关负责选 plan、失败转移、限流和日志。

当前版本：**v0.2（M2）**（Delphi 12 控制台程序，单配置、无第三方依赖）。

---

## 1. 能力范围

| 能力 | 状态 |
| --- | --- |
| 登记 coding plan（供应商 / 端点 / 密钥 / 模型 / 优先级 / 限流 / 启用） | 已实现（JSON 配置） |
| `GET /v1/models` | 已实现 |
| `POST /v1/chat/completions`（OpenAI 兼容入口） | 已实现 |
| `POST /v1/messages`（Anthropic 兼容入口） | 已实现 |
| 两套协议之间的请求 / 响应 / 错误码 / 流式事件转换 | 已实现 |
| 按 alias 顺序 + priority 路由、失败转移、冷却 | 已实现 |
| 每 plan 的 RPM 限流、每日 token 上限 | 已实现（内存计数，重启清零） |
| 总超时预算 + 单次尝试超时 | 已实现 |
| 结构化日志（控制台 + 按天 JSONL） | 已实现 |
| SSE 流式输出 | 已实现：同协议原样透传 + 跨协议（OpenAI ↔ Anthropic）逐事件翻译 |
| 客户端断连检测 | 已实现：写 SSE 失败/连接关闭时中止上游读取 |
| `POST /v1/messages/count_tokens` | 未实现（返回 501） |
| 用量持久化（SQLite）、GUI 托盘 | 未实现（计划中） |

> 流式翻译的边界：OpenAI 的 `chat.completion.chunk` 与 Anthropic 的 `message_start/content_block_delta` 事件模型不同，网关会在 `MR.Wire.Stream` 中逐事件转换；OpenAI → Anthropic 的 tool_calls 参数会缓存到流结束再输出。Anthropic 的 `thinking` 内容没有 OpenAI 等价物，跨协议时会被丢弃。同协议流式仍然原样转发，不做解析。

---

## 2. 技术选型

| 关注点 | 选择 | 理由 |
| --- | --- | --- |
| 语言 / IDE | Delphi 12 Athens（Object Pascal），Win32 + Win64 | 只用 RTL + Indy，无第三方包 |
| 程序形态 | 控制台程序（`{$APPTYPE CONSOLE}`） | 自用工具，日志直观、易调试 |
| 本地 HTTP 服务 | Indy `TIdHTTPServer`（RAD Studio 自带） | 零安装依赖；每连接一线程 |
| 上游 HTTP 客户端 | RTL `System.Net.HttpClient.THTTPClient` | Windows 走系统 TLS，不需要分发 OpenSSL DLL |
| JSON | `System.JSON` | RTL 自带 |
| 存储 | 单个 `config.json` | 自用场景 plan 数量少，改配置重启即生效 |
| 并发模型 | Indy 连接线程 + 每请求同步调用上游 | 逻辑简单、可预测；超时由客户端库保证 |

默认监听 `127.0.0.1:8787`，默认本地访问密钥 `local-dev-key`。这两项都可以在 `config.json` 的 `server` 段修改；把 `client_api_key` 设为空字符串会关闭本地鉴权（不建议在非回环地址上这样做，配置加载时会拒绝“非回环 + 空密钥”的组合）。

---

## 3. 目录结构

```
modelrouter/
├── README.md
├── config.example.json        # 配置样例，复制为 config.json 后填密钥
├── docs/
│   ├── architecture.md        # 架构设计与接口契约
│   └── open-questions.md      # 需要你拍板的取舍
├── src/
│   ├── ModelRouter.dpr        # 程序入口
│   ├── MR.Types.pas           # 统一内部模型（消息/内容块/请求/响应/错误）
│   ├── MR.JsonUtil.pas        # System.JSON 读取辅助
│   ├── MR.Config.pas          # 配置与 coding plan 登记模型
│   ├── MR.Logger.pas          # 结构化日志
│   ├── MR.Routing.pas         # plan 运行期状态：限流/冷却/用量
│   ├── MR.Upstream.pas        # 上游调用（普通 + SSE 流式，支持回调中止）
│   ├── MR.Sse.pas             # SSE 行级解析/序列化
│   ├── MR.Wire.OpenAI.pas     # OpenAI 协议 <-> 内部模型
│   ├── MR.Wire.Anthropic.pas  # Anthropic 协议 <-> 内部模型
│   ├── MR.Wire.Stream.pas     # 跨协议 SSE 事件翻译
│   ├── MR.Router.pas          # 路由编排与失败转移
│   └── MR.Server.pas          # Indy HTTP 服务与端点
└── logs/                      # 运行时生成
```

所有单元平铺在 `src/`，避免 Delphi 的 unit search path 配置问题。

---

## 4. 在 Windows 上编译运行

### 4.1 准备

1. 安装 RAD Studio / Delphi 12（Community 版即可；Indy 组件随 IDE 安装）。
2. 复制配置并填密钥：

   ```bat
   copy config.example.json config.json
   ```

3. 编辑 `config.json`，至少把 `plans[].base_url`、`plans[].api_key`、`plans[].models` 改成你实际购买的渠道信息。

### 4.2 用 IDE 编译（推荐）

1. 打开 `src\ModelRouter.dpr`。
2. 选择 `Win32` 或 `Win64`。
3. `Build`。
4. 把生成的 `ModelRouter.exe` 和 `config.json` 放在同一目录，双击运行；或在命令行执行：

   ```bat
   ModelRouter.exe config.json
   ```

   不带参数时依次查找当前目录、exe 同目录下的 `config.json`。

### 4.3 用命令行编译

先初始化 Delphi 环境（路径按你的安装版本调整）：

```bat
call "C:\Program Files (x86)\Embarcadero\Studio\23.0\bin\rsvars.bat"
if not exist bin mkdir bin
dcc32 -B -E"bin" -U"src" src\ModelRouter.dpr
```

`-E"bin"` 是 exe 输出目录，`-U"src"` 是单元搜索目录。Indy 的 DCU 随 IDE 安装在 Delphi 的库路径中；如果命令行提示找不到 `IdHTTPServer`，请改用 IDE 构建，或在 `-U` 后追加类似 `"C:\Program Files (x86)\Embarcadero\Studio\23.0\lib\Win32\release"` 的路径。

### 4.4 编译说明

本仓库的代码是在 Linux 沙箱中编写的，**沙箱没有 Delphi 编译器，因此没有做过真实编译**。已经按 Delphi 12 + Indy 10.6 的公开 API 做了静态核对（例如 `TIdHTTPServer` 的 GET/POST 都走 `OnCommandGet`、`TIdHTTPResponseInfo.TransferEncoding`、`TIdIOHandler.WriteBufferFlush`），但不同 Delphi 小版本仍可能存在差异。首次编译如果报错，优先检查：

- Indy 单元搜索路径是否正确（见 4.3）。
- IDE 如果启用了 “Link with runtime packages”，需要在 Project Options → Packages 中勾选 `IndyCore`、`IndySystem`、`IndyProtocols`；或者取消运行时包，改为静态链接。
- `System.Net.HttpClient` 是否可用（Delphi 10.2+ 自带）。
- 项目是否误用了 12 专有语法（本仓库没有）。
- M2 新增了 `MR.Sse.pas` 与 `MR.Wire.Stream.pas`，它们由 `MR.Router` / `MR.Upstream` 间接引用；命令行构建只要保留 `-U"src"` 即可，IDE 构建请确认 `src` 在 unit search path 中。

---

## 5. 自测 / 验证步骤

以下命令假设服务监听 `127.0.0.1:8787`、本地密钥为默认的 `local-dev-key`。Windows `cmd` 里 `curl` 的续行符是 `^`；PowerShell 请把 `^` 换成反引号，或写成一行。

### 5.1 健康检查与模型列表

```bat
curl http://127.0.0.1:8787/health
curl -H "Authorization: Bearer local-dev-key" http://127.0.0.1:8787/v1/models
```

预期：`/health` 返回 `{"status":"ok","plans":N}`；`/v1/models` 返回所有启用 plan 声明过的模型名（去重）。

### 5.2 OpenAI 入口，非流式

```bat
curl http://127.0.0.1:8787/v1/chat/completions ^
  -H "Authorization: Bearer local-dev-key" ^
  -H "Content-Type: application/json" ^
  -d "{\"model\":\"coding-default\",\"messages\":[{\"role\":\"user\",\"content\":\"用一句话介绍你自己\"}]}"
```

`model` 可以是 plan 里声明的模型名，也可以是 `routes[].alias`。无论上游是 OpenAI 兼容还是 Anthropic，返回都是 OpenAI `chat.completion` 格式。

### 5.3 Anthropic 入口，非流式

```bat
curl http://127.0.0.1:8787/v1/messages ^
  -H "x-api-key: local-dev-key" ^
  -H "anthropic-version: 2023-06-01" ^
  -H "Content-Type: application/json" ^
  -d "{\"model\":\"coding-default\",\"max_tokens\":256,\"messages\":[{\"role\":\"user\",\"content\":\"用一句话介绍你自己\"}]}"
```

返回 Anthropic `message` 格式。`system`、内容块、`tools`、`tool_result` 都会在转换层处理。

### 5.4 同协议流式透传

OpenAI 入口 → OpenAI 兼容上游：

```bat
curl -N http://127.0.0.1:8787/v1/chat/completions ^
  -H "Authorization: Bearer local-dev-key" ^
  -H "Content-Type: application/json" ^
  -d "{\"model\":\"gpt-4.1\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"数到 5\"}]}"
```

Anthropic 入口 → Anthropic 上游：

```bat
curl -N http://127.0.0.1:8787/v1/messages ^
  -H "x-api-key: local-dev-key" ^
  -H "anthropic-version: 2023-06-01" ^
  -H "Content-Type: application/json" ^
  -d "{\"model\":\"claude-sonnet-4-5\",\"max_tokens\":256,\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"数到 5\"}]}"
```

`curl -N` 关闭缓冲，应能看到 `data:` / `event:` 事件逐步到达。

### 5.5 跨协议流式翻译

Anthropic 入口 → OpenAI 兼容上游（用只有 OpenAI plan 提供的模型）：

```bat
curl -N http://127.0.0.1:8787/v1/messages ^
  -H "x-api-key: local-dev-key" ^
  -H "Content-Type: application/json" ^
  -d "{\"model\":\"gpt-4.1\",\"max_tokens\":256,\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"数到 5\"}]}"
```

预期看到 Anthropic 事件序列：`message_start` → `content_block_start` → 多个 `content_block_delta` → `content_block_stop` → `message_delta` → `message_stop`。

OpenAI 入口 → Anthropic 上游（用只有 Anthropic plan 提供的模型）：

```bat
curl -N http://127.0.0.1:8787/v1/chat/completions ^
  -H "Authorization: Bearer local-dev-key" ^
  -H "Content-Type: application/json" ^
  -d "{\"model\":\"claude-sonnet-4-5\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"数到 5\"}]}"
```

预期看到 `chat.completion.chunk` 形式的数据块，最后是 `data: [DONE]`。

工具调用也可以跨协议：OpenAI 上游返回的 `tool_calls` 会翻译成 Anthropic 的 `tool_use` 内容块；Anthropic 上游的 `tool_use` 会翻译成 OpenAI 的 `delta.tool_calls[]`。

### 5.6 客户端断连

用一个会持续输出一段时间的请求，2 秒后主动断开：

```bat
curl -N --max-time 2 http://127.0.0.1:8787/v1/chat/completions ^
  -H "Authorization: Bearer local-dev-key" ^
  -H "Content-Type: application/json" ^
  -d "{\"model\":\"gpt-4.1\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"写一段 500 字的故事\"}]}"
```

预期：curl 在 2 秒后退出；服务端日志出现 `client_disconnected`，随后 `request_done` 的 `status` 为 `499`。网关会中止上游读取，不会继续把整段响应读完。

### 5.7 失败转移

1. 在 `config.json` 里给同一个 alias 配两个 plan，把第一个 plan 的 `base_url` 改成不可达地址（例如 `http://127.0.0.1:9/v1`），第二个保持可用。
2. 用这个 alias 发一次非流式请求。
3. 预期：客户端仍拿到第二个 plan 的响应；`logs/modelrouter-*.jsonl` 里能看到第一个 plan 的 `upstream_attempt`（状态 0/连接失败）和 `request_done`（`plan` 为第二个 plan）。

### 5.8 鉴权

```bat
curl -i -H "Authorization: Bearer wrong-key" http://127.0.0.1:8787/v1/models
```

预期：HTTP 401。`/v1/messages` 的 401 会使用 Anthropic 错误结构。

### 5.9 日志检查

```bat
type logs\modelrouter-2026-12-16.jsonl
```

每次请求结束应有一条 `request_done`，包含 `model`、`ok`、`status`、`plan`、`attempts`、`latency_ms`、`input_tokens`、`output_tokens`。token 用量只出现在这一条事件里；`upstream_attempt` 只记录状态码和耗时，不记录密钥。客户端断连时还会多一条 `client_disconnected`（含 `plan`、`model`、`emitted`）。

---

## 6. 接口

### 鉴权

`server.client_api_key` 非空时，接受：

- `Authorization: Bearer <key>`（OpenAI 风格）
- `x-api-key: <key>`（Anthropic 风格）

`/health` 不需要鉴权，方便本机探活。其余端点均校验。

### `GET /v1/models`

列出所有启用 plan 声明的模型名（`default_model` + `models[]`，去重），OpenAI 列表格式。

### `POST /v1/chat/completions`

OpenAI Chat Completions 请求；`model` 可以是 plan 里声明的模型名，或 `routes` 里的 alias。上游无论 OpenAI 兼容还是 Anthropic，非流式请求/响应都按 OpenAI 格式收发；`stream=true` 时同协议原样透传，跨协议逐事件翻译（OpenAI chunk ← Anthropic event）。

### `POST /v1/messages`

Anthropic Messages 请求；`system`、`content` 块、`tools`、`tool_result` 均支持；返回 Anthropic 格式。上游是 OpenAI 兼容渠道时由转换层翻译；`stream=true` 时同样支持跨协议翻译（Anthropic event ← OpenAI chunk）。

### `GET /health`

```json
{ "status": "ok", "plans": 2 }
```

---

## 7. 配置说明

| 字段 | 含义 |
| --- | --- |
| `server.host` / `server.port` | 监听地址，默认 `127.0.0.1:8787` |
| `server.max_threads` | 并发连接上限 |
| `server.client_api_key` | 本地访问密钥；缺省 `local-dev-key`，显式设为 `""` 可关闭校验 |
| `logging.dir` / `level` / `log_bodies` | 日志目录、级别（debug/info/warn/error）、是否记录请求/响应体（需 `level=debug`，默认关，含隐私） |
| `request.total_timeout_ms` | 单次客户端请求的总时间预算（含所有尝试） |
| `request.max_attempts` | 单次客户端请求最多尝试几个 plan |
| `plans[].id` | 唯一标识 |
| `plans[].wire` | `openai` 或 `anthropic`，决定上行协议与鉴权头 |
| `plans[].base_url` | **必须自带版本前缀**，如 `https://api.openai.com/v1`、`https://api.anthropic.com/v1` |
| `plans[].api_key` | 上游密钥（明文存储，见“已知限制”） |
| `plans[].default_model` | 该 plan 在 alias 路由下实际调用的模型名；客户端直接写模型名且 plan 声明支持时优先用客户端的模型名 |
| `plans[].models` | 该 plan 能提供的模型名（用于按模型路由和 `/v1/models`） |
| `plans[].priority` | 越大越优先（没有 alias 时按此排序） |
| `plans[].timeout_ms` | 单次上游尝试超时；0 表示用剩余总预算 |
| `plans[].rpm_limit` / `daily_token_limit` | 0 表示不限 |
| `plans[].extra_headers` | 额外请求头（渠道自定义 Header、`anthropic-beta` 等） |
| `routes[].alias` / `routes[].plans` | 模型别名 → 有序 plan 列表（决定失败转移顺序） |

路由顺序：先按 alias 得到 plan 列表（保持配置顺序），再补上 `plans[].models` 或 `default_model` 声明该模型的 plan（按 `priority` 降序），去重并剔除 disabled。使用 alias 时建议给每个候选 plan 配好 `default_model`，否则网关会把 alias 原样发给上游。

---

## 8. 已知限制

- 密钥以明文存在 `config.json`（该文件已在 `.gitignore` 中）；Windows DPAPI 加密列为后续工作。
- 用量统计只在内存里，重启清零；SQLite 持久化未做。流式请求的 token 用量不会回填到 `request_done`（统一记 0），即使跨协议翻译过程中读到了上游 `usage`。
- 跨协议流式会丢弃 Anthropic 的 `thinking` / `redacted_thinking` 内容；OpenAI 也没有对应的思维链字段。
- 跨协议翻译会忽略上游的 SSE 注释/心跳行；同协议透传会原样保留。
- OpenAI → Anthropic 的 `tool_calls` 参数会缓存到流结束再一次性输出，因此工具调用参数不是逐 token 到达；这是为了满足 Anthropic 内容块顺序开闭的约束。
- 跨协议流式请求会按统一模型重建请求体，只携带公共字段（model / messages / max_tokens / temperature / top_p / stop / tools / stream）；`response_format`、`tool_choice`、`logprobs` 等供应商特有字段不会跨协议传递。同协议流式透传不受影响。
- 客户端断连在写下一块 SSE 或 Indy 报告连接关闭时才被发现；如果上游此时长时间没有输出，仍可能等到上游超时才结束。
- `count_tokens`、图片 URL 代理、组织/项目级 header 未支持。
- 非流式转换统一发 `max_tokens`；只接受 `max_completion_tokens` 的推理模型暂未适配（同协议流式透传是原样转发，不受此限制）。
- `plans[].max_retries` 字段保留但 v0.2 未启用；失败转移由候选 plan 顺序和 `request.max_attempts` 控制。
- 没有系统托盘 / 单实例 / 开机自启；Ctrl+C 退出时不会优雅关闭正在进行的请求。
- 日志按天切分但不自动清理。
- 本仓库未在 Delphi 编译器中验证（见 4.4）。

---

## 9. 后续路线

1. Windows 上编译验证 + 用真实 plan 跑通非流式、同协议流式与跨协议流式。
2. SQLite 记录请求与用量（支持额度校准、成本估算）。
3. 密钥 DPAPI 加密 + 可选 VCL 托盘外壳。
4. 简单的 plan 健康看板（`/admin/plans` 只读接口）。

设计细节与接口契约见 [docs/architecture.md](docs/architecture.md)；需要你决定的事项见 [docs/open-questions.md](docs/open-questions.md)。
