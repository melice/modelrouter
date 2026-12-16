# modelrouter

本地大模型网关（Windows / Delphi）。把你在不同渠道购买的 coding plan（账号、密钥、端点、额度）登记到一个配置文件里，在本机暴露成 **OpenAI 兼容** 与 **Anthropic 兼容** 接口，供本地 agent 直接调用；网关负责选 plan、失败转移、限流和日志。

当前版本：**v0.1 骨架**（可在 Windows 上编译运行的源码 + 设计文档，接口契约已确定）。

---

## 1. 能力范围

| 能力 | 状态 |
| --- | --- |
| 登记 coding plan（供应商 / 端点 / 密钥 / 模型 / 优先级 / 限流 / 启用） | 已实现（JSON 配置） |
| `GET /v1/models` | 已实现 |
| `POST /v1/chat/completions`（OpenAI 兼容入口） | 已实现（非流式） |
| `POST /v1/messages`（Anthropic 兼容入口） | 已实现（非流式） |
| 两套协议之间的请求/响应/错误码转换 | 已实现（非流式） |
| 按 alias 路由 + 优先级 + 失败转移 + 冷却 | 已实现 |
| 每 plan 的 RPM 限流、每日 token 上限 | 已实现（内存计数，重启清零） |
| 总超时预算 + 单次尝试超时 | 已实现 |
| 结构化日志（控制台 + JSONL 按天滚动） | 已实现 |
| SSE 流式输出 | **仅同协议透传**（入口协议 = 上游协议）；跨协议流式不支持 |
| `POST /v1/messages/count_tokens` | 未实现（返回 501） |
| 用量持久化（SQLite）、GUI 托盘 | 未实现（计划中） |

> 流式限制的原因：OpenAI 的 `chat.completion.chunk` 与 Anthropic 的 `message_start/content_block_delta` 事件模型不同，逐事件翻译属于第二阶段的独立工作；v0.1 先保证非流式全链路可用。

---

## 2. 技术选型

| 关注点 | 选择 | 理由 |
| --- | --- | --- |
| 语言 / IDE | Delphi 12 Athens（Object Pascal），Win32 + Win64 | 用户指定；RTL 自带所需能力，无第三方依赖 |
| 程序形态 | 控制台程序（`{$APPTYPE CONSOLE}`） | 自用工具，日志直观、易调试；后续可加 VCL 外壳 |
| 本地 HTTP 服务 | Indy `TIdHTTPServer`（RAD Studio 自带） | 零安装依赖；每连接一线程，够用 |
| 上游 HTTP 客户端 | RTL `System.Net.HttpClient.THTTPClient` | Windows 走系统 TLS，不需要随包分发 OpenSSL DLL |
| JSON | `System.JSON` | RTL 自带 |
| 存储 | 单个 `config.json` | 自用场景 plan 数量少，改配置即生效；后续再引入 SQLite 记录用量 |
| 并发模型 | Indy 连接线程 + 每请求同步调用上游 | 逻辑简单、可预测；超时由客户端库保证 |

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
│   ├── MR.Upstream.pas        # 上游调用（普通 + SSE 流式）
│   ├── MR.Wire.OpenAI.pas     # OpenAI 协议 <-> 内部模型
│   ├── MR.Wire.Anthropic.pas  # Anthropic 协议 <-> 内部模型
│   ├── MR.Router.pas          # 路由编排与失败转移
│   └── MR.Server.pas          # Indy HTTP 服务与端点
└── logs/                      # 运行时生成
```

所有单元平铺在 `src/`，避免 Delphi 的 unit search path 配置问题。

---

## 4. 在 Windows 上编译运行

1. 安装 RAD Studio / Delphi 12（Indy 组件包随 IDE 安装，默认已注册）。
2. 复制配置并填密钥：

   ```bat
   copy config.example.json config.json
   ```

3. 打开 `src\ModelRouter.dpr` → 选择 Win32 或 Win64 → Build。
   或用命令行（需已执行 `rsvars.bat` 初始化环境）：

   ```bat
   call "C:\Program Files (x86)\Embarcadero\Studio\23.0\bin\rsvars.bat"
   dcc32 -B -E"bin" -U"src" src\ModelRouter.dpr
   ```

4. 运行：

   ```bat
   ModelRouter.exe config.json
   ```

   不带参数时依次查找当前目录、exe 同目录的 `config.json`。

5. 自测：

   ```bat
   curl http://127.0.0.1:8787/health
   curl http://127.0.0.1:8787/v1/models -H "Authorization: Bearer local-dev-key"
   curl http://127.0.0.1:8787/v1/chat/completions ^
     -H "Authorization: Bearer local-dev-key" ^
     -H "Content-Type: application/json" ^
     -d "{\"model\":\"gpt-4.1\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
   ```

---

## 5. 接口

### 鉴权

`server.client_api_key` 为空表示不校验（只建议监听 `127.0.0.1`）。非空时接受：

- `Authorization: Bearer <key>`（OpenAI 风格）
- `x-api-key: <key>`（Anthropic 风格）

### `GET /v1/models`

列出所有启用 plan 声明的模型名（去重），OpenAI 列表格式。

### `POST /v1/chat/completions`

OpenAI Chat Completions 请求；`model` 可以是：

- plan 里声明的模型名（如 `gpt-4.1`），或
- `routes` 里的 alias（如 `coding-default`）。

无论上游是 OpenAI 兼容还是 Anthropic，请求/响应都按 OpenAI 格式收发（非流式）。

### `POST /v1/messages`

Anthropic Messages 请求；`system`、`content` 块、`tools`、`tool_result` 均支持；返回 Anthropic 格式（非流式）。上游是 OpenAI 兼容渠道时由转换层翻译。

### `GET /health`

```json
{ "status": "ok", "plans": 2 }
```

---

## 6. 配置说明

| 字段 | 含义 |
| --- | --- |
| `server.host` / `server.port` | 监听地址，默认 `127.0.0.1:8787` |
| `server.max_threads` | 并发连接上限 |
| `server.client_api_key` | 本地访问密钥，留空则不校验 |
| `logging.dir` / `level` / `log_bodies` | 日志目录、级别（debug/info/warn/error）、是否记录请求/响应体（默认关，含隐私） |
| `request.total_timeout_ms` | 单次客户端请求的总时间预算（含所有重试） |
| `request.max_attempts` | 单次客户端请求最多尝试几个 plan |
| `plans[].id` | 唯一标识 |
| `plans[].wire` | `openai` 或 `anthropic`，决定上行协议与鉴权头 |
| `plans[].base_url` | **必须自带版本前缀**，如 `https://api.openai.com/v1`、`https://api.anthropic.com/v1` |
| `plans[].api_key` | 上游密钥（明文存储，见“已知限制”） |
| `plans[].default_model` | 该 plan 实际调用的模型名；为空则用客户端请求的 model |
| `plans[].models` | 该 plan 能提供的模型名（用于按模型路由和 `/v1/models`） |
| `plans[].priority` | 越大越优先 |
| `plans[].timeout_ms` | 单次上游尝试超时 |
| `plans[].rpm_limit` / `daily_token_limit` | 0 表示不限 |
| `plans[].extra_headers` | 额外请求头（渠道自定义 Header、`anthropic-beta` 等） |
| `routes[].alias` / `routes[].plans` | 模型别名 → 有序 plan 列表（决定失败转移顺序） |

路由顺序：先按 alias 得到 plan 列表，再补上 `plans[].models` 里声明该模型的 plan，按 `priority` 降序，去重。

---

## 7. 已知限制与验证清单

本仓库的代码在 Linux 沙箱中编写，**没有经过 Delphi 编译器验证**。首次在 Windows 上编译时可能需要现场修几处：

1. `MR.Server.pas` 的 `TIdHTTPResponseInfo.TransferEncoding` 与 `TIdHTTPServer.OnCommandPost`：随 Delphi 版本不同可能有差异（Indy 10.6 有）。
2. `MR.Upstream.pas` 用自定义 `TStream` 承接 `THTTPClient` 的响应流做增量读取；若某版本 RTL 是一次性写满，流式透传会退化为“整包到达后转发”（功能仍正确，只是不实时）。需要实测确认。
3. 流式响应由 `MR.Server` 手工写 chunked 帧（`TransferEncoding = 'chunked'`）。若客户端收到异常帧，可先用 `curl -N` 验证；退路是改成 `Connection: close` 的裸流（不加 Content-Length，读完即关连接）。
4. 上游 `max_tokens` 字段：新版 OpenAI 推理模型要求 `max_completion_tokens`，v0.1 统一发 `max_tokens`。
5. 流式输出未做客户端断连检测，客户端提前断开时上游连接会继续到超时。

其它限制：

- 密钥以明文存在 `config.json`（该文件已在 `.gitignore` 中）；Windows DPAPI 加密列为待定项。
- 用量统计只在内存里，重启清零；SQLite 持久化未做。
- 流式仅支持同协议透传；跨协议流式返回 400 `stream_cross_wire_unsupported`，提示改用 `stream=false`。
- `count_tokens`、图片 URL 代理、组织/项目级 header 未支持。
- 没有系统托盘 / 单实例 / 开机自启；Ctrl+C 退出时不会优雅关闭正在进行的请求。

---

## 8. 后续路线

1. Windows 上编译验证 + 用真实 plan 跑通非流式与透传流式。
2. 跨协议 SSE 翻译（OpenAI chunk <-> Anthropic event）。
3. SQLite 记录请求与用量（支持额度校准、成本估算）。
4. 密钥 DPAPI 加密 + 可选 VCL 托盘外壳。
5. 简单的 plan 健康看板（`/admin/plans` 只读接口）。

设计细节与接口契约见 [docs/architecture.md](docs/architecture.md)；需要你决定的事项见 [docs/open-questions.md](docs/open-questions.md)。
