# 群晖镜像接口：证据与实现边界

核对日期：2026-11-14。本轮未访问认证 NAS、未发起真实镜像拉取。实现依据公开协议用法，**尚未完成目标 DSM / Container Manager 的镜像列表及拉取验收**。

## 来源核对

- [MIT synodock：Image 模型和 Images](https://github.com/ryantenney/synodock/blob/main/internal/dsm/client.go)：`SYNO.Docker.Image.list` v1，`limit=-1,offset=0,show_dsm=false`，`data.images`。
- [MIT N4S4：downloaded_images](https://github.com/N4S4/synology-api/blob/master/synology_api/docker_api.py)：同名接口的响应示例，包含 `id/repository/tags/size/created`。该库另有 `pull` 方法，但没有完整异步完成链，本实现不使用它。
- [MIT synodock：ImagePull](https://github.com/ryantenney/synodock/blob/main/internal/dsm/images.go)：v1 `pull_start` 返回 `data.task_id`；v1 `pull_status` 读取 `data.finished`。
- [MIT synodock：Docker API adapter 的 pull](https://github.com/ryantenney/synodock/blob/main/internal/dockerapi/adapter.go)：补充检查任务数据内 `error/errors`，优先于 `finished`；其 Docker Hub 分支将 `registry/username/password` 都设为空字符串。
- 许可证：[synodock MIT](https://github.com/ryantenney/synodock/blob/main/LICENSE)、[N4S4 MIT](https://github.com/N4S4/synology-api/blob/master/LICENSE.txt)。本项目独立编写 Swift 实现，不复制 DSContainerManager 源码。
- [DSContainerManager 行为参考](https://github.com/bystritskiy/DSContainerManager/blob/main/DSContainerManager/Core/Clients/SynologyAPILive.swift)：本次所查主分支请求实现未发现 Image / Registry / pull 调用，不能作为镜像协议证据。此前仓库元数据未识别许可证，仅作行为参考。
- [Synology 官方 Container Manager 产品说明](https://www.synology.com/en-global/dsm/packages/ContainerManager)及[官方镜像下载故障说明](https://kb.synology.com/en-eu/DSM/tutorial/Why_cant_I_pull_docker_images)：可确认产品具有仓库下载能力，但没有提供上述私有 WebAPI 的参数或响应规范。不能以产品能力说明替代接口契约。

现有 `private/synology-api-discovery.json` 是一次**未认证**的 API.Info 成功响应，没有 `SYNO.Docker.Image` 或 `SYNO.Docker.Registry` 条目。不能把“未列出”解释为已安装设备不支持，也不能据此声称版本兼容。客户端登录后的正常发现会请求 `SYNO.Docker.Image`，使用返回的安全相对路径，并要求 v1 位于其 minVersion/maxVersion 范围内。

以上公共源码链接跟随主分支，可能变化。接口事实来自客户端直接源码，不是 Synology 官方公开 Docker WebAPI 文档。

## 公开 Swift 接口

```swift
func images() async throws -> [SynologyImage]
func startImagePull(repository: String, tag: String = "latest") async throws -> SynologyImagePullTask
func imagePullStatus(taskID: String) async throws -> SynologyImagePullStatus
```

- `SynologyImage`：`id: String`、`repository: String`、`tags: [String]`、`size: Int64?`（字节）、`created: Int64?`（Unix 秒）。保持原始镜像 ID；同一 ID 可能对应不同仓库标签，展示层应按 ID 合并标签，或采用包含仓库的行身份。
- `SynologyImagePullTask`：`taskID: String`，解码键为 `task_id`。非空 ID 才代表拿到可查询任务，**不代表下载完成**。
- `SynologyImagePullStatus`：`running` / `finished` / `failed`。没有凭空生成进度百分比。

所有模型为公开 `Sendable/Codable/Equatable`；客户端复用已有操作锁、发现、CSRF、POST 编码与错误处理。没有自动任务轮询、自动重登录或自动重新拉取。

## 最小请求及返回

共用 `api=SYNO.Docker.Image,version=1`，路径来自 API 发现。字符串按照发现的 `requestFormat` 编码；若声明 JSON，则字符串编码为 JSON 字符串，整数仍为数字，`show_dsm` 仍为布尔值。会话仅放表单，CSRF 使用 `X-SYNO-TOKEN`；不把凭据放 URL。

| 操作 | method | 额外参数 | 成功数据 |
| --- | --- | --- | --- |
| 已下载镜像 | `list` | `limit=-1,offset=0,show_dsm=false` | `images` 对象数组 |
| 提交一次拉取 | `pull_start` | `repository,tag,registry="",username="",password=""` | 非空 `task_id` 字符串 |
| 查询一次任务 | `pull_status` | `task_id` 字符串 | `finished` 布尔，或 `error/errors` 失败信号 |

脱敏示例（模拟数据，非目标设备返回）：

```json
{"success":true,"data":{"images":[{"id":"sha256:synthetic","repository":"alpine","tags":["3.20"],"size":8000000,"created":1745034718}]}}
```

```json
{"success":true,"data":{"task_id":"synthetic-task"}}
```

```json
{"success":true,"data":{"finished":false}}
```

```json
{"success":true,"data":{"finished":true,"errors":[{"code":123}]}}
```

最后一个示例必须识别为 `failed`，不能因 finished 为 true 判定成功。`error/errors` 中 null、false、0、空字符串、空数组、空对象视为没有失败信号；其余非空 JSON 值优先作为失败。原始错误内容不放进公开模型或诊断，防止内部地址、凭据进入 UI 或日志。若没有失败信号，`finished` 必须存在且是布尔；未知响应报 `malformedResponse`，不当作进行中或完成。

## 输入与写入边界

首版只接受仓库名或 `namespace/repository` 与独立 tag，不接受 URL、digest、内嵌 tag、私有仓库主机名、仓库认证。repository 为小写 ASCII 路径组件，最多两段、255 字节；tag 为 1...128 个 ASCII 字符，采用字母 / 数字 / 下划线开头，其后允许点和连字符。非法输入在发请求前返回 `invalidParameter`。

空 `registry` 是上述 MIT adapter 已使用的参数，本实现不修改 NAS 的仓库设置。UI 应表述为“从 NAS 默认镜像仓库拉取”；**没有目标设备证据证明自定义默认仓库环境下一定仍是 Docker Hub**。私有仓库与登录配置留待独立取证。

拉取只下载镜像，不会创建容器、安装应用、修改已有容器或更新 Compose。完成任务后仍需刷新镜像列表核对目标 repository/tag；不能把 finished 直接写成“应用已安装并运行”。

## 失败、断线与后续恢复

1. 外层 `success=false` 按当前客户端规则抛出 API 业务错误；会话拒绝保留 API / method / code 并清除本地会话。
2. 提交时网络中断、HTTP 异常或成功数据无法解码，返回 `imagePullSubmissionUncertain`。任务可能已经在服务器运行；库不会重放 `pull_start`，调用者也不得把“重试”直接绑定到再次提交。
3. 已获取 taskID 后，查询错误不意味着 NAS 任务取消。调用者应保留 taskID；必要时显式重新登录后继续只读查询同一任务，或通过 NAS 页面核对。
4. 没有获得 taskID 的不确定提交只能先核对服务器任务 / 镜像列表；本轮没有实现按镜像查找任务的端点，也没有声称可自动恢复未知任务。
5. `failed` 是已观察到任务失败信号；业务拒绝、网络不确定和解码失败都不能被降级为成功。库不调用全局 Docker 日志“猜”本任务失败原因，避免误归因。
6. 任务模型可编码，便于调用方保存恢复所需信息，但本库不负责跨启动持久化；上层尚未持久化前，不能承诺重启 App 后继续追踪。

## 验证状态

模拟测试覆盖列表编码 / 空态 / 坏字段、提交与查询分别单次发送、任务内失败优先、外层拒绝、未确认提交不重放、输入边界、发现版本限制、CSRF 和操作锁。真实 NAS 列表、真实下载成功与失败、默认仓库行为、任务保留时长、断线重连查询及 iPhone UI 仍待授权验收。

2026-11-14：`swift test --filter SynologyKitTests` 最终 **42 个测试通过**（含参数化用例）。首轮发现测试以 JSON 字符串字面量比较带斜杠的仓库名，误把合法的 `\/` 转义当成协议差异；已改为 JSON 解码后的值断言，并完成整组复跑。没有为通过测试改变请求协议。

## Compose 输入后创建并运行：追加证据与缺口

此节回应“输入 Compose 参数后让容器实际运行”的下一阶段需求，**未增加 Compose 写入 API，也未向 NAS 发送创建或部署请求**。

直接来源：[synodock ProjectCreate / CreateProject / ProjectStream](https://github.com/ryantenney/synodock/blob/main/internal/dsm/project.go)、[其 CLI projectCreate / projectRun](https://github.com/ryantenney/synodock/blob/main/project.go)、[CLI up / build 命令定义](https://github.com/ryantenney/synodock/blob/main/cli.go)、[N4S4 create_project / build_project](https://github.com/N4S4/synology-api/blob/master/synology_api/docker_api.py)。[Synology 官方 Project 帮助页](https://kb.synology.com/en-global/DSM/help/ContainerManager/docker_project?version=7)在本次工具读取中仅返回页面外壳，未取得可用于补足协议的内容。

### 已有足够直接来源的事实

| 阶段 | 已观察调用 | 能证明什么 |
| --- | --- | --- |
| 创建项目记录与 Compose 文件 | `SYNO.Docker.Project.create`，synodock 固定 v1；`name`、`share_path`、`content` 为 JSON 字符串，`enable_service_portal=false` 为布尔 | 支持项目名、NAS共享文件夹路径、Compose YAML原文；创建返回项目对象 / ID |
| 启动新项目 | synodock 将 CLI `up/build` 映射到 `SYNO.Docker.Project.build_stream` v1，`id` 为 JSON 字符串 | 与创建是两个阶段，不是 create 成功就运行 |
| 读取部署输出 | `build_stream` 返回逐行内容，可含 `data:` 前缀、JSON 字符串或 `success:false` 错误对象 | 不能沿用本库“整段响应是一个JSON信封”的传输路径 |
| 结束判定 | synodock 从文本读取 `Exit Code: N`，流结束时必须已经见到该标志 | 退出码非0是部署失败；连接断开 / EOF没有退出码是未确认完成，而不是成功 |

N4S4 也接受上述创建输入，另传 `service_portal_protocol=http`，可选 `service_portal_name/port`；synodock 在关闭服务门户时不传这些字段。它们是否属于目标版本必填条件没有真实响应证明。N4S4 的 `build` 描述偏向构建镜像；synodock 的 `build_stream` 用于 bring-up，不能仅凭方法名互相替代。

### 为“真实运行”仍需补齐的具体条件

1. **明确 NAS 路径及文件前置条件。** `share_path` 是共享文件夹路径，例如 `/docker/example`，不是手机文件路径。synodock 明确备注 Container Manager 不会自动创建项目目录及相对 bind 目录；其高级 create 流先调用 FileStation 检查 / 建目录，对疑似文件挂载要求先上传文件。当前 App 没有共享目录选择、存在性验证或所需文件上传契约。不能硬编码 `/volume1` 或自动把文件路径建成目录。
2. **完整解析 Compose 依赖。** YAML 可能引用 `.env`、`env_file`、相对挂载、build context、secrets/configs 等外部文件。只接收一个文本框不足以保证内容可部署；不能用上游简单正则提取部分挂载就宣称支持任意 Compose。需明确首版允许的输入范围，并在写前指出缺失依赖。
3. **流式错误与断线恢复。** 现有 `request` 期望单个 JSON 信封且30秒超时；部署可能更久。所查源码没有给出 build 的持久 taskID、恢复游标或按任务查询终态协议。需独立流式传输与严格终态解码，断线后先核对项目 / 容器状态，不重放 build 或 create。
4. **创建冲突与部分成功。** 上游先查同名项目，但查询到提交之间仍可能有并发变化。创建成功、构建失败会留下项目或部分容器 / 网络 / 镜像；同名目录可能已有用户文件。必须记录自己新建的资源与返回ID，不能用名字猜测并覆盖既有项目。
5. **运行与业务可用分开验收。** 流返回退出码0只能证明这次命令成功结束；仍需只读确认目标项目与预期容器状态。容器进入 running 也不等于应用业务可用。缺失目标服务列表或状态时不能显示“已安装并运行”。
6. **回滚不自动删除数据。** 所查源码的 clean / delete 可影响容器、网络或卷；不是一个无副作用的回滚开关。没有完整资源归属证据前，失败应保留现状与明确诊断，不自动清目录、删卷或删除用户既有资源。更新已有项目还需要配置快照和旧镜像，但快照不等于业务数据备份。

结论：创建请求本身已有直接源码证据；从“任意 Compose 文本”到“可确认运行”的完整写入链还不充分。本轮只记录已证参数与上述缺口，没有猜测 `create + start` 组合，也没有把镜像拉取成功当作容器安装成功。
