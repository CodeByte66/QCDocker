# QCDocker

独立实现的 Swift / SwiftUI iPhone NAS Docker 管理工具。首批接入群晖与飞牛。

当前已具备设备、容器、项目、镜像和设置页。App 内支持 IP 或 DDNS 地址直连，也可输入飞牛 FN ID 或群晖 QuickConnect ID 连接 NAS。QuickConnect 使用 HTTPS 中继。登录时选择记住账号密码，成功的连接会保存到本机钥匙串，可从设备页的「历史连接」快速切换或移除记录。验证码不保存，记录不通过 iCloud 同步。

群晖和飞牛都可从「容器详情 → 查看容器日志」读取、刷新和搜索已加载的正文。群晖支持历史翻页和输出流筛选，每次最多读取 50 条，页面最多保留 500 条。飞牛提供实时订阅和手动刷新的日志快照，页面最多保留 500 行。

在日志页点「导出当前日志」可将当前筛选结果按页面顺序保存为 UTF-8 文本。文件包含已加载且匹配筛选的日志行，正文沿用页面的单行显示长度。

群晖和飞牛的「容器详情 → 查看端口和挂载」可只读查看端口映射和绑定挂载。两端的非空日志读取、端口映射和只读绑定挂载均已通过真实 NAS 验证，详见 [VALIDATION.md](VALIDATION.md)。

项目页可编辑 Compose 草稿，从「文件」导入 UTF-8 YAML 或导出草稿。连接 NAS 后，在编辑页填写项目名和已存在的 NAS 父目录，即可创建并启动项目。App 会新建同名子目录，已有项目或目录需要使用其他名称。群晖填写 File Station 中的绝对路径，例如 `/docker`，飞牛填写文件管理器使用的绝对路径，例如 `/vol1/1000/Docker`。草稿引用的其他文件和目录需预先在 NAS 上可用。部署中断后在 NAS 核对已创建的目录和项目，再决定如何处理。

「本机草稿库」可以给 YAML 命名、更新或另存为新草稿，也可在 App 重开后载入或删除。草稿库只保存名称和 YAML，限本机使用。单份 YAML 上限 1 MiB，库容量上限 8 MiB。需要留存独立副本时可保存到「文件」。

在「项目 → 项目详情」可查看服务状态和日志。点按服务可打开容器详情，查看端口映射和绑定挂载，或单独启动、停止、重启该容器。返回项目详情会重新读取项目及服务状态。也可以在项目详情整组启动或停止，App 会核对项目成员的状态后再显示结果。

## 工程

- `Sources/QCCore`：共享容器模型。
- `Sources/SynologyKit`：群晖 DSM WebAPI。
- `Sources/FnOSKit`：飞牛 WebSocket 认证与请求。
- `Sources/NASProbe`：本机验证工具（默认只读，群晖写入验证需显式开启并本机确认）。
- `App` / `QCDocker.xcodeproj`：iPhone 验证界面。

要求 Swift 6、iOS 18.1+；命令行工具运行于 macOS 14+。无自建云端服务。

```sh
swift test
swift run nas-probe synology https://nas.example.com:5001
swift run nas-probe fnos https://nas.example.com:5667
```

工具交互式读取用户名和隐藏的密码，支持 `--otp` 输入验证码，不从命令行参数接收密码。默认模式仅登录、列出容器和退出，不自动修改任何容器。确认测试网络可信且 NAS 没有 HTTPS 时才显式加 `--allow-http`；不会自动回退明文连接。自签名证书暂需系统信任，不提供忽略所有证书校验的开关。

群晖另有显式写入验证入口：先在原生 Container Manager 中准备停止状态的专用容器 `qcdocker-probe`，再运行：

```sh
swift run nas-probe synology https://nas.example.com:5001 --test-container
```

建议测试配置为 BusyBox `1.36.1`、命令 `sleep 600`、无端口映射、无目录挂载、无特权、关闭自动重启；创建后不立即运行。命令会显示实际容器名、映像和 ID，必须在本机输入 `TEST qcdocker-probe` 才执行启动、停止、再次启动、重启、最后停止。工具轮询列表核对状态，并要求 `State.StartedAt` 晚于重启前，才判定重启通过。任何请求异常或身份变化均停止后续操作，不重发写入，不删除容器或映像；异常后请在网页核对实际状态。默认模式仍只读。

群晖另有只读扩展接口检查（不启动或停止容器）：

```sh
swift run nas-probe synology https://nas.example.com:5001 --inspect-readonly
```

该模式读取 Compose 项目列表和唯一的 `qcdocker-probe` 测试容器最近 100 条日志，只打印解码后的数量，不输出日志正文或读取 Compose 配置。无项目、无日志只能证明空响应兼容；不会为取得非空结果创建资源。它不能与 `--test-container` 同时使用；接口缺失、版本不兼容及错误结构都会报错，不当作空结果。日志按 offset 读取并不保证在持续写入时无重复或遗漏。协议依据见 [只读接口说明](docs/SYNOLOGY-READONLY-INTERFACES.md)。

飞牛项目列表可使用同一只读开关：

```sh
swift run nas-probe fnos https://nas.example.com:5667 --inspect-readonly
```

飞牛命令行探针的该模式只验证容器列表及 Compose 项目列表。飞牛容器日志可在 App 里读取。不读取返回路径中的配置文件；未知项目状态保留，缺失的运行/退出计数保持未知。协议依据见 [飞牛只读接口说明](docs/FNOS-READONLY-INTERFACES.md)。

## 当前验证状态

| 范围 | 证据与剩余工作 |
| --- | --- |
| 群晖地址直连 | DS224+ / DSM 7.4.1-90080 Update 1 / Container Manager 24.0.2-1707：终端真实登录、列表和专用容器完整启停重启通过；模拟器真实连接、操作、刷新、退出通过。OTP、无权限、断网及证书错误现场验证仍待完成。 |
| 飞牛地址直连 | 真实 NAS 登录、容器列表、启停重启、刷新、退出以及局域网 HTTP/WS 实时日志追加通过。Compose 空项目列表、本地镜像列表、市场搜索及仓库标签读取通过。 |
| 飞牛 FN Connect | 真实 NAS 登录、容器列表、非空日志快照、端口与只读挂载通过。实时日志自动追加已通过，前一轮曾出现握手超时。 |
| 群晖 QuickConnect | 通过真实中国区 HTTPS 中继验收了登录、容器列表、非空日志、端口映射和只读挂载。 |
| iPhone Duo | 在专用模拟器上验证了外屏设备页、展开后的内屏登录表单及英文输入。半折和实体设备尚待验证。 |
| 实体 iPhone | 尚未验收。 |

详细证据及限制见 [VALIDATION.md](VALIDATION.md)。

## 实机验证

1. 记录型号、系统版本、Docker/Container Manager 版本、连接通道。
2. 在本机输入凭据，验证正常登录、错误密码、OTP、会话过期和权限不足。
3. 将容器列表与 NAS 管理页面核对，包括已停止容器、名称和 ID。
4. 仅对专门指定的测试容器执行启动、停止、重启，核对 NAS 实际状态；应用中的确认框会显示目标容器。
5. 验证断线、HTTP 200 但业务失败、未安装套件、证书错误。不将超时视为操作已失败并自动重放。

不要把密码、会话令牌、含环境变量的原始响应或私人 NAS 地址提交到仓库。需要留存的本机资料放入已忽略的 `private/`，共享证据先脱敏。

## 参考与来源

- [DSContainerManager](https://github.com/bystritskiy/DSContainerManager)：群晖产品行为与调用流程参考；当前未发现明确许可证，不复制源码、图标或素材。
- [Synology DSM Login Web API Guide](https://global.download.synology.com/download/Document/Software/DeveloperGuide/Os/DSM/All/enu/DSM_Login_Web_API_Guide_enu.pdf)：群晖认证与 API 发现。
- [synology-api](https://github.com/N4S4/synology-api)：MIT 接口参考。
- [pyfnos](https://github.com/Timandes/pyfnos)、[fnos-ts-client](https://github.com/Timandes/fnos-ts-client)：Apache-2.0 飞牛协议参考。具体独立实现与来源见各接入目录。

不对外宣称已兼容所有 DSM/fnOS 版本；只将经过实机验证的版本列入支持名单。
