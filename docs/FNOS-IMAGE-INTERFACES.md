# 飞牛镜像市场、拉取与安装状态证据

核对日期：2026-11-14。当前实现提供镜像列表、市场搜索、标签查询、匿名镜像拉取任务提交与只读状态查询。镜像列表、市场搜索和标签查询已在连接真实飞牛 NAS 的 iOS 模拟器上验证；没有真实拉取、创建或启动容器。模拟器结果不能替代实体 iPhone 验收。

## 来源与边界

优先依据用户授权目标设备的公开原生 Docker 前端，只读取页面已引用的静态资源，不复制供应商实现，不保留设备地址、会话凭据或真实业务数据。

| 公开静态资源 | SHA-256 | 本次用途 |
| --- | --- | --- |
| Docker `assets/index-CuFUDqQS.js` | `ea97342de8bc533c1e4fbbc5b3c35f41e3f0c89b1cf90bfb71c628d6ae7c3113` | 镜像/市场/下载任务请求、响应消费和任务状态 |
| Docker 引用的 `assets/fn-ui-iShnLLq9.js` | `2b55a1d397980c046687dcac9df58f4131cd23f61883062116509ccf638f1621` | 响应字段名转换行为 |

补充核对 [pyfnos DockerManager](https://github.com/Timandes/pyfnos/blob/11d5b9e9042fce948d5bd87b9da6111013661ce8/fnos/docker_manager.py) 与 [只读查询契约测试](https://github.com/Timandes/pyfnos/blob/11d5b9e9042fce948d5bd87b9da6111013661ce8/tests/test_docker_manager_queries.py)：支持镜像、任务列表和市场分页请求名与参数；测试没有定义完整镜像返回模式，也不覆盖原生流式消费。

[fnos-skill Docker 协议参考](https://github.com/Muwei-TA/fnos-skill/blob/main/fnos/reference/dockermgr.md)再次支持 imagePull 使用 fromImage 与 tag，但其泛化返回描述不能取代目标前端证据。未执行该工具或其写入命令。

## 已确证接口

均沿用当前主 WebSocket 认证、逐请求 reqid 和 HMAC 签名。失败结果不能作为空列表或成功安装处理。

| 端点 | 业务参数 | 响应与处理 |
| --- | --- | --- |
| `appcgi.dockermgr.imageList` | 空对象 | 原生使用可观察查询，累计多帧 rsp 数组，到 result=succ 才完成；成功终帧可无 rsp |
| `appcgi.dockermgr.registryHubRepoList` | key、page、pageSize；原生初始 1/20 | 单响应 rsp 对象；消费 summaries 列表与 count 总数 |
| `appcgi.dockermgr.registryHubTagList` | repo | 单响应 rsp.tags 字符串列表 |
| `appcgi.dockermgr.imagePull` | fromImage、tag | 原生“从 URL 添加”的匿名分支只需这两个字段；成功提示为下载任务已创建 |
| `appcgi.dockermgr.imageDownloadList` | 空对象 | 单响应 rsp 数组；原生在缺失/null 时使用空列表 |

原生市场下载入口会先取消旧同名任务，再发送带 iconUrl/retry 的拉取。当前实现不照做隐式取消：只采用独立匿名 URL 拉取分支已证实的最小参数，已存在同名任务时拒绝重复提交；不提供取消、覆盖、升级、私有仓库凭据或自动重试。

### 字段模式

原生 fn-ui 对字段名做确定性转换：首字符小写，后续下划线/短横线连接的 word 字符转为大写。它不改变字段值。镜像与市场页面都消费经过该转换的对象；因此本实现对这两类响应使用独立编写的同等字段转换，并在转换产生重复键时拒绝含糊数据。下表列的是转换后的字段名，不把推测的某一种 wire 大小写当成已抓取的响应。

| 数据 | 字段 | 本实现 |
| --- | --- | --- |
| 镜像 | id | 必要的非空字符串 |
| 镜像 | repoTags | 字符串列表；缺失/null 时无标签，符合原生用 ID 展示无标签镜像的行为 |
| 镜像 | size、created | 可选非负整数；size 作为字节数，created 原样保留，不猜时间单位 |
| 市场 | count、summaries | 必要非负整数与对象数组；缺失不伪造为空搜索结果 |
| 市场条目 | slug | 必要非空仓库字符串，用于标签查询和拉取 |
| 市场条目 | shortDescription、starCount、pullCount | 简介为可选字符串，收藏数为可选非负整数；下载数保留服务器的短展示字符串，也兼容非负整数，不伪造热度 |
| 标签 | rsp.tags | 直接读取的字符串数组，空数组合法，空标签字符串不合法 |
| 下载任务 | name、action、status | 原生直接消费这些小写字段；name 为仓库:标签，action/status 为整数 |
| 下载任务 | id、current、total | 可选字符串和非负整数；不以本地 100% 代替安装完成 |

未知多余字段不显示。数值字段拒绝 Bool、字符串、分数和溢出。若实机类型不符，保留失败，不展示虚构数据；下一次只需脱敏字段结构核对。

## 公共接口

```swift
func images() async throws -> [FnOSImage]
func searchImages(keyword: String, page: Int = 1, pageSize: Int = 20) async throws -> FnOSRegistryPage
func imageTags(repository: String) async throws -> [String]
func startImagePull(repository: String, tag: String) async throws -> FnOSImagePullRequest
func imagePullStatus(for request: FnOSImagePullRequest) async throws -> FnOSImagePullStatus
```

- FnOSImage：id、repoTags、sizeBytes、created（原始整数）。
- FnOSRegistryPage：total、repositories；每条包含 slug、shortDescription、starCount、pullCount。
- FnOSImagePullRequest：repository、tag、reference，仅代表一次已确认接受的提交；没有虚构服务端任务 ID。
- FnOSImageDownload：name、id、action、status、currentBytes、totalBytes。

page 必须为正数，pageSize 的 1...100、关键词最多 256 UTF-8 字节是本地上限，不声称是服务端限制。仓库和标签分开传入，拒绝 URL、凭据、摘要引用、控制字符等不属于当前最小输入契约的值。支持仓库主机端口，不接私有仓库认证。

## 拉取状态与验收规则

startImagePull 先查真实镜像列表，再查下载任务列表。精确目标标签已经存在时返回 imageAlreadyPresent；同名任务已存在时返回 imagePullAlreadyExists。这两种情况都不发送 imagePull、不取消旧任务，且保留当前登录会话。提交成功只返回请求记录，不能显示“已安装”。

imagePullStatus 每次只做一次读取检查，由上层设置轮询间隔和总截止时间：

| 条件 | 返回状态 | 意义 |
| --- | --- | --- |
| 精确 name 匹配，action=0、status=0 | downloading(task) | 原生定义为正在处理的下载 |
| 精确 name 匹配，action=0、status=-1/-2/-3 | failed(task) | 分别为失败/无更新/账号错误；保留原始码，没有完成新镜像的证据 |
| 匹配任务的 action 或 status 未识别 | unknown(task) | 不猜任务成功 |
| 匹配任务消失，但新 imageList 找不到精确目标 repoTag | pending | 尚无完成证据，可能任务尚未可见、失败后移除或仍在处理中 |
| 匹配任务消失，且新 imageList 找到精确目标 repoTag | available(image) | 目标镜像已在 NAS 镜像列表可用；不表示容器已创建或运行 |

原生以任务消失推断完成后刷新镜像列表，本实现增加最后的目标标签存在核对；没有仅凭消失或百分比认定完成。同名多任务返回含糊数据错误。只做精确引用匹配，不猜 registry/library 别名；若设备把请求引用规范化为不同形式，应先取证，再补明确规范化规则。

同名目标可能被其他操作者同时拉取；available 只断言目标镜像当前存在，不断言一定由本客户端这次提交产生。已有镜像更新/强制重新拉取不在本轮支持范围。

请求失败、超时、断线或取消沿用会话清理。提交超时意味着接受结果未知，不能自动重发；重新登录后先核对 NAS 状态。列表流累计匹配响应受 8 MiB 上限与全请求总超时保护；成功后可复用同一连接。

## 本地验证与未完成的设备验收

本地测试覆盖签名及最小请求字段、市场分页/标签、空及非空镜像、真实本地 WebSocket 镜像多帧与成功终帧、坏字段类型、已存在镜像/任务阻止重复提交、接受任务不等于完成、失败码与未知状态、任务消失后精确镜像回查、拉取失败/丢失应答不重发，以及原有认证/容器/Compose 回归。

主线程使用 iOS 27 模拟器连接真实飞牛 NAS：镜像列表读到 1 个镜像；首次市场搜索返回 `pullCount=string`，原解析器只接受整数，导致查询失败并按既有规则关闭会话。修正后再次搜索 `nginx` 返回 2,500 个仓库，首条下载数显示为 `1B+`；打开仓库详情成功读到 `latest` 等标签。以上只证明读取链路，不证明镜像拉取或实体 iPhone 可用。

市场查询的字段类型诊断区分 transport-envelope、response-envelope、registry-rows，记录固定字段的类型、数组数量、前三行及首个错误行下标；不输出搜索词、仓库名称、简介、动态键、返回原文或凭据。`pullCount` 的短展示字符串仅保留非空、最多 32 字节且无控制字符的值；布尔、超长及坏数值仍拒绝。

设备端仍需核对真实拉取的任务名称与标签一致性、成功/失败任务生命周期。任何“已安装”展示必须以实际返回 available 为依据；容器安装或 Compose 部署是后续独立操作。

## 后续 Compose YAML 部署：已知链路与缺口

同一原生 Docker 资源已确认创建项目不是直接发送 YAML 字符串：

1. 用户选择服务器目录、填写 project_name 并提供非空 YAML。原生名称规则为小写字母、数字、下划线、短横线，不能以下划线或短横线开头；常用文件名 docker-compose.yml。
2. 先通过主通道 `file.checkUpload` 检查 size、path、overwrite。原生还处理 skip、completed、from、uploadName 等结果，说明检查结果可能改变上传路径或触发续传。
3. 再 `POST /upload`，multipart 字段为 trim-upload-file；头部包含 Trim-Path（encodeURI 后路径）、Trim-From、Trim-Overwrite、Trim-Mtim、Trim-Token 与 Trim-Sign。原生 Trim-Token 读取登录 Cookie 中的 token；Trim-Sign 是用 secret 对编码路径做 HMAC-SHA256 后 Base64。不能把主通道 HMAC 消息整体直接用于 HTTP 上传。
4. 上传完成后才调用 `appcgi.dockermgr.composeCreate`，字段为 auto_build=false、file、folder、project_name。
5. 选择创建后启动时，另发可观察的 `appcgi.dockermgr.composeBuild`，参数 project_name；原生展示每帧 rsp 的日志字符串，并在窗口关闭/出错时刷新项目与项目容器查询。

本轮没有实现 Compose 写入接口，缺口是：

- **上传冲突与落盘确认**：需明确不覆盖已有文件时的 overwrite 枚举、checkUpload 各分支与 HTTP 返回的关联，拒绝“跳过旧文件”后把旧 YAML 当作新配置部署。当前没有实际脱敏往返可以证明文件内容与此次提交一致。
- **HTTP 会话链路**：现有 FnOSClient 只保留主通道 secret；原生上传额外需要 token。需独立设计本次会话内的 token 生命周期及无重定向 HTTP 上传，不能搬用浏览器 Cookie 或扩大持久化凭据。
- **本次构建的终态与关联**：原生动作窗口没有用明确的成功终帧结束逻辑，日志数组不等于构建成功。尚无服务端 task ID/配置版本与最终项目、容器状态的完整关联证据；同名已有项目的 ready 或旧容器不能用来证明新 YAML 已部署。
- **部分失败处置**：上传成功后创建失败、创建成功后 build 失败/断线的状态和安全重试条件须明确；不能自动删除文件/项目或重放写操作。

下一步只在用户另行授权的专用新目录和新项目上核对这些结构与事件，准备可审阅 YAML、明确目录和冲突策略后才能提交。此证据文档未创建文件到 NAS、未调用 checkUpload/upload/composeCreate/composeBuild，也未把项目创建成功等同容器可用。
