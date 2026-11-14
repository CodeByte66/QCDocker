# 产品范围与验收顺序

## 已确定

Swift 原生 iPhone 应用；闭源商业模式；简体中文与英文；中国大陆与海外 App Store；免费体验加一次性 Pro 内购。免费版可测试全部连接方式并查看一台 NAS，Pro 解锁多 NAS、管理和部署。

首发必须覆盖：群晖、飞牛；局域网地址、DDNS、QuickConnect、FN Connect、App 内集成 Tailscale；日常容器管理、日志监控、创建和更新容器、镜像拉取、Compose 编辑部署与更新。

Tailscale 使用 libtailscale/TailscaleKit 的 App 内用户态节点、系统浏览器授权，仅承载本应用的 NAS 连接；不要求额外安装手机 Tailscale App。NAS 端须已加入 tailnet。审核分类及大陆上架资料适用性需要提前核实，不能以库可运行代替审核确认。

## 实施顺序

1. 接入验证：真实两台 NAS 的登录、OTP、容器列表、状态变更、日志与项目接口；先地址直连，再逐一完成远程通道。协议未知时取证，不猜测写入端点。
2. 日常管理：多设备、容器详情、日志与资源监控；真实错误提示、会话隔离、受保护的凭据存储。
3. 部署更新：独立容器和 Compose，保留未展示的原始配置；更新前配置快照和旧镜像，删除默认保留业务数据。断线后核对服务端任务，禁止盲目重发。
4. 付费与发布：StoreKit 2 买断与恢复购买、完整演示模式、隐私及开源声明、真机验收、TestFlight、上架资料。

后续版本：交互终端、业务数据备份恢复、卷/网络独立管理、批量清理。配置快照不冒充业务数据备份。

## 同类工具参考

- 排障先补齐两端容器日志，再增加历史分页、输出流筛选和前台追踪。资源监控覆盖单容器 CPU／内存、NAS 的 CPU／内存／网络／存储，以及最近容器活动。参考 [DSContainer](https://dscontainer.app/) 和 [Dozzle](https://github.com/amir20/dozzle#features)。
- 从镜像详情进入单容器创建，配置端口、挂载、命令和环境变量。Compose 项目从 YAML 草稿、文件或模板开始，经校验后提交，显示部署进度和服务结果，并支持整组启停及更新。参考 [Portainer CE 创建表单](https://docs.portainer.io/user/docker/containers/add)、[Dockge](https://github.com/louislam/dockge#-features) 和 [synodock](https://github.com/ryantenney/synodock)。
- 多 NAS 保存与切换、镜像标签管理和部署前的 `.env` 校验参考 [Dockhand iOS](https://github.com/garanda21/dockhand_ios#what-it-can-do)。App 的功能独立实现，设备调用继续使用各厂商的接口。

## 完成标准

构建、模拟协议测试、真实 NAS 验证、真机 UI 验收分别记录。任一入口未通过真实连接与管理测试，不标记该入口完成。没有授权信息或设备时，继续可独立完成的开发，记录缺口，不把模拟数据当作实机结果。
