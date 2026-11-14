# 飞牛只读日志与 Compose 项目列表接口证据

初次核对日期：2026-11-13；原生容器列表与日志证据更新：2026-11-14。范围仅限只读接口，不包含部署、编辑、清理或其他写入。

**结论：Compose 项目列表和容器日志 HTTP 快照已有独立只读实现。** iOS App 通过真实 FN Connect 登录后两次成功读取测试容器的空日志。实时 WebSocket 日志仍需单独验证。NAS 系统事件日志与容器输出来自不同接口。

## 来源、许可与证据强度

本轮固定以下提交，避免后续主分支变化混淆证据。两者均为非官方客户端，不能据此宣称所有 fnOS 版本兼容。

| 项目 | 固定提交 | 许可 |
| --- | --- | --- |
| Timandes/pyfnos | `11d5b9e9042fce948d5bd87b9da6111013661ce8` | [Apache-2.0](https://github.com/Timandes/pyfnos/blob/11d5b9e9042fce948d5bd87b9da6111013661ce8/LICENSE) |
| Timandes/fnos-ts-client | `b7b51eae513700f7ecbbb9dad16ab3c2bd39c966` | [Apache-2.0](https://github.com/Timandes/fnos-ts-client/blob/b7b51eae513700f7ecbbb9dad16ab3c2bd39c966/LICENSE) |

直接核对的文件：

- [Python DockerManager](https://github.com/Timandes/pyfnos/blob/11d5b9e9042fce948d5bd87b9da6111013661ce8/fnos/docker_manager.py)：请求实现与 Compose 响应示例。
- [Python Compose 集成测试](https://github.com/Timandes/pyfnos/blob/11d5b9e9042fce948d5bd87b9da6111013661ce8/tests/test_dockermgr_compose_list.py)：定义预期字段、类型以及可省略的计数项。本轮未运行；测试文件存在并不证明目标设备通过。
- [TypeScript DockerManager](https://github.com/Timandes/fnos-ts-client/blob/b7b51eae513700f7ecbbb9dad16ab3c2bd39c966/src/docker_manager.ts)：再次确认 Compose 端点及空业务请求体，但返回类型为 `any`，不提供额外模式保证。
- [Python 客户端请求与分发](https://github.com/Timandes/pyfnos/blob/11d5b9e9042fce948d5bd87b9da6111013661ce8/fnos/client.py)：请求签名、请求 ID、响应与超时处理。
- [Python EventLogger](https://github.com/Timandes/pyfnos/blob/11d5b9e9042fce948d5bd87b9da6111013661ce8/fnos/event_logger.py)、[事件日志测试](https://github.com/Timandes/pyfnos/blob/11d5b9e9042fce948d5bd87b9da6111013661ce8/tests/test_eventlogger_common_list.py)、[TypeScript EventLogger](https://github.com/Timandes/fnos-ts-client/blob/b7b51eae513700f7ecbbb9dad16ab3c2bd39c966/src/event_logger.ts)：用于明确系统事件日志与容器日志的区别。

这里只记录协议事实和独立实现约束，不复制上游功能代码。上游两个 SDK 由同一作者维护，属于交叉核对，不等于两个独立实机兼容来源。

## 公共传输与错误处理

Compose 等主通道请求沿用现有 FnOSKit 已实现的认证及签名传输：连接 `/websocket?type=main`，业务对象补充 `req` 与唯一 `reqid`，序列化为 JSON；以登录后解密得到的 secret 对实际 JSON 字节计算 HMAC-SHA256，Base64 签名直接前置于 JSON 字符串。容器列表的流式例外见文末；独立日志通道不适用本段。

响应必须按 `reqid` 匹配，并检查 `result == "succ"`。源码中的 `request_payload_with_response` 返回匹配的原始信封，未为每个普通请求自动检查业务成功；不能直接把“SDK 方法返回”视为成功。现有 FnOSKit 的显式成功校验应继续保留。

- 失败信封 `result: "fail"` 不能被解码成空列表；若有 `errno`，保留数字错误码用于诊断。
- 此次源码没有为 Compose 或容器日志给出完整错误码表。不能把任意错误码硬编码为“没有项目”“Docker 未安装”或“需要管理员”。
- 缺失 `rsp`、错误类型与明确的空数组必须区分。
- Python 方法的 `timeout=10.0`、TypeScript 的 `timeout=10000` 是客户端等待参数，不是请求字段，也不是服务端超时承诺。当前工程可以继续使用自身统一的请求超时。
- 上游接收器有把无 `reqid` 消息交给第一个等待请求的回退；本工程不采用该行为，避免推送或心跳被误认作查询响应。
- 超时、断线和取消使用现有连接失败流程；本阶段不添加透明重连或自动重放写操作。

## Compose 项目列表

### 请求

两个 SDK 都调用 `appcgi.dockermgr.composeList`，业务 payload 为 `{}`，没有发现分页、排序或筛选参数。

以下仅为独立编写的请求形态示例；真实发送还需上述签名：

```json
{"req":"appcgi.dockermgr.composeList","reqid":"synthetic-request-id"}
```

不附带项目详情、YAML 原文或文件读取请求。不能因为返回 `ConfigFiles` 就自动读取这些路径。

### 响应形态

Python 方法示例及其集成测试一致使用 **顶层 `rsp` 数组**，不是群晖 UUID 键控字典，也不是 `data.projects`。

| 路径 | 源码支持的类型 | 限制 / 使用建议 |
| --- | --- | --- |
| `result` | 字符串 | 成功必须为 `succ` |
| `reqid` | 字符串 | 必须匹配本次请求 |
| `rsp` | 非空项目时为数组 | `[]` 可表达无项目；原生前端补充证据允许成功信封缺失或 null 表示空项目，见下文 |
| `rsp[].Name` | 字符串 | 项目名；没有独立 UUID 字段的证据 |
| `rsp[].Status` | 字符串 | 示例为 `ready`；未定义完整枚举，也未证实 `ready` 等于全部容器运行 |
| `rsp[].Created` | 整数 | 示例为 13 位，可能为毫秒时间戳，但未获单位的明确保证；先保留整数，不直接转换展示 |
| `rsp[].ConfigFiles` | 字符串 | 示例为一个配置文件路径；未证实多文件的分隔规则，不能拆分猜测 |
| `rsp[].Folder` | 字符串 | 示例是无开头斜杠的路径；不得自动修正成绝对路径或用于文件操作 |
| `rsp[].Containers` | 对象 | 统计集合，不是容器 ID 数组 |
| `rsp[].Containers.total` | 整数 | 上游测试要求存在 |
| `rsp[].Containers.running` | 可选整数 | 上游测试允许不存在；本地宜显示未知或不展示，不伪造确定值 |
| `rsp[].Containers.exited` | 可选整数 | 上游测试允许存在，不是所有状态的穷举 |

以下为脱敏合成示例，**不是当前用户 NAS 返回值**：

```json
{
  "reqid": "synthetic-request-id",
  "result": "succ",
  "rsp": [{
    "Created": 1770000000000,
    "Name": "synthetic-project",
    "ConfigFiles": "test/docker/synthetic-project/compose.yaml",
    "Folder": "test/docker/synthetic-project",
    "Status": "ready",
    "Containers": {"total": 1, "running": 1}
  }]
}
```

初次只读展示只需 Name、原始 Status 和确实存在的计数。上游没有证明 Name 跨目录唯一、路径跨升级稳定或排序固定；不要据此建立永久项目身份或后续写入定位规则。本阶段也不需要为此新增 UUID。

### 2026-11-14：原生 Compose 空列表响应补充

同一目标 Docker 公开前端资源（SHA-256 见下文）中，Compose 列表使用普通的 query 方法，等待回复后取 rsp，缺失或空值时显示空数组。它没有使用容器列表的 createObservableQuery 或逐帧累积逻辑。因此不把 Compose 改成流式收集。

独立实现继续先验证 reqid 和 result=succ，仅对成功信封中的 rsp 缺失或 null 返回空项目列表；数组照常严格解码，数字、布尔、字符串、对象等错误类型仍拒绝。失败信封不得被空列表处理吞掉。原生 JavaScript 的宽泛假值回退不照搬到类型校验。

本地合成测试覆盖成功缺失/null、重复查询保持会话、业务失败缺失/null、错误类型和既有非空字段解析。用户设备实际读取项目曾报格式错误，但尚未取得该次响应的字段形态；上述修复有原生调用证据支持，仍需新版在设备上重新读取验收，不能直接宣称已证明本次错误根因。

## 日志：系统事件接口不等于容器输出

此次读取的两个 SDK 的 DockerManager 都没有容器日志方法。仓库中有 EventLogger，但其 `appcgi.eventlogger.common.list` 示例为登录事件，不是容器 stdout/stderr。

| 项目 | 系统事件日志的已知事实 |
| --- | --- |
| 请求 | `appcgi.eventlogger.common.list`，业务 payload `{}` |
| 响应容器 | 顶层 `data` 对象，而非 Compose 的 `rsp` 数组 |
| 总数与条目 | `data.total` 整数、`data.rows` 数组 |
| 单条字段 | `level/module/id/eventtm` 为整数，`username/content` 为字符串 |
| 枚举与时间 | level/module 枚举未说明；eventtm 示例为十位正整数，单位未在这里得到明确承诺 |
| 筛选和分页 | 当前方法未提供参数，不说明服务端无分页或无限返回 |

**不把这个接口接到“容器日志”页面，也不额外读取系统审计记录。** 系统事件可能含用户名和来源地址，读取它不能证明容器日志可用。

初次 SDK 研究无法确认容器日志协议；下面的原生前端证据补充了端点与跟踪参数，但仍不足以实现本阶段的有限只读日志。

### 2026-11-14：原生容器日志协议事实

只读分析此前取得的目标设备公开静态资源，没有复制供应商实现。Docker 入口资源为 `assets/index-CuFUDqQS.js`，SHA-256：`ea97342de8bc533c1e4fbbc5b3c35f41e3f0c89b1cf90bfb71c628d6ae7c3113`；配套主前端资源本地副本 SHA-256：`e389859325213e39556d291ae1e7a5a79e18e92aab84c3aad53cb0b0ff43b9d6`。此处不记录设备地址、Cookie、令牌或真实日志。

| 项目 | 原生源码中已确认的行为 | 证据边界 |
| --- | --- | --- |
| 路径和传输 | 与管理页面同源的独立 `/docker/logs` WebSocket，随页面协议选择 WS/WSS | 不使用主 `/websocket?type=main`，不能套用主通道 HMAC/reqid |
| 查询参数 | `container` 为容器 ID；原生请求包含 `follow=true`、`tail=5000` | 只证明这组跟踪参数；未证实 `follow=false`、其他 tail 值、时间范围或分页 |
| 接收数据 | 页面把每次消息的 data 交给 TextDecoder，然后写入终端显示组件 | 未见 JSON 信封或 stdout/stderr 标签；未取得真实帧，不能承诺帧与行的对应关系、UTF-8 分片或 ANSI 规则 |
| 连接生命周期 | 页面卸载关闭日志 socket；打开后还发送终端尺寸控制数据 | 源码未见“5000 行已完整返回”的终态标记；尺寸数据是否必要尚未验证，不能将其扩展为终端输入能力 |
| HTTP 分支 | 组件有 `GET /docker/logs?container=<id>`，仅在 HTTP 200 时按文本读取 | 分支选择依赖 running；当前导出路由实际传入 running=true，不能证明该 HTTP 分支在当前页面可达或适合作为有限快照 |
| 认证上下文 | 日志组件不显式附加 token/header；主前端同时包含 legacy 的 `fnos-token` Cookie 路径与 ticket-cookie 路径 | 浏览器可自动带同源 Cookie；不能据此认定 App 现有主 WebSocket 会话已能认证独立日志连接 |

主前端的 ticket-cookie 路径还涉及 `/app/ticket` 与 `/app/token`，但本次没有调用这些接口。当前 FnOSClient 的登录会话保留签名 secret，未为 HTTP/日志通道保存 token 或建立 Cookie 会话；不为尝试日志接口而扩大保存凭据，也不复制用户浏览器 Cookie。

再次核对保存的主前端资源，确认其中的 legacy 登录分支把服务端登录返回的 token 写入 `fnos-token` 同源会话 Cookie，ticket-cookie 分支则通过 `/app/ticket` 建立 Cookie 会话。这说明原生界面有独立于签名 WebSocket 的 HTTP 认证状态。当前仍缺 App 登录后的真实日志握手和帧验证，尚未接入。

### 尚缺证据与下一次最小取证

1. **独立通道认证**：需要明确当前设备使用的认证模式，以及日志握手/HTTP 请求所需凭据种类和名称、会话失效后的状态码或关闭事件。仅记录头名/类型和状态，不记录凭据值；不能猜测 `Authorization: Bearer` 或复用 HMAC。
2. **有限读取契约**：需要确认只读历史快照的实际请求及完成条件。原生 `follow=true` 会继续订阅；不能用等待一段时间或收到第一帧冒充完整快照，也不能推断 HTTP 支持 WebSocket 的 tail/follow 参数。
3. **数据与错误语义**：需要在获授权、已有的专用测试容器上，用已知合成输出核对文本/二进制帧、跨帧 UTF-8、空日志、stdout/stderr/时间字段、权限失败、容器不存在和断线的表现。真实业务日志不进入共享诊断文件。
4. **本地资源边界**：认证和快照契约明确后，再实现总超时、响应字节/行上限、取消关闭专属连接和会话清理测试；这些客户端限制不能代替服务端完成标记。

下一次先在用户已授权的原生日志页面观察网络请求与帧的结构、状态和结束事件，必要时查对应公开资源中可达的有限读取调用。当前设备没有容器，不能据此验证非空日志，也不为取证自动创建/启动容器。不扫描 NAS、不尝试猜测端点、不执行写入；`containerLogs`、Docker Engine 参数和群晖 `Container.Log` 均不可充当替代证据。

## 下一步验证与完成边界

Compose 的请求、解码及失败清理已通过本地合成测试；这些结果不是设备兼容或非空数据验收。继续验证时保持以下边界：

- Compose 请求测试：只发一次 `composeList`，不产生读文件或写入请求，使用现有签名和请求 ID 校验。
- 解码测试：非空 `rsp`、空 `rsp:[]`、缺失 `rsp`、错误字段类型、业务失败必须分别处理；未知 Status 保留原值；省略 running/exited 不崩溃，也不伪造计数。
- 实机列表：核对页面可见项目名、状态和统计；若设备没有项目，只能确认空列表，不可宣称非空模式通过，也不为测试自行创建项目。
- 容器日志：先获取上述协议缺口证据，再编写请求与解析测试；无证据前保持未实现，不用占位日志或事件日志冒充。
- 留存证据只记录系统版本、连接通道、结构、数量和核对结果；路径、项目名、用户名、原始日志和会话信息不进入共享诊断文件。

2026-11-14 本次日志研究只更新本文档，未新增猜测的日志接口，未运行需要设备的上游测试，未发出 NAS 请求。App 中飞牛日志继续保持未支持状态。

### 2026-11-14 App 读取日志快照及验收

App 使用本次正常登录返回的短期令牌，通过同源的 `GET /docker/logs?container=<id>` 读取 `text/plain`。令牌仅随内存会话保留。请求拒绝重定向，读取上限 1 MiB，最多显示 500 行，触及上限时标记截断。按原顺序展示，保留空行。App 可手动刷新和搜索，HTTP 日志错误单独反馈，管理会话可以继续使用。

通过已保存的 FN Connect 登录真实飞牛，运行中的专用测试容器两次读取均成功返回空快照。随后在用户授权的临时 BusyBox 容器上读到 2 条测试正文，搜索可匹配其中一条。临时容器已移除。独立 WebSocket 实时追踪和其他固件的会话兼容性仍待验证。

### 2026-11-14 App 实时订阅

使用当前登录会话的内存令牌订阅同源 `/docker/logs` WebSocket，沿用原生客户端的 `follow=true&tail=5000` 参数。连接拒绝重定向，仅接收数据。客户端按行拼接分片，以纯文本显示，不推断时间和输出流；最近 500 行可搜索。点停止、离开页面、App 进入后台或换会话时结束订阅。HTTP 快照仍可手动读取。

## 2026-11-14：目标设备容器列表流式协议补充

在用户授权的目标设备上，沿公开HTML引用读取原生Docker前端（未登录、未读取会话或业务数据），得到比旧SDK示例更完整的调用行为。仅用于协议事实研究，未复制原生实现。

证据资源：Docker入口引用 `assets/index-CuFUDqQS.js`，SHA-256 为 `ea97342de8bc533c1e4fbbc5b3c35f41e3f0c89b1cf90bfb71c628d6ae7c3113`。资源对应本次目标设备，不能推定所有fnOS版本相同。

- `appcgi.dockermgr.containerList` 使用可观察查询，可能返回多条响应。原生列表逻辑累积每条消息里的 `rsp` 数组，收到 `result:succ` 后才完成。
- 成功终帧可以不包含 `rsp`；不能要求每条消息都有完整列表，也不能把第一条匹配回复当成最终结果。
- 主页面WebSocket按 `reqid` 分发消息，并将 `doing` 作为非终态。无关通知不属于当前列表。
- 用户诊断截图显示：已通过成功信封检查，`reqid` 为字符串，但 `rsp` 与 `data` 缺失。用户同时明确确认原生Docker目前没有容器。这支持“无数据帧，只有成功终帧”表示空列表。
- 旧SDK的单帧非空示例不覆盖上述流式协议，不能继续作为完整传输规范。

独立实现应仅为容器列表启用流收集，保留其他请求的单响应处理。只在匹配请求的明确成功终态后发布完整数组；错误、断开、取消、坏类型、超限或无终态超时都应丢弃部分结果。总超时不随进度续期；累计匹配响应字节须有上限，单帧大小上限不足以约束流式内存。

该补充不证明容器创建、启停或非空列表已经实机通过。
