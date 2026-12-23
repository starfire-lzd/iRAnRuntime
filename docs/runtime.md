# Runtime 启动与进程管理

## 工程基础治理期间的统一入口

现有 Debug 工作区从 RuntimeHomeActivity 进入 NativePanelActivity，由 AmapRuntimeService 准备运行环境。当前构建工具分别生成 launch-backboard 和 launch-wireless。资源路径见[测试 APK](amap-desktop.md)。

正式运行入口接收启动目标和显示需求。Android 运行服务准备资源、连接显示与硬件桥、启动 ikernel，并向首页报告实际状态。Guest 通过 RuntimeManager 注册服务并按声明启动所需组件。工作区共用此流程，显示能力和目标应用由请求决定。

返回首页保留会话。停止或启动失败时，按资源归属关闭面板连接、客体进程和硬件桥，仍有其他会话使用的组件继续运行。再次进入时根据存活进程恢复状态。

## P1 设计

[RuntimeManager](../guest/runtime-manager/main.c) 根据 P0 的目录解析应用标识，负责进程创建、服务注册、按需启动和退出回收。[RuntimeBoard](../guest/runtime-board/main.m) 管理进程身份、状态、断言及跨进程授权信息。

- 用已安装应用查询和运行中进程记录替代固定的附加应用配置，移除对 `extra-launch-0.json`、`alternateBundle` 和 `g_alt_pid` 的单应用依赖。
- 启动时返回实际进程句柄和启动断言标识。再次打开运行中的应用时定位已有进程，交由场景管理决定激活哪个窗口。
- 打通 Endowment（进程获得的服务能力）和 XPC 端点的保存、查询、继承、传递与释放。明确请求方、目标进程和服务提供方，进程退出时清理关联关系。
- 支持状态订阅、前后台切换、正常退出及异常退出通知。PID 和断言属于运行时状态，应用目录只保存安装信息。

验收条件见[实施路线图](runtime-roadmap.md)。
