# 接入阶段验证记录

日期：2026-11-13（Asia/Tokyo）。本记录不代表真实 NAS 或 App Store 验收。

## 已取得证据

- `swift test`：退出码 0；群晖 16 个测试、飞牛 13 个测试通过，共 29 个测试（部分包含参数化用例）。飞牛其中 3 项通过 127.0.0.1 本机 WebSocket 服务执行真实 URLSession 升级与收发，其余为模拟传输或合成加密响应；不连接真实 NAS。
- XcodeBuildMCP `build_sim`：iPhone 17 Pro / iOS 27 模拟器目标构建成功，无警告。
- XcodeBuildMCP `build_sim(buildForTesting: true)`：App 与 hosted XCTest 产品编译成功。未启动模拟器、未执行 hosted XCTest。
- `.build/debug/nas-probe`：正确显示使用方式，退出码 0。未传入真实地址或凭据。
- App 实际 ConnectionModel 与 XCTest 在临时 macOS harness 中执行 8 项测试通过（6 项连接生命周期、2 项地址校验），仅调整测试导入模块名。证据 `/tmp/qcdocker-lifecycle-test.log`；源码中的 iOS hosted XCTest 保留后续可重复验证入口。该结果不代表界面运行或 iOS 网络行为已验收。

最终 iOS 测试产品构建日志：
`build_sim_2026-11-13T13-24-54-893Z_pid60331_cb06550b.log`

## 第二轮复核修复

- 群晖根据 API.Info 的 `requestFormat: JSON` 编码业务参数，补充强制 OTP 的 406 错误、重复登录注销与并发会话操作防护；有来源依据地兼容 `image` / `Image`。
- 飞牛收紧非握手响应的成功标记检查，修复超时先关闭 socket 导致的错误竞态；补独立 Python HMAC 向量、与参考实现一致的 reqid 格式。本机 WebSocket 测试验证消息匹配、同连接第二次请求、超时与取消。
- App 在登录和首次查询均成功后才显示已连接；请求异常关闭会话并清理旧数据，避免底层登录失效而 UI 继续允许操作；记录连接平台快照，阻止重复写入。

## 专用容器验证入口

- `nas-probe ... --test-container` 仅针对名为 `qcdocker-probe`、具有真实 ID 且初始停止的专用容器；本机确认后执行 start → stop → start → restart → stop。
- 读取群晖列表内 `State.StartedAt`，要求重启后的有效时间晚于重启前；缺少、无效、未变化或倒退的时间不算通过。每步核对容器身份，写入失败不重发。
- 创建 profile 的完整格式未取得可靠依据，暂由原生 Container Manager 准备测试容器，不实现猜测的自动创建接口。协议依据：[synodock Container.list/State](https://github.com/ryantenney/synodock/blob/main/internal/dsm/client.go)、[ContainerCreate](https://github.com/ryantenney/synodock/blob/main/internal/dsm/container.go)。
- `swift test --filter 'SynologyKitTests|NASProbeTests'`：群晖 19 项、验证流程 6 项通过，共 25 项（部分参数化）；覆盖时间未变化/倒退/无效、写入超时不重发、拒绝运行中的容器和身份变化。该证据仍为本机合成测试，不是 NAS 启停结果。
- 新增字段和命令入口后，iOS `build_sim` 编译通过、无警告；未启动模拟器。构建日志：`build_sim_2026-11-13T13-41-48-332Z_pid60331_2756af25.log`。

## 实现边界

### 群晖首次登录反馈修复

用户真实运行 nas-probe 后收到“群晖登录已失效”；原实现合并了 106/107/119/150，无法从旧输出判断失败阶段或原始错误码。代码检查确认 CSRF token 放在 POST body，不符合所核对客户端的传递方式。已改用 `X-SYNO-TOKEN` 请求头，SID 仍留 body，未改变 Auth 版本和 session 名称。后续错误保留原始代码与 API/method，不打印账号、密码或令牌。

本次 `swift test --filter SynologyKitTests` 18 项通过，覆盖认证后每个请求携带 header、未认证请求不携带 header、业务失败及脱敏错误定位；nas-probe 已重新构建，iOS build_sim 通过。用户随后明确反馈“我在终端登录，目前没有容器”，已记录为用户确认终端登录成功、设备暂无容器；尚未取得命令输出或容器管理实测证据。

- 群晖：API 发现、账号/OTP、容器列表、启动/停止/重启、服务器退出；失败响应不按成功处理，写操作不自动重发。
- 飞牛：WebSocket 加密登录、OTP、签名容器列表及启动/停止/重启。退出为关闭连接并清除本地会话，不宣称撤销服务器令牌。
- 默认 TLS 验证；HTTP 必须显式开启。尚无单设备自签证书确认与绑定界面。
- 飞牛生命周期参数参考 [fnos-skill 文档](https://github.com/Muwei-TA/fnos-skill/blob/main/fnos/reference/dockermgr.md)，尚未用目标设备确认其版本兼容性。

## 下一步真实验证所缺信息

已收到并连通一台群晖设备（页面名称 DS224plus）。2026-11-13 的未认证 GET 与 POST API.Info 请求均成功：Auth v1–v7，Container v1，路径均为 entry.cgi，Container 声明 requestFormat=JSON。原始证据保存在被忽略且限制文件权限的 private/synology-api-discovery.json。该取证本身只证明网络和接口发现可用；随后终端登录成功来自用户反馈，尚未取得容器读写结果。

随后在用户已登录的 Safari 中只读核实：产品型号 DS224+，DSM 7.4.1-90080 Update 1，Container Manager 24.0.2-1707；总览显示无已创建容器、无已创建项目、0 个映像。此轮仅查看页面，未下载映像、创建容器或修改系统设置。用户报告 Chrome 无法打开该局域网地址，原因尚未诊断，当前使用 Safari 继续验证。

### Safari 测试映像准备结果

- 后续尝试在原生 Container Manager 下载 BusyBox。设备使用已有的 1ms 镜像源，未更改仓库设置。
- 第一次标签输入丢失首位变为 `.36.1`，NAS 明确拒绝 `invalid tag format`，没有生成映像；随后使用字段设置并读回核对标签为 `1.36.1` 后重新提交。
- 正确标签的任务约 5 分钟后失败，NAS 日志为 `Failed to pull image [null]`，未返回具体网络或上游原因；不能据此断言是 DNS、证书、源不可用或权限问题。
- 没有创建或运行测试容器。已请求允许临时使用 NAS 中已有的 Docker Hub 官方配置下载并创建专用停止容器，完成后恢复 1ms；截至本记录尚未收到确认，未执行切换。

仍缺该群晖的专用测试容器；飞牛尚缺地址、端口、版本与测试容器。密码只在本地输入，不扫描网络、不猜测凭据、不操作未指定的现有业务容器。

需实际验证登录/OTP、列表与管理界面一致、启动/停止/重启的最终状态、无权限、断网及证书错误。飞牛真实握手和长连接行为尤其不能用合成测试替代。

QuickConnect、FN Connect、内嵌 Tailscale、日志、镜像与 Compose 部署、购买等完整范围仍按 ROADMAP.md 推进，目前均未完成。DDNS 目前仅接受域名直连输入，未验证真实域名连接。

### 更新镜像源后的复试与离线包

用户已更新 1ms 地址，并授权失败时临时切换官方源。新源能返回标签列表，正确选择 1.36.1 后提交下载，观察期间一直为 0%；用户随后确认新源无法拉取。按授权临时切到 Docker Hub，仓库页面也显示无法连接，随后已恢复用户更新后的 1ms 配置。未创建或运行容器；本轮未取得新源下载任务的最终错误日志。

Mac 端通过 Docker Hub 官方 Registry 下载 linux/amd64 的 busybox:1.36.1，校验 manifest/config/blob 的 SHA-256、解压层与 config.diff_ids 一致，并回读验证生成的 Docker archive。文件为 private/busybox-1.36.1-amd64.tar（4659200 字节），摘要见同目录 JSON。尚未导入 NAS，未通过 Docker daemon load 验证（本机 daemon 未运行）。已请求上传该明确映像包到当前 NAS 并创建测试容器，等待回复。

用户已明确授权离线包上传、导入并创建。Safari 两次通过“从文件添加 → 从本地设备”选择准确 tar 文件并提交上传，但随后映像列表仍为空，NAS 日志也没有导入记录；不能宣称上传/导入成功，亦不能判断为归档格式失败。未创建容器。新 1ms 拉取最终日志已核实为 21:56:22（NAS UTC+8）Failed to pull image [null]。

### 专用测试容器真实网页验证完成

2026-11-13（Asia/Tokyo）：用户手动导入后，在 Safari 实际观察到 busybox:1.36.1（4 MB）。已创建专用测试容器 qcdocker-probe。创建向导核对：sleep 600、无端口映射、无目录挂载、未选择高权限、关闭自动重启、bridge 网络；取消创建后自动运行。

随后网页执行 start → stop → start → restart → stop，每一步观察到相应状态。重启前运行时间为 23 秒，重启后显示 1 秒并提示已重新启动，最终详情为“已停止”。网页绝对开始时间显示“-”，因此没有取得 StartedAt 精确时间；不能用网页成功代替 nas-probe 的 StartedAt 字段兼容性验收。

该证据验证真实 NAS 网页创建和生命周期操作。QCDocker/nas-probe 自身的认证后列表与写入仍需由用户在本机输入凭据执行 --test-container；未提取 Safari 会话或凭据。离线包与容器保留，未删除业务数据。

### 客户端实机验证及 iOS 模拟器执行

用户提供了完整 nas-probe --test-container 终端输出：登录及列表成功，目标 ID 与网页创建一致，start → stop → start → restart → stop 全部 Verified，restart 显示 StartedAt changed，最终 Lifecycle check passed 且 stopped。此为用户执行并提供的真实客户端证据，不再只是网页或模拟协议验证。

已在 iPhone 17 Pro / iOS 27 模拟器安装并启动 QCDocker，截图确认登录表单显示正常；实际 iOS hosted XCTest 8 项全部通过，0 失败、0 跳过。结果包：test_sim_2026-11-13T14-09-59-713Z_pid60331_2c7ff257.xcresult。

当前 Xcode 使用 Device Hub；open_sim 工具返回 -1712 后，直接打开 DeviceHub.app 已成功显示模拟器和应用登录界面。尚未在 iOS 输入真实 NAS 凭据，等待用户本机登录；模拟器真实 NAS UI 操作和物理 iPhone 均未验收。

### 模拟器真实 NAS 界面流程及键盘修正

用户在模拟器自行登录后，实际通过 QCDocker 界面检查专用 qcdocker-probe：启动确认后列表显示 running，手动刷新成功；重启请求返回成功并重新查询为 running；停止后显示 stopped；退出后返回登录页，用户名、密码、OTP 清空，连接按钮禁用。界面未展示 StartedAt，因此本轮 UI 重启证据仅为请求成功及运行状态，精确重启时间变化以此前 nas-probe 真实设备结果为准。

用户反馈无法输入字母和不显示键盘。实际检查 Device Hub 的 Capture Keyboard 为 off；启用后逐键输入 abc 成功。通过 Device → Keyboard → Toggle Software Keyboard 显示完整字母键盘，点击屏幕 a 键也成功。测试字符均已删除，保留空白用户名框和可见键盘。此次调整仅涉及模拟器输入控制，没有修改 App 源码；物理 iPhone 输入行为仍未验证。

### 连接失败阶段诊断

按飞牛现场接入需要，ConnectionModel 连接错误现区分地址校验、登录、读取容器列表三个阶段；移除对所有错误笼统要求重输密码/OTP的提示，保留底层错误和会话清理，不改认证协议。新增地址阶段测试，并补登录及首次列表阶段断言。复用实际模型的临时 macOS harness 中3项相关 XCTest 通过（/tmp/qcdocker-stage-diagnostics-test.log）。源码 hosted XCTest 总数现9；此前iOS实际运行的8项是修改前证据，本轮未重新安装模拟器应用或执行iOS测试。

飞牛完整CLI生命周期验证仍未开放：公开列表参考中的 Created 是创建时间、Status 是描述，均不能替代重启时间。需目标设备 containerInspect 的脱敏响应来确定可靠启动时间字段；不猜测响应路径。当前未取得真实飞牛地址、系统版本和专用测试容器，无法完成双平台实机接入验收。

### Chrome 局域网访问修复

用户要求优先修复 Chrome 无法访问局域网。实测普通窗口及无痕窗口访问 NAS 均报 ERR_ADDRESS_UNREACHABLE，而同机直接 HTTP 请求为200，路由走本地接口且系统无HTTP代理。macOS本地网络界面显示多个已开启的Chrome条目；只读核对系统规则发现若干 code_sign_clone 临时路径记录为允许，但 /Applications 下当前Chrome路径规则 DenyMulticast=true。切换旧条目及一次浏览器重启未修复。

通过系统设置移除Chrome重复权限关联，再添加 /Applications 中正式Chrome，列表收敛为一项；只读复查当前路径规则已为 DenyMulticast=false。随后重启Chrome加载新权限，实际显示 DS224plus 的 DSM 登录页面（含用户帐号框和登录按钮），局域网页面访问恢复。未登录Chrome中的NAS、未改NAS配置、未重置全机网络、未关闭SIP或浏览器沙箱。仅证明本次NAS页面访问修复，尚不证明后续Chrome更新不会再次生成重复权限记录。

### 群晖只读日志与项目接入

新增 SynologyClient.logs(containerName:offset:limit:) 与 projects()，复用API发现、CSRF请求头、参数编码和会话操作锁。日志参数限定offset非负、limit 1...500；保留原始时间和输出流。项目严格读取UUID键控字典并校验id，保留未知状态，确定性排序，不附带读取Compose原文。依据见 docs/SYNOLOGY-READONLY-INTERFACES.md。

nas-probe 新增 --inspect-readonly，读取项目数量与唯一 qcdocker-probe 的日志数量/总数，不输出正文、不执行容器写入，不能和 --test-container 混用；非法命令参数返回退出码2。默认模式保持只读容器列表。

本轮 swift test 退出码0：群晖29项、验证工具7项、飞牛13项，共49项（部分参数化）。iOS Simulator编译成功且无警告，日志 build_sim_2026-11-13T14-35-41-463Z_pid60331_f87329f3.log 位于既有XcodeBuildMCP工作区。未重新安装或运行App。新增两个接口尚未登录目标NAS执行，空结果不代表非空模型兼容。

### 飞牛目标入口检查

已收到用户提供的飞牛HTTPS网页入口；客户端应使用去掉 /login 的根地址。仅建立TLS并读取公开证书：curl正常证书验证失败，unable to get local issuer certificate；证书subject/issuer均为fnOS，SAN仅DNS:fnOS，不覆盖用户给出的IP。未发送凭据、未忽略证书校验。已询问用户可信且名称匹配的HTTPS入口，或由用户明确授权本次可信内网测试的HTTP入口；当前尚未完成真实飞牛登录。

飞牛只读项目协议与日志证据缺口见 docs/FNOS-READONLY-INTERFACES.md；该文档不代表实现或设备验收。

### 只读接口发现及完成提示复核

对已有授权群晖执行未认证API.Info定向查询（只查询日志和项目接口）：success=true；SYNO.Docker.Container.Log 与 SYNO.Docker.Project 均声明 minVersion=maxVersion=1、path=entry.cgi、requestFormat=JSON。该结果确认目标设备接口发现信息，与实现所需版本/编码匹配；没有读取登录后的日志或项目数据，不计作两项业务接口实测通过。

只读复核发现命令行先打印完成再注销的时序容易误导验收，已将只读模式最终完成提示移到连接退出成功之后；阶段数量仍按读取结果显示。发生注销错误仍报告失败并以非零状态退出。

### 飞牛 Compose 只读实现

新增 FnOSClient.projects()：签名请求 appcgi.dockermgr.composeList，业务payload为空；仅解析项目名、原始状态和必要/可选容器计数，不暴露配置路径、不推断永久项目身份。缺失或错误rsp、坏计数类型（含布尔值）、负计数、业务失败均不能当作空列表，失败沿用关闭连接/清会话。未知状态保留，可选计数缺失保持未知。

nas-probe fnos 支持 --inspect-readonly：只读取容器与Compose列表，输出项目数量，明确标注容器日志未实现/未检查。仍禁止飞牛 --test-container 与任何平台inspect/write混用。

本轮轻量验证：FnOSKitTests 17项通过，NASProbeTests 7项通过；iOS模拟器目标编译成功、无警告，日志 build_sim_2026-11-13T14-39-08-382Z_pid60331_050daf57.log。无需重建工程文件，SwiftPM自动包含新增模型。没有重新执行群晖29项测试，没有安装或运行新App，也未向真实飞牛发送认证或业务请求。飞牛真实连接仍待用户确认可信HTTPS入口或授权HTTP测试入口。

### 飞牛 HTTP 测试授权与模拟器准备

用户明确授权提供的飞牛HTTP入口用于本次测试。未认证HEAD请求返回HTTP 200，证明网页入口可达，不代表WebSocket认证或容器接口通过。已用XcodeBuildMCP重新构建、安装并启动当前版本（net.qcdocker.validation），无警告；在Device Hub确认平台=飞牛、地址为用户给定HTTP根地址、允许HTTP测试连接=开启。用户名/密码留空，键盘捕获和屏幕字母键盘可用，等待用户本机输入凭据。未发起登录，也未操作飞牛容器。

构建运行日志：build_run_sim_2026-11-13T14-42-17-011Z_pid60331_3731f8e8.log，位于既有XcodeBuildMCP工作区。

### 飞牛未认证 WebSocket 握手实测

在用户授权的HTTP入口对应WebSocket上，以临时Swift/Foundation诊断程序连接已知 /websocket?type=main，并只发送 util.crypto.getRSAPub。已收到reqid匹配、公钥PEM标记存在、非空si的响应，程序退出码0。拒绝重定向，10秒超时，不保存或输出公钥/si，不发送user.login或任何业务写入。

该结果证明真实飞牛入口的WebSocket及公钥获取协议可达；未执行密钥加密解密、账号认证或容器接口，亦非QCDocker App自身调用链验收。模拟器仍待用户本机登录。

### 飞牛真实登录后的列表异常及诊断版

在模拟器观察到“连接未完成（读取容器列表）：飞牛返回了无法识别的响应”。按实际ConnectionModel调用顺序，login已返回，异常位于containers调用；尚不能区分传输信封、业务信封或容器行解析，也不能宣称列表成功。公开containerList参考与现有非空解析形态一致，未据此猜测兼容分支。

新增容器列表专用脱敏错误：区分transport-envelope / response-envelope / container-rows，仅展示固定允许字段的存在性/类型、数组长度及前3行字段类型，不展示动态键、账号、令牌或字段值。既有失败关闭会话行为保留。新增合成脱敏断言通过，FnOSKitTests 18项通过；阶段标签补充后针对性脱敏测试再次通过。iOS诊断版构建安装启动成功，重新配置飞牛及已授权HTTP入口，等待用户再次本机登录取得结构证据。构建日志 build_run_sim_2026-11-13T14-46-54-246Z_pid60331_fe4627d1.log。

### 2026-11-14 飞牛容器列表流式响应修复

用户截图提供 container-rows 诊断：reqid/string、result/string，rsp及data缺失；并确认原生Docker当前没有容器。沿目标设备公开HTML引用读取Docker前端发现：containerList使用可观察查询，累积每条rsp直到succ，成功终帧允许没有rsp。此前单响应处理未覆盖该协议，是本次失败的已证实兼容性缺口。详细来源文件及摘要见 docs/FNOS-READONLY-INTERFACES.md。

仅容器列表启用流式收集，严格匹配reqid，只有成功终态后发布完整数组；空succ终帧对应空列表。部分数据后错误、坏类型、无终态超时、取消均失败，不返回部分结果。总超时不续期，匹配帧累计8MiB上限，登录/操作/Compose保持单响应行为。没有复制原生前端实现。

FnOSKitTests 25项/2套件通过，含本机真实URLSession WebSocket分段、空列表、终帧含/不含数据、失败、超时、累计上限、身份过滤和连接复用。iOS修复版构建、安装、启动成功，无警告；已恢复飞牛地址和授权HTTP选项。构建日志 build_run_sim_2026-11-13T15-21-23-812Z_pid60331_361eb2b3.log。仍待用户重新登录确认真实空列表显示；非空列表和飞牛启停尚未实机验证。

### 2026-11-14 飞牛真实 NAS 容器操作验收（iOS 模拟器）

用户确认重新登录成功并显示容器（0），明确要求准备飞牛测试容器并验证启动、停止、重启、刷新、退出。使用飞牛原生 Docker 页面已有 busybox:latest 创建专用 qcdocker-probe：无端口映射、无存储挂载、未开启特权或开机自动开启。客户端为 Device Hub 的 iPhone 17 Pro / iOS 27.0 模拟器，连接真实飞牛 NAS；不是实体 iPhone 验收。

- 创建后客户端刷新正确显示 1 个容器、created，证实非空列表解析。
- 客户端确认启动后显示 running，原生网页同步为运行状态。
- 客户端确认重启成功；原生网页启动时间从 00:44:19 变为 00:44:59，证明实际重启发生。
- 初始命令 sleep 3600 停止后，原生网页报告退出码137和错误退出，客户端显示 error。没有将该结果计为正常退出。随后仅修改此专用容器命令为 sh -c 'trap "exit 0" TERM INT; while :; do sleep 1 & wait $!; done'。原生页面保存时重新创建容器；客户端刷新读到新ID及created状态。
- 新命令经客户端启动后 running；再经客户端停止后 exited，原生网页为“已退出”。手动刷新成功且仍为exited。该复测证明停止路径可以正常结束，先前137与初始测试进程行为有关。
- 点击“退出并清除凭据”回到登录页，用户名、密码、验证码为空，连接按钮禁用，容器列表消失。源码核对：ConnectionModel移除客户端、清空列表及凭据；FnOSClient清secret并关闭transport。这是本地清理/断开验收，不证明服务端独立令牌撤销（当前飞牛logout未调用服务端注销接口）。

最终保留 qcdocker-probe 为已退出状态，便于后续验证；未删除镜像或容器。此次仅修改验收文档和专用测试容器配置，无客户端代码修改，无需重新构建/重复单元测试。未验证实体iPhone、远程中继、飞牛Compose/日志或App Store发布。

### 2026-11-14 项目与群晖日志只读验证界面

三个子代理分别接入App、复核群晖接口、补飞牛日志协议证据。App新增两端项目列表读取及群晖qcdocker-probe最近50条日志入口；未读取与成功空结果明确区分，可选计数保持未知。日志每条最多展示2000字符并标注截断，非持续追踪。新操作共用busy互斥，读取失败关闭会话并清空项目/日志，退出同样清理。飞牛日志明确未实现，不发送猜测请求。

群晖针对性29 tests通过，未发现需要改底层实现的具体问题。iOS hosted XCTest共13项通过、0失败0跳过（包含4项新增只读数据/清理/不支持/并发测试），结果包为 test_sim_2026-11-13T15-51-13-328Z_pid60331_aad5b563.xcresult。随后build_run_sim成功、无警告，日志build_run_sim_2026-11-13T15-51-33-642Z_pid60331_46b6b89c.log。已观察到新进程登录页面并恢复飞牛地址及授权HTTP测试选项，账号密码为空。尚未登录新版，不将编译和模型测试记为真实项目/日志接口通过。

飞牛日志原生使用独立/docker/logs WebSocket，认证、帧格式、错误事件和有限快照完成条件仍需真实取证；没有借用浏览器Cookie或推测follow=false，详见docs/FNOS-READONLY-INTERFACES.md。当前接入阶段尚未整体完成：项目/日志现场验证、OTP与异常场景、真实远程通道等仍有缺口。

### 2026-11-14 可选记住登录与英文输入

新增本机Keychain保存最近一次成功登录的厂商、地址、HTTP许可、账号和密码，WhenUnlockedThisDeviceOnly且不启用同步；不保存OTP，不自动连接。只有登录与首次容器列表都成功才保存。启动/主动退出后恢复；切换厂商、地址或用户名会清空旧密码与OTP。关闭记住立即删除Keychain，另有忘记入口；存储错误明确显示，保存失败不影响已建立连接。所有模型测试注入独立内存store，真实Keychain测试使用UUID service并清理。

用户名和密码改为asciiCapable键盘，用户名关闭自动大写/纠错。模拟器新版账号框使用逐键a、b、c后实际显示abc，随后清空测试字符；观察到屏幕qwerty字母键盘。已恢复飞牛测试地址、HTTP许可并开启用户要求的记住账号密码，未输入或保存真实密码。

iOS hosted tests 19项通过、0失败0跳过，包含6项新增存储/隔离/错误及真实Keychain读写删除测试。结果包test_sim_2026-11-13T15-57-27-673Z_pid60331_61fdab5f.xcresult；新版build_run_sim成功无警告，日志build_run_sim_2026-11-13T15-57-46-602Z_pid60331_69e6b4d4.log。没有用真实NAS账号验证保存后的再次登录，未验证物理iPhone或所有第三方输入法切换。

### 2026-11-14 原生多页面UI与真实飞牛回归

按用户要求由三个子代理并行实现设备/登录、容器/详情/日志、项目/设置，根代理统一TabView导航与共享ConnectionModel。参考DSContainer公开功能组织，独立SwiftUI实现，没有复制其源码或素材。新增DeviceViews.swift、ContainerViews.swift、ProjectSettingsViews.swift并接入Xcode工程。根保留一个ConnectionModel，页面共用原认证、Keychain、刷新、操作与失败清理调用链；断开后返回设备首页并重置设备/容器/项目导航。容器详情按ID实时取最新对象，确认时重新查询目标；未知状态不阻断原有三种操作。搜索和状态筛选增加边界测试。

界面包含设备首页与真实容器统计、独立登录sheet、容器列表/搜索筛选/详情/确认操作、有限测试日志页、只读项目列表/详情、设置与确认退出/忘记。没有增加未实现的CPU/内存数据、镜像写入、Compose部署或远程入口。

本轮旧页面真实飞牛Compose查询报“无法识别响应”。核对目标原生前端确认Compose是普通query，成功时允许缺失/null rsp为空表。仅扩展成功空响应兼容，不改为容器流式协议；坏类型及业务失败仍拒绝。FnOSKitTests 26项/2套件通过。iOS hosted XCTest 20项通过、0失败0跳过；xcresult为test_sim_2026-11-13T16-01-48-669Z_pid60331_708d3d65.xcresult。新UI构建安装启动成功无警告，日志build_run_sim_2026-11-13T16-02-07-405Z_pid60331_50ebcfc4.log。

真实飞牛+模拟器回归：重启App后使用已保存登录，密码无需重新输入即可连接；设备统计1个容器、1个停止。进入项目页连续两次读取，均成功返回0项目、会话不失效，空表兼容实测通过（非空项目未验）。设备→容器→详情导航正常；对唯一qcdocker-probe执行确认启动→running、确认重启→接口成功并刷新running、确认停止→已停止。此次UI重启只验证调用与结果刷新，精确启动时间变化仍以前次原生网页证据为准。设置tab退出确认说明保留Keychain，执行后回设备首页、清页面数据；再次使用已保存登录成功。最终留在已连接飞牛设备首页，测试容器已停止。

群晖底层未修改，此次没有重新登录群晖做新UI现场验收；物理iPhone、第三方输入法、VoiceOver与完整大字体/深色模式尚未系统验收。飞牛日志和真实非空项目详情仍未验收。

### 2026-11-14 镜像市场搜索与英文输入复测

镜像市场、群晖手动仓库/标签输入框指定 ASCII 键盘；镜像及容器列表搜索也指定 ASCII 键盘并关闭自动大写、纠错。iOS 27 模拟器中的飞牛市场输入框可接收 `nginx`，搜索按钮随输入启用。Device Hub 的硬件键盘接管使屏幕软键盘未出现，因此尚未验收实体 iPhone 的初始键盘布局。

首次真实市场搜索到达 NAS 后因 `pullCount` 为字符串而解析失败。客户端仅显示固定字段类型诊断并关闭会话。改为保留短展示字符串后，重新登录并搜索 `nginx` 成功返回 2,500 个仓库；首条下载数显示 `1B+`，进入详情成功读取 `latest` 等标签。没有拉取镜像。FnOSKitTests 36 项/3 套件通过；新版 iOS 模拟器构建、安装、启动成功，无警告。

### 2026-11-14 连接方式、Compose 草稿与下载状态

- 登录页分开显示设备类型与连接方式。App 内仍使用 IP 或 DDNS 直连；按厂商显示 QuickConnect 或 FN Connect 浏览器入口，凭据表单只在直连模式显示。官方入口的主域名不会作为直连地址发起 App 登录。钥匙串仍为本机专用，未启用 iCloud 同步。
- iPhone 17 Pro 模拟器观察到两种厂商的网页入口随选项切换。项目页未连接 NAS 时也能编辑 Compose 草稿；输入后关闭、重新打开，草稿仍在，保存按钮可用。测试覆盖 UTF-8 导入、空内容和超限文件拒绝。未向 NAS 上传草稿。
- 镜像下载提交后自动检查状态，正常查询约每三秒一次，最多两分钟内发起检查。未确认结果可以手动刷新；确认终态后不再请求。使用模拟群晖接口验证只提交一次，并核对精确镜像标签后才显示已下载。本轮未在真实 NAS 提交下载。
- App 模拟器测试 23 项通过，包含本机钥匙串不参与同步、网页地址拒绝用作直连、Compose 文件导入和镜像自动查询。新版构建、安装和启动通过。

该阶段的飞牛 FN ID 还只能通过网页使用。测试 NAS 当时的 FN Connect 开关关闭。飞牛公开的开发者文档面向安装在 NAS 上的应用。官方 CLI 另有使用已知主机、端口和 OAuth 的 Docker 接口。[飞牛开放 API](https://developer.fnnas.com/api/overview/) [调用方式](https://developer.fnnas.com/api/calling/) [官方 CLI OAuth 说明](https://github.com/fnnas-labs/fnos-cli-skill/blob/main/skills/fnos-cli/reference/oauth.md)

### 2026-11-14 飞牛 FN ID 登录入口

用户随后提供了已开启 FN Connect 的设备截图。已验证该设备的 `<FN ID>.fnos.net` HTTPS 地址返回飞牛页面，其同源 WSS 管理接口返回 101 和匹配请求的登录公钥。QCDocker 使用这个固定 HTTPS 地址形式复用飞牛登录和首次容器读取，保持系统证书校验及拒绝重定向。此次接入没有测试官方 App 的 P2P、其他域名或不同网络下的自动选路。

iPhone 17 Pro 模拟器实际通过 FN ID 和设备专属域名登录了真实飞牛 NAS。设备页显示已连接并读到 1 个容器。28 项 iOS 测试通过，覆盖非法 FN ID 不创建客户端、FN 连接仅走 HTTPS、首次容器列表成功后才保存登录、切换设备清除敏感输入及旧记录兼容。实体 iPhone、异地网络、其他设备和真实写操作尚待验证。

### 2026-11-14 群晖 QuickConnect 原生登录

在「群晖 → QuickConnect」填写 ID、DSM 账号和密码，可选填 DSM 两步验证码。App 每次查找 HTTPS 中继，使用同一临时会话访问 DSM。国际入口返回 ID 未找到、超时或发生指定的 DNS 和连接故障时查询中国区入口。中继域名后缀来自经过校验的 QuickConnect 控制服务器。连接查找不包含 DSM 凭据。首次容器列表读取成功后才保存 ID 和账号密码。旧直连记录和飞牛 FN ID 记录继续可用。

iPhone 17 Pro 模拟器验证了原生表单，31 项 App 测试通过。测试 NAS 开启 QuickConnect 后，国际入口返回 ID 未找到，中国区入口成功返回中继，HTTPS 探测成功。同一临时会话通过中继读到 DSM Auth 和 Container Manager 的 API 信息。这次探测未提交 DSM 凭据。真实账号登录、容器列表、自动 LAN／WAN 直连选路和 P2P 尚待验证。[群晖白皮书](https://global.download.synology.com/download/Document/Software/WhitePaper/Os/DSM/All/enu/Synology_QuickConnect_White_Paper_enu.pdf) [官方区域域名](https://kb.synology.com/en-global/DSM/tutorial/What_websites_does_Synology_NAS_connect_to_when_running_services_or_updating_software) [N4S4 QuickConnect 参考](https://github.com/N4S4/synology-api/pull/380)

### 2026-11-14 iPhone Duo

使用 iOS 27.2 SDK 构建，最低支持 iOS 18.1。设备页的容器统计随可用宽度切换两列和四列，辅助功能字号使用单列。使用 iPhone Duo 专用模拟器运行时 `24B91016s`，31 项 App 测试通过。外屏显示设备页和纵向标签栏，打开连接表单后展开到内屏，表单保持打开。内屏确认英文输入和向下滚动。设备窗口停止授权屏幕捕捉后，未继续进行回折、半折和已连接概览的视觉检查。实体设备尚待验收。[Apple 适配指南](https://developer.apple.com/cn/iphone-duo/prepare/) [Apple 人机界面指南](https://developer.apple.com/cn/design/human-interface-guidelines/designing-for-iphone-duo)

### 2026-11-14 群晖普通容器日志

群晖容器详情按当前容器 ID 确认唯一名称，手动读取或刷新最近 50 条。日志仅在对应页面保存，可按显示的正文进行中英文搜索。界面仍显示时间和输出流，单条显示上限 2,000 字符。飞牛日志未接入，现有 CLI 的系统日志入口不能读取 Docker 容器输出。命令行探针仍只读取专用测试容器。

34 项 iOS 模拟器测试通过，包括多个容器的日志隔离、无效或歧义目标、飞牛不发送日志请求、中英文搜索和异常断开。Swift Package 92 项测试通过。此次未连接真实 NAS，群晖日志正文、实时追踪及历史分页尚待验收或实现。

### 2026-11-14 日志历史及容器配置

群晖日志按 50 条读取历史，单个页面最多保留 500 条，刷新回到最新一页。支持按 stdout、stderr 和其他输出流筛选，并搜索已加载的正文。DSM 的 offset 会受新增日志影响，翻页时可能重复或遗漏。

群晖和飞牛的容器详情新增只读端口映射和绑定挂载。群晖按名称调用 DSM `SYNO.Docker.Container` v1 `get`，飞牛按 ID 调用 `containerInspect`，沿用既有认证会话。配置页面区分空数据与字段缺失。环境变量值、命名卷及配置写入不在该入口。依据见 [N4S4 的 DSM 调用](https://github.com/N4S4/synology-api/blob/master/synology_api/docker_api.py#L1228)、[synology-go 的响应模型](https://github.com/LukeWinikates/synology-go/blob/v0.0.14/pkg/docker/containers/response.go#L240) 和 [飞牛官方 Docker 命令说明](https://github.com/fnnas-labs/fnos-cli-skill/blob/main/skills/fnos-cli/reference/dockermgr.md)。

38 项 iOS 模拟器测试和 98 项 Swift Package 测试通过。覆盖日志翻页、筛选、两端配置目标与字段解析以及异常行为。未连接真实 NAS 验收日志和配置接口。

### 2026-11-14 飞牛日志及真实 NAS 验收

- 飞牛：iPhone Duo 模拟器用 FN Connect 登录真实 NAS。运行中的专用测试容器配置读取成功，NAS 省略端口映射字段，绑定挂载为空。容器日志初次读取和刷新都成功返回 0 行，管理会话保持有效。
- 群晖：iPhone 18 Pro 模拟器用 QuickConnect 登录真实 NAS。已停止的专用测试容器配置读取成功，端口映射及绑定挂载均为空。容器日志读取成功，当前页与 NAS 报告总数均为 0 条。
- 39 项 iOS 模拟器测试和 104 项 Swift Package 测试通过。模拟响应覆盖非空日志的顺序、搜索、截断提示和飞牛日志出错后的重试。两台 NAS 现场各只有一个测试容器，非空日志和带端口、挂载的实机配置尚待补测。没有保存业务日志正文。

### 2026-11-14 临时 BusyBox 容器补测

- 群晖 QuickConnect：在 DSM 创建 `qcdocker-logcheck-1114`，使用已有 BusyBox，绑定一份已有的测试归档为只读，命令向标准输出和标准错误各写一条标记后自行退出。QCDocker 读到 2 条原文并显示 1 条只读绑定挂载。DSM 在此测试中把两条记录都标为 `stdout`，App 按返回标签显示，选择 `stderr` 时无匹配。已移除临时容器，原容器和测试归档仍在。
- 飞牛 FN Connect：使用隔离调试构建和 App 正常登录，在已有 BusyBox 镜像上创建同名临时容器。配置读取确认 `127.0.0.1:49174` 映射到 `18080/tcp`，没有运行监听服务。QCDocker 的 HTTP 快照读到 2 条测试正文，按 `stderr` 搜索只显示对应标记。测试容器自行退出后已移除，恢复普通构建并重连确认只剩原有运行中的测试容器。调试入口未加入项目源码。

此轮完成两端真实非空日志，分别确认群晖的绑定挂载和飞牛的端口映射。群晖非空端口、飞牛非空挂载和飞牛实时日志未在本轮测试。无应用代码改动。

### 2026-11-14 群晖端口与飞牛挂载补测

- 群晖 QuickConnect：在 DSM 使用现有 BusyBox 创建 `qcdocker-portcheck-1114`。QCDocker 显示主机 `49176` 映射到容器 `18081/tcp`。全程保持停止，验收范围为配置读取。已在 DSM 移除临时容器，列表只剩原容器。
- 飞牛 FN Connect：QCDocker 显示临时 BusyBox 容器 `qcdocker-livecheck-1114` 的绑定挂载，从 `/dev/null` 到 `/tmp/qcdocker-fixture-null`，权限为只读。该容器输出 24 条编号测试日志，HTTP 快照成功读到全部记录。容器自行退出后已移除，列表只剩仍在运行的原容器。
- 飞牛实时日志：本地 WebSocket 测试通过，覆盖分片、取消、正常关闭和握手超时。真实 FN Connect 的多次握手超时未得到 HTTP 状态码，使用默认会话资源超时或提前发起接收也未建立连接。恢复普通构建后，原有测试容器成功建立一次实时连接，手动停止后恢复快照入口。为观察自动追加，重新创建临时容器，实时订阅重试均超时。第二轮临时容器已移除，实时正文自动追加尚未实测通过。
- Swift Package 111 项和 iOS 27.2 模拟器 41 项测试通过。临时构建已替换为普通 QCDocker 构建并重新登录飞牛，确认只剩原容器。实体 iPhone 和飞牛 HTTPS 直连实时日志未在本轮验收。

### 2026-11-14 飞牛实时日志直连与 FN Connect 对照

- iPhone Duo 模拟器连接同一台真实飞牛 NAS，使用同一个临时 BusyBox 容器 `qcdocker-routecheck-1114`。容器每 3 秒输出一条递增编号的日志。局域网 HTTP/WS 直连使用此前授权的测试入口，FN Connect 使用 HTTPS/WSS。
- 直连两次日志握手均收到 HTTP 101，耗时约 0.02–0.12 秒。第一次订阅中，日志页从 5 条增到 7 条，顶部编号从 5 到 7，期间未点刷新。
- FN Connect 六次日志握手均收到 HTTP 101，耗时约 1.25–6.97 秒。第一次订阅中，日志页从 15 条增到 17 条，顶部编号从 15 到 17，期间未点刷新。
- 独立的未认证管理 WebSocket 对照中，FN Connect 曾出现一次 TCP 已建立但在测试时限内未完成 TLS 的情况，后续三次取得 HTTP 101。上轮日志握手超时在本轮 App 内未复现。直连与 FN Connect 同时有链路和 TLS 差异，现有证据无法定位上轮超时的具体原因。
- 新增回环回归测试。客户端先消费首条日志，之后服务端在同一连接发出第二条，客户端继续收到增量。Swift Package 112 项测试通过。
- 测完仅停止本次临时容器。飞牛列表将它标为 `error`，Docker 详情确认同一 ID 已停止并处于终态后才删除。再次读取容器清单，确认临时容器已移除且总数回到 1。模拟器已恢复普通构建。

### 2026-11-14 Compose 部署与历史连接

- 群晖局域网直连：iPhone 模拟器上的 App 连接模型从既有 Docker 共享目录创建临时项目，提交单服务 YAML 并构建。通过项目关联容器及独立容器列表确认 BusyBox 处于运行状态。清理项目、容器和新建目录后，复查原有容器仍在。QuickConnect 当前在登录前的路线发现失败，本次通过此前验收过的局域网连接完成部署。
- 飞牛 FN Connect：App 上传并逐字节读回 YAML，再注册项目和启动。首次注册的项目缺少 `Containers` 字段，据实调整了 `created` 状态的解码。新项目通过运行状态检查，独立读取容器列表也确认 BusyBox 正在运行。重新登录核对两次测试的项目和新目录均不存在，容器清单恢复为原有一项。
- 两端测试使用已有 BusyBox 镜像，未挂载、未映射端口，容器网络模式为 `none`。模拟器的临时验收构建调用与正式页面相同的 App 连接模型，实机部署未从正式确认页手动点击。临时验收和清理入口未保留在应用源码。
- 历史连接通过 iOS 模拟器测试验证了旧版钥匙串记录兼容、成功连接后保存、去重、移除，以及切换失败保留当前会话。记录限本机钥匙串，OTP 不保存。Swift Package 124 项和 iOS 模拟器 45 项测试通过。

### 2026-11-14 Compose 项目服务、日志与整组启停

- 群晖通过局域网直连，飞牛通过 FN Connect。两台真实 NAS 各通过 App 连接模型部署双服务 BusyBox 项目。服务列表各返回两项，每个容器的日志都读到了各自的测试标记。整组停止后两项均停止，再整组启动后两项均恢复运行，启停前后容器 ID 一致。
- 群晖首轮未读到日志标记，清理后使用会再次输出标记的测试命令并允许短时间重读，复测通过。日志客户端保持原有读取方式。
- 两端均重新读取项目、目录和容器列表，确认所有临时测试资源已移除，原有容器仍在。验收入口仅存在于临时构建，两台模拟器均已恢复普通构建。实机验收经由正式页面使用的连接模型执行，未手动点验项目详情页。
- Swift Package 138 项和 iOS 模拟器 46 项测试通过，覆盖项目身份与连接切换、按成员读取日志、启停后的成员状态和写入失败时避免重复提交。
