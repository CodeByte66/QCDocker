# 群晖只读日志与项目列表接口证据

核对日期：2026-11-13。

本文只记录公开客户端源码和响应示例支持的只读协议事实，供独立实现使用。**本文两个接口尚未在目标 NAS 上实机验证**，也未读取该设备的日志或项目配置。主线程已观察的目标环境为 DS224+、DSM 7.4.1-90080 Update 1、Container Manager 24.0.2-1707；该环境信息不构成接口兼容性证明。

范围限于容器日志和 Compose 项目列表；不读取 Compose 原文、环境变量或完整项目详情，不涉及创建、部署或其他写入。

## 来源和许可

- [ryantenney/synodock 日志请求与模型](https://github.com/ryantenney/synodock/blob/main/internal/dsm/client.go)：`ContainerLogs`、`LogEntry`、`LogPage`，固定 WebAPI v1。
- [ryantenney/synodock 项目列表与模型](https://github.com/ryantenney/synodock/blob/main/internal/dsm/project.go)：`Projects`、`Project`，固定 WebAPI v1。
- [synodock MIT 许可证](https://github.com/ryantenney/synodock/blob/main/LICENSE)。
- [N4S4/synology-api Docker API](https://github.com/N4S4/synology-api/blob/master/synology_api/docker_api.py)：`get_logs`、`list_projects` 及响应示例；版本取 API 发现返回的 `maxVersion`。
- [N4S4 MIT 许可证](https://github.com/N4S4/synology-api/blob/master/LICENSE.txt)。
- [DSContainerManager 请求行为参考](https://github.com/bystritskiy/DSContainerManager/blob/main/DSContainerManager/Core/Clients/SynologyAPILive.swift)、[其项目模型](https://github.com/bystritskiy/DSContainerManager/blob/main/DSContainerManager/Core/Models/ProjectModels.swift)：只观察调用与解码行为。核对时 GitHub 仓库元数据未识别许可证；不复制其代码，核心协议以下述 MIT 来源为依据。

这些是客户端项目的直接源码，**不是 Synology 官方公开接口规范**。链接跟随主分支，未来可能变化。

## 公共调用约定

沿用项目已经验证的会话与请求封装，并优先使用 API 发现返回的路径；参考客户端通常请求 `webapi/entry.cgi`。不得另行提取浏览器会话。诊断输出不得记录会话标识、令牌、完整请求 URL 或原始业务日志。

两个接口均采用标准响应信封：`success` 为布尔值，成功数据位于 `data`；失败应按当前客户端规则读取 `error.code`。HTTP 成功不等于 API 成功。`success:false` 或无法识别的成功数据结构不得转换为“空列表”。

下文用 `JSON(string)` 表示把字符串序列化成 JSON 字符串后，再作为表单字段值编码。例如容器名 `qcdocker-test` 对应字段内容 `"qcdocker-test"`（含双引号）。这与把整个请求序列化成 JSON 请求体不同。

## 容器日志

### 最小请求

synodock 的 `ContainerLogs` 支持如下请求；其通用调用器使用 POST。N4S4 的 `get_logs` 也显式使用 POST。

| 参数 | 类型 / 编码 | 本轮读取建议 | 证据 |
| --- | --- | --- | --- |
| `api` | 普通字符串 | `SYNO.Docker.Container.Log` | 两个 MIT 来源 |
| `version` | 十进制整数文本 | `1` | synodock 固定 v1 |
| `method` | 普通字符串 | `get` | 两个 MIT 来源 |
| `name` | `JSON(string)` | 专用测试容器名称 | synodock；按名称，不是容器 ID |
| `offset` | 十进制整数文本 | `0` | synodock 分页参数 |
| `limit` | 十进制整数文本 | `100` | synodock 接受调用者指定值；100 是本地建议，非服务端默认 |
| `sort_dir` | `JSON(string)` | `DESC` | synodock 支持 `ASC` / `DESC` |
| `keyword` | `JSON(string)` | 空字符串 | synodock |

N4S4 还提供 `from`、`to`、`level` 可选筛选；DSContainerManager 将它们设为空字符串，并使用普通字符串查询参数调用 v1。synodock 的最小请求不传这三项，故本轮不将其视为必填，也不声称掌握日期筛选格式或语义。两种字符串编码方式能否在目标设备上等价，需要实测；实现应保持同一已验证封装，不盲目重试多种变体。

### 响应字段与示例

| 路径 | 已观察类型 | 用途与限制 |
| --- | --- | --- |
| `data.logs` | 对象数组 | 日志条目；正常空日志为 `[]` |
| `data.logs[].created` | 字符串 | N4S4 示例为 `2025-06-15T10:38:55.869358659Z`；ISO 8601 UTC，含 9 位小数 |
| `data.logs[].stream` | 字符串 | 示例为 `stderr`；模型也用于 `stdout`，未知值应保留或显示未知 |
| `data.logs[].text` | 字符串 | 日志正文，不保证无敏感信息，不写入诊断报告 |
| `data.logs[].docid` | 字符串 | N4S4 示例为 `"1"`；synodock 不依赖，建议可选；未证实跨轮询唯一或稳定 |
| `data.total` | 整数 | synodock 与 N4S4 均读取 / 展示；具体跨轮询一致性未证实 |
| `data.offset` | 整数 | N4S4 示例提供；synodock 不依赖，可选 |
| `data.limit` | 整数 | N4S4 示例提供；synodock 不依赖，可选 |

以下为按已观察形态编写的脱敏示例，不是目标 NAS 返回值：

```json
{
  "success": true,
  "data": {
    "logs": [{
      "created": "2025-06-15T10:38:55.869358659Z",
      "docid": "1",
      "stream": "stdout",
      "text": "synthetic test message"
    }],
    "offset": 0,
    "limit": 100,
    "total": 1
  }
}
```

最小 UI 只需要时间、输出流和正文。时间解析失败时保留原始字符串，不伪造为当前时间；没有取得数字时间戳的必要兼容证据。DSContainerManager 的 `log`、平铺字符串及其他时间字段回退属于其兼容策略，本轮不将它们作为目标设备已知协议。

### 分页边界

`DESC` 表示优先读取最近日志。来源没有保证 offset 分页是稳定快照；新日志进入时，翻页可能产生重复或跳动。`docid` 的稳定性、服务端最大 limit、日期筛选语义及空日志响应完整形态尚待实机确认。不得将一次分页读取标注为持续追踪或保证完整导出。

## Compose 项目列表

### 最小请求

| 参数 | 类型 / 编码 | 值 |
| --- | --- | --- |
| `api` | 普通字符串 | `SYNO.Docker.Project` |
| `version` | 十进制整数文本 | `1` |
| `method` | 普通字符串 | `list` |

synodock 不传额外参数，返回 `data` 的 UUID 键控字典。N4S4 也只传版本与 method；DSContainerManager 额外传 `limit=-1`、`offset=0`，不能据此认定这两项必填。

### 最小显示字段

| 路径 | 已观察类型 | UI 用途 |
| --- | --- | --- |
| `data` | 对象，键为项目 UUID | 正常空列表可为 `{}`；不是默认假设的 `projects` 数组 |
| `data[uuid].id` | 字符串 | 项目身份；N4S4 示例与外层键相同 |
| `data[uuid].name` | 字符串 | 项目名称 |
| `data[uuid].status` | 字符串 | 原始状态；N4S4 示例有 `RUNNING`、`STOPPED`；synodock 另处理 `WARNING` |
| `data[uuid].containerIds` | 字符串数组 | 可选展示容器数量；注意 camelCase |

建议列表首版仅显示 `name`、`status`，以 `id` 作为稳定身份；`containerIds` 存在时再显示容器数量，缺失时不误报为 0。状态集合不是完整枚举，未知值不能直接解码失败或改成“已停止”。

其他有来源证据的字段包括 `path`、`share_path`（字符串）、`services`（数组）、`version`（整数）。最小 UI 不需要展示路径或服务门户。项目数据中的 `version:2` 与请求的 WebAPI `version:1` 含义不同。

以下是脱敏结构示例，不是目标 NAS 返回值：

```json
{
  "success": true,
  "data": {
    "00000000-0000-4000-8000-000000000001": {
      "id": "00000000-0000-4000-8000-000000000001",
      "name": "synthetic-project",
      "status": "STOPPED",
      "containerIds": ["synthetic-container-id"],
      "services": [],
      "version": 2
    }
  }
}
```

N4S4 的 `services` 示例是 DSM reverse proxy / service portal 描述，不能用其长度充当 Compose 服务数。DSContainerManager 模型使用的 `container_ids` 与 MIT 示例的 `containerIds` 不一致，不沿用该映射。该参考模型支持其他列表包装，不代表这些包装已在目标版本出现；本轮不靠静默空列表掩盖未知响应。

列表不提供 Compose 原文。后续实现不得为了列表显示附带调用 `Project.get` 或读取原文配置。

## 当前实现与模拟验证（2026-11-14）

`SynologyClient.logs(containerName:offset:limit:)` 与 `projects()` 已实现。它们复用 API 发现、POST 表单封装、`X-SYNO-TOKEN` 请求头与会话失效处理。仅当发现结果声明 `requestFormat=JSON` 时对字符串做 JSON 编码；没有该声明时沿用普通表单值。调用版本固定为发现范围内的 v1，不擅自尝试未知版本。

日志 offset 必须非负，limit 限制为 1...500，默认 100；500 是客户端边界，**不是已验证的服务端上限**。模型原样保存 `created/stream/text`，不执行时间转换，不将未知 stream 替换为已知值。`docid` 可选，不能作为已验证稳定的列表标识。

项目按 UUID 键控字典严格解码，检查外层键为 UUID 且与 `id` 完全一致，按名称再按 ID 排序。未知 status 原样保存，`containerIds=nil` 与空数组含义不同；缺失时 UI 不应显示“0 个容器”。这些严格检查是当前客户端的兼容性边界，实机返回其他包装时会报告坏响应，不会静默隐藏项目。

同一客户端有单操作锁。调用者应串行读取容器、项目与日志，并等待当前操作结束后再注销；并发调用会返回 `operationInProgress`，不会排队。API 会话拒绝会清除本地会话，调用者须显式重新登录，不自动重发。HTTP / API 错误、必需字段缺失或类型错误均抛出错误；坏响应与真实空态区分。

2026-11-14 复核实际调用链及现有来源文档后，运行 `swift test --filter SynologyKitTests`：**29 个测试通过**（含参数化用例），全部使用本地模拟传输。只读专项断言位于 `Tests/SynologyKitTests/ReadOnlyInterfaceTests.swift`，操作锁与会话清理回归断言位于 `Tests/SynologyKitTests/SynologyClientTests.swift`。这不证明真实 NAS、iPhone UI 或远程通道兼容性。

## 验证断言与剩余验收

以下第 1—4 项已有模拟层覆盖，第 5—7 项仍待真实设备 / 通道验收；UI 表现需要应用层另行验证：

1. 请求封装：API 与 method 精确匹配上述只读接口，版本为已发现支持范围内的 v1；容器名按当前封装正确编码；不追加项目详情请求。日志 offset 非负、limit 为有限正整数。
2. 成功日志：能将上述 ISO 8601 纳秒小数字符串解码并完整保留；正文与 stream 保真，缺失可选 `docid/offset/limit` 不影响模型读取；未知 stream 和不可解析时间不被捏造为已知值。
3. 空值与错误分离：`logs:[]`、项目 `data:{}` 分别显示空态；`success:false`、缺失必要数据或字段类型错误显示真实失败，不能静默变为空态。
4. 项目解码：按 UUID 字典读取 `id/name/status`，使用 `containerIds`；未知 status 保留；不将 `services` 当 Compose 容器或服务数。
5. 实机日志：使用已授权专用测试容器产生一条无敏感内容的标记，确认读取到相同正文与输出流；再验证分页边界。只记录结构、数量和匹配结果，不保存原始业务日志。
6. 实机项目：若设备无项目，最多确认空列表和权限 / 版本可用；不能据此宣称非空项目模型已验收。非空验收等待既有授权测试项目，不能为验证列表自行创建项目。
7. 两项实机检查均分别记录地址直连 / 远程通道与错误阶段；模拟响应、构建通过和另一版本客户端证据不代替实机验收。
