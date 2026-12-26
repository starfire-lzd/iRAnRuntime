# AndroidRuntime 架构与职责

[IPA 的 Android 任务与返回导航设计](android-navigation.md) 说明桌面入口、独立任务与场景内返回的规划。

```text
原生应用       已安装 iOS 应用、CarPlay 车载桌面
    │
进程内原生库   UIKit 界面、LaunchServices 应用查询、Metal 图形渲染
               RunningBoardServices 进程管理、FrontBoardServices 场景管理
    │
跨进程通信     XPC 服务调用、Mach IPC 消息与端口、Bootstrap 服务发现
    │
    ├── 自研服务   RuntimeInstaller 安装注册、RuntimeManager 进程监督、RuntimeServices 服务托管
    │             RuntimeBoard 生命周期、RuntimeSceneHost 窗口与场景协调
    │
    └── 原生服务   lsd 应用查询、iconservicesagent 图标、backboardd 输入
                  wifid 无线网络、carkitd 车载连接、airplayd 投屏会话
    │
ikernel        Darwin 系统调用、Mach 内核接口、IOKit 设备、IOSurface 图像共享
    │
Android Host   显示、触控、GPU、视频编解码、音频、网络、蓝牙和定位
```

延续已经可运行的自研服务。新增的状态查询、配置读写和简单通知优先自研。涉及复杂协议、多进程协作或专有数据库的新增服务优先复用原生进程。应用进程内优先加载同一固件的原生框架和依赖库。

Android Host 提供实际硬件能力与运行状态。外接设备的能力取自当前连接协商结果。Guest 根据这些信息发布设备、分发事件和创建场景。应用目录、数据容器和显示设备管理是职责划分，可由现有组件承担，无需各自启动守护进程。

## 代码边界

| 位置 | 职责 |
| --- | --- |
| [app](../app/) | Android 用户入口、工作区控制和硬件桥接 |
| [ikernel](../app/src/main/cpp/kernel/) | 加载客体进程，提供系统调用和设备接口 |
| [guest](../guest/) | 自研客体组件，详见[组件实现](guest.md)与[系统服务](services.md) |
| [tools](../tools/) | 固件、IPA、GPU 构建工具 |
| [scripts](../scripts/) 与 [tests](../tests/) | [构建辅助](build.md)与[专项验证](testing.md) |

## 数据与控制关系

Guest 内的 [RuntimeManager](runtime-manager.md) 与 RuntimeServices 分别链接 `libruntime_xpc.a` 的 Bootstrap 和监听实现。前者分配、登记和移交端口，后者通过系统 libxpc 直接接收客户端请求。跨 Android 与 Guest 的 UDS、共享内存描述符传递由独立的 IPC 库提供。

[APK 首页](android-app.md)从[应用目录](application.md)取得应用标识，向[运行服务](runtime.md)请求启动。进程由 RuntimeManager 创建，[RuntimeBoard](runtime-board.md) 协调生命周期，RuntimeManager 汇总各屏可见性和资源需求，ikernel 执行进程调度和资源限制。[显示与场景](display.md)按工作区组织窗口，图层经宿主 GPU 与显示桥输出。网络请求经[网络设备和路径](network.md)接入宿主网络。

自研组件由 Gradle 构建并随包提供；苹果系统资源由设备在用户确认适用的软件许可后从官方服务器下载，调用随包 fwprep 准备。设备运行时产生的用户数据独立保存。实施顺序与验收边界见[路线图](runtime-roadmap.md)。

## 进程内依赖库与代码页共享

苹果系统框架、dyld 共享缓存和自研公共动态库在 Guest 系统目录中各保留一份。每个应用进程按需映射这些文件，独立维护全局变量、堆和线程状态。不同 IPA 各自携带的私有 Framework 即使内容相同，也不会自动共用同一份文件页。

[ikernel 加载器](../app/src/main/cpp/kernel/loader.cpp) 在子进程执行新程序时，若缓存目录、图形配置一致且只读缓存未被修改，会保留继承的只读和可执行映射，重新映射可写段。[普通动态库映射](../app/src/main/cpp/kernel/bsd.cpp) 使用宿主文件页。同一文件同一偏移的未修改页面可以跨进程共享，写入私有映射时触发写时复制。各进程分别改写同一条指令，即使结果相同，也可能各自产生一份私有代码页。

### P5 指令改写时机

[fwprep](../tools/fwprep/cache.go) 已在固件准备阶段改写共享缓存可执行映射中的部分指令，包括将读取 `TPIDRRO_EL0` 的指令替换为从 `X18` 取值。普通 Mach-O 仍由 ikernel 在加载时扫描。P5 按改写所需的信息选择处理阶段。

| 阶段 | 处理范围 |
| --- | --- |
| 固件准备与 APK 构建 | 对苹果系统库和自研公共库，在打包前统一处理与加载地址、设备和进程配置无关的固定替换。各进程映射同一份处理后的文件。 |
| IPA 安装与升级 | 对用户应用及其私有依赖，在安装暂存目录处理适用的固定替换，保留原始 IPA。收益主要来自减少重复启动扫描。 |
| 进程启动与运行 | 保留依赖实际映射地址的 SVC、TSD 跳板，以及依赖设备能力或进程图形配置的处理。仅对已完成对应改写的代码范围跳过重复扫描。 |

预处理沿用加载器对镜像、可执行区间和指令语义的判断。先统计各库命中的指令和涉及的宿主页，再决定哪些改写值得前移。未命中指令的库无需为减少写时复制而重写。

## 视频编解码服务规划

[视频服务设计](video-service.md)区分 VideoToolbox 进程内能力查询与跨进程会话。普通应用保留原生客户端，RuntimeServices 的独立视频进程实现服务协议和帧交付，Android Host 提供 MediaCodec。

## Android 与 Guest 的通信边界

工作区服务和面板负责组合四个平级模块。各模块拥有业务协议、连接和生命周期。

| 模块 | 职责 | 连接与释放 |
| --- | --- | --- |
| [HostLink](hostlink.md) | 触控、输入、传感器、音频和网络等硬件桥接 | 低频设备按对端和消息类型复用通道，流式设备独立处理背压 |
| GPU | 图形加速、驱动及图形资源 | GpuHost 管理 GPU 进程及其抽象 UDS，工作区停止时回收 |
| [Display](display.md) | 显示缓冲区交付和呈现 | 使用独立 SOCK_SEQPACKET 传递 AHardwareBuffer 和同步栅栏，暂停时分离 Surface，结束时关闭监听 |
| [RuntimeControl](runtime.md#runtimecontrol-应用控制) | 应用、进程与场景控制 | 工作区持有双向 UDS，Guest 汇总各屏场景与后台需求，推送进程、实际退出和副屏状态 |

四个模块按需使用[本机 IPC 基础模块](ipc.md)的套接字、文件描述符传递和协议生成能力。CarPlay 配对确认、证书验证由各自的服务持有端点。进程内的图形资源继续使用共享内存和文件描述符。
