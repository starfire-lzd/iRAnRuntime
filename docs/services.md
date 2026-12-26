# 系统服务与依赖入口

本页按职责定位实现。自研独立程序（Manager、Services、Installer、SceneHost、EA Consumer）和独立诊断默认使用 arm64；注入原生进程的 RuntimeTouch、RuntimeCarPlay{Pairing,Session,Service,App} 及 RuntimeAudio、H264H7 插件使用 arm64e，匹配原生进程 ABI。架构与静态库选择见[客体架构规则](guest.md#客体架构规则)。固件服务名、Mach 服务和启动条件以同版固件的 launchd 声明及项目对它的选择为准。表中顺序不代表所有服务都要在启动时拉起。

| 组件 | 运行位置与职责 | 依赖或调用关系 |
| --- | --- | --- |
| [HostLink](hostlink.md) | 硬件设备桥接 | HostDevices 管理设备，面板和网络通道分别复用低频消息 |
| GPU | 图形加速和资源 | GpuHost 管理驱动选择、GPU 进程和就绪检测，ikernel 使用 GPU 命令通道 |
| [Display](display.md) | 缓冲区交付与呈现 | DisplayLink 管理 Surface 和显示连接，display-relay 转交缓冲区句柄与同步栅栏 |
| [RuntimeControl](runtime.md#runtimecontrol-应用控制) | 应用、进程与场景控制 | 连接 RuntimeSceneHost，按请求编号接收结果和进程快照 |
| PromptLink | Android 桌面配对卡片 | RuntimeService 监听 carplay-prompt.sock，以悬浮卡片处理逐次选择与取消；离开运行面板后继续显示，确认请求 60 秒超时 |
| [SharingServices](../guest/runtime-services/carplay-prompt/README.md) | RuntimeServices 内的配对卡片显示协调 | 监听 `com.apple.SharingServices`，处理原生 SFClient 的 prox-card 事务；提示通道就绪时接受单个请求方，连接或面板断开时释放 |
| RemoteAlert | SceneHost 内的原生系统界面服务 | 复用 SBRemoteAlertHandleServer 的 BoardServices 协议与鉴权；按 providers 声明选择实际提示提供方，Android 卡片显示与原生 presenter 就绪后才回报激活 |
| AndroidTrustService | 证书验证 | Android 绑定服务监听 runtime-trust.sock，接收 RuntimeServices 中 Trust 模块的验证请求 |
| RuntimeAssets、RuntimeService、RuntimeUpdateReceiver | Android 主源集，释放随包资源、管理工作区进程 | [Android 实现](../app/src/main/java/dev/iosruntime/ikernel/) 读取资源清单，启动 GPU、视频解码与 ikernel，停止时回收进程组；更新接收器处理 APK 更新后的运行状态 |
| RuntimeFirmwareConsent、RuntimeFirmware、FirmwareArchive、fwprep | Android 主源集与随包原生工具，首次固件下载和环境准备 | 正式启动入口先确认 Apple 软件许可；运行服务下载官方 IPSW 所需成员，调用 `fwprep runtime` 按随包资源清单准备系统目录，再由 RuntimeAssets 部署项目组件；停止时中断下载与准备进程 |
| [IpaTaskActivity](android-navigation.md) | IPA 独立任务和固定快捷方式 | 文档根页和面板按数据容器 UUID 恢复安装身份，RuntimeService 收到任务移除时经 RuntimeControl 关闭对应手机场景 |
| RuntimeHomeActivity、NativePanelActivity | Android 主源集，首页、显示、输入与硬件桥 | 首页选择或恢复工作区；面板连接显示、音频、定位、Wi-Fi 和蓝牙桥，确认无线连接 |
| HostActivity、LiveSurfaceActivity | Android Debug，内核与图形诊断 | 独立探针入口，不参与正常桌面启动 |
| [RuntimeManager](../guest/runtime-manager/main.c) | Guest 自研，创建进程并管理服务 | 注册 Bootstrap 服务，处理按需启动和退出。按宿主和进程实例启动系统 ExtensionKit 扩展，按 PID 分发端口 |
| [RuntimeServices](../guest/runtime-services/) | 自研服务宿主 | DNS、Trust、RuntimeBoard、MobileGestalt 各自接收 XPC 请求，配对提示和配件传输按设备状态启停 |
| [TextInputService](../guest/runtime-services/text-input/README.md) | RuntimeServices 内的文本输入子服务 | 使用固件 RTIInputSystemService 监听 com.apple.remote-text-editing-legacy。通过 RuntimeBoard 与 RuntimeSceneHost 确认编辑目标，经 HostLink 交换编辑状态。按屏向 RuntimeSceneHost 登记编辑焦点，重建后通知场景恢复，换屏或面板断开时废弃旧编辑编号和待发操作，删除前清除旧拼写标注，通过 RTI 将组合与确认交给 UIKit |
| [硬件权限](../guest/runtime-services/permissions/service.m) | RuntimeServices 内的 com.apple.tccd 服务 | 处理 kTCCServiceMotion 和 kTCCServiceMicrophone 的授权预检和请求，核对调用方用途声明与 Android 权限。RuntimeBoard 按硬件状态撤销受影响的执行资格 |
| [MotionService](../guest/runtime-services/motion/README.md) | RuntimeServices 内的运动子服务 | 接收面板采样间隔，向 IOHID 提供运动和气压数据。ikernel 按 TYPE_PRESSURE 调整 24B156 的气压能力位，原生 CMAltimeter 计算相对高度。罗盘校准查询归 LocationService |
| [LocationService](../guest/runtime-services/location/README.md) | RuntimeServices 内的定位、航向与[磁场校准](../guest/runtime-services/location/README.md#罗盘校准)子服务 | 缺少 CPAS 时回复错误 103，实时偏置另行查询。原生 CoreLocation 通过 registration 和 synchronous 两个端口访问同一份[定位记录](../guest/runtime-services/location/README.md#定位记录)，受监督宿主重建时 Bootstrap 保留两个端口，AndroidLocationBridge 由 RuntimeService 持有，硬件重连后按当前授权恢复订阅。使用独立 [LocationTrace](analysis/locationd/10-device.md) 对照回调、缓存和授权事件 |
| [Guest XPC](../guest/xpc/) | Guest arm64 静态库 | RuntimeManager 链接 Bootstrap，RuntimeServices 链接 Listener；NSXPC 服务使用 Foundation 接口 |
| AppManager、IpaArchive | Android 应用目录与 IPA 处理 | 首页通过 ContentResolver 复制 IPA，Host 进程内解析、解压并创建容器元数据，通过 RuntimeControl 同步原生注册 |
| [RuntimeInstaller](../guest/runtime-manager/register-applications.m) | Guest 自研，导入应用记录 | 读取普通应用目录，通过原生 LaunchServices 登记、撤销并查询 |
| lsd、installd、containermanagerd | Guest 原生，应用查询、安装与容器管理 | 使用固件服务声明、安装记录和容器元数据 |
| iconservicesagent | Guest 原生，生成和缓存图标 | 依赖应用目录、图标资源和服务用户目录 |
| [RuntimeBoard](../guest/runtime-services/board/service.m) | Guest 自研，进程句柄、宿主查询、[执行与资源断言](runtime-board.md)、应用及系统守护进程的状态订阅和退出通知 | 接受 RunningBoardServices 的 XPC 请求及 [audiomxd 后台播放断言](../guest/runtime-services/board/README.md#后台播放断言)，通过[执行请求接口](../guest/runtime-services/board/execution.h)统一管理短任务、播放和定位的执行资格，RuntimeManager 结合各屏可见性协调挂起与恢复 |
| [RuntimeSceneHost](../guest/runtime-scene-host/main.m) | Guest 自研，工作区与图层协调 | 按显示器管理场景和可见性，按层级合成场景内窗口，保留后台窗口并按 renderID 恢复上下文，登记键盘工作区，输入服务重建后恢复前台编辑场景，向 FrontBoard 请求应用退出，按进程代次清理图层 |
| backboardd | Guest 原生，显示和输入 | 通过 IOKit、HID 和图形桥接访问宿主设备 |
| configd、wifid | Guest 原生，网络配置与无线状态 | [网络设备与路径](network.md) |
| com.apple.systemstatusd | Guest 原生，按需启动 | 接收 audiomxd 的麦克风使用归属和系统状态请求 |
| com.apple.pluginkit.pkd | Guest 原生，按需以 mobile 身份启动 | RuntimeInstaller 登记应用内 PlugIns，pkd 依赖同版 PlugInKitDaemon 和扩展点声明。RuntimeBoard 核对启动者，PID 1 管理[扩展子进程](../guest/runtime-manager/README.md)和按宿主隔离的服务端口 |
| audiomxd、mediaremoted、mediaplaybackd | Guest 原生，按需启动，管理音频会话和播放，独立于车载连接 | audiomxd 加载同版固件的 [VirtualAudio.plugin](dependencies.md#原生虚拟音频设备) 和 [音频输入输出插件](../guest/runtime-audio/)，通过 /dev/idroid-audio 向 RuntimeService 持有的 [AudioLink](hostlink.md#音频输出) 交付 PCM。AudioLink 记录首个非静音帧播放时的 Android 路由和音轨释放，应用端口由原生 AVAudioSession 查询。MicrophoneLink 按 HAL 读请求启停 AudioRecord |
| [视频服务](video-service.md) | 隔离 Guest 的 `runtime-services --video` 独立接收编码、视频解码和图片解码首包 | [探针声明](../tests/video/provider.plist) 由 RuntimeManager 按需激活。正式远程会话待接入 |
| H264H7.videoencoder | Guest 系统插件，向 VideoToolbox 注册 `ftvc` 显示编码器及通用 `avc1`、`hvc1` 编码器 | [视频编码](../guest/runtime-video/README.md)，通过 `/dev/idroid-video-encoder`、`avc.sock` 和 VideoEncoderLink 使用 Android MediaCodec |
| carkitd、airplayd | Guest 原生，车载连接和投屏 | [车载专项说明](carplay-runtime.md)，依赖实际连接和媒体通道 |

## CarPlay 服务与进程内桥接

车载后台服务不设置 `DYLD_INSERT_LIBRARIES`。RuntimeServices 的 ACC 模块读写 `/dev/idroid-bt`，将 Android RFCOMM 字节交给原生 accessoryd；carkitd、airplayd 和 ACCCarPlayService 执行各自的原生服务入口，Keychain 请求交给 securityd。RuntimeManager 已处理嵌入式 XPC 的服务信息查询和 check-in。

应用侧桥接按场景能力声明加载，不按应用包名添加适配。

| 动态库 | 加载位置 | 职责 |
| --- | --- | --- |
| RuntimeTouch | 声明 CarPlay 模板场景的应用 | 从面板接收触摸，在目标 CPWindow 中投递 UIKit 事件 |
| RuntimeCarPlayApp | 声明 CarPlay 模板场景的应用 | 接通场景与本地模板宿主，提供窗口及地图、列表、搜索模板提交 |

airplayd 使用原生会话实现，不注入 Session 库。其服务声明通过 `RUNTIME_LISTENER_INTERFACE=en0` 指定未限定地址的网络监听使用 Wi-Fi，Android Host 为套接字绑定对应 Network。明确指定的源地址和接口优先，其他服务沿用各自的网络选择。RuntimeCarPlayDesktop 属于独立桌面探针，不在正式 APK 的默认注入链中。

### 系统层收敛顺序

1. **验证原生 Keychain。** 核对 SecItem 增删改查、跨进程读取和进程重启后的持久化；缺口落在 securityd 依赖的内核与 AKS 层。
2. **提示启动接入系统服务。** RuntimeServices 提供 Sharing 的 prox-card 事务和原生 setupPromptDirector 的 presenter。SceneHost 在现有 FrontBoard 域提供 RemoteAlert；`RemoteAlertProviders` 将原生定义路由到实际提示提供方，桌面卡片通过 Android 悬浮窗显示，保留按请求登记和逐次用户确认的时序。
3. **触摸统一交给 BackBoard。** 通用 HID 输入已有实现，CarPlay 仍依赖进程内 CPWindow。补齐车载显示的 HID 路由、焦点与 windowScene 后，撤销 RuntimeTouch。
4. **模板宿主收进场景服务。** SceneHost 已能创建 CarPlay 场景，但尚不能替代本地 CPTemplateProviding。补齐真实 listener endpoint 和模板宿主协议后，将模板管理收进系统服务，撤销 RuntimeCarPlayApp。

嵌入式服务的配置响应与 check-in 按实际请求补齐通用 XPC 语义。ACCCarPlayService 的连接时间事件与会话处理分别验证。

### 已知限制

原生 Keychain 持久化、配对提示启动、嵌入式配件服务、车载 HID 路由和完整模板端点尚未完成端到端验收。RuntimeCarPlayPairing、RuntimeCarPlaySession 和 RuntimeCarPlayService 保留源码与构建产物，正式后台服务不加载它们。独立桌面探针的渲染和触摸结果不能替代正式 APK 的车载验收。

## 如何追踪一个组件

1. 从 [Gradle 任务](../app/build.gradle)定位 [Guest CMake 目标](../guest/CMakeLists.txt)或固件输入。组件目录声明源文件、静态库、框架和签名权限，[APK 资源打包](../scripts/package-runtime-assets.py)决定部署路径。
2. 在[固件读取器](../guest/runtime-manager/firmware.c) 和[补充声明](../guest/runtime-manager/providers.plist) 中核对服务标签、启动参数、运行用户和注册的 Mach 名称。
3. 在 RuntimeManager 的服务启动和退出路径核对实际提供者。区分资源未打包、服务未注册、进程退出和客户端未连接。

## 随包服务链

RuntimeManager 直接作为 Guest PID 1 运行。系统服务读取同版固件的 `/System/Library/xpc/launchd.plist`，补充声明选择任务、注册自研服务、声明依赖及设备接入时需要激活的提供方。一个任务的多个 Mach 名称共用进程，各自维护端口。

RuntimeSceneHost 使用 UIKit 主线程、FrontBoard 和 mobile persona，独立管理显示与场景。RuntimeInstaller 以 mobile 身份调用 LaunchServices 并按真实 UID 指定登记用户，安装目录变更时启动，登记完成即退出。ExternalAccessory 从主 Bundle 读取支持的协议，EA Consumer 使用自己的应用目录和 Info.plist，仅在接入期间启动。

RuntimeServices 是 RuntimeManager 监督的单一服务宿主。DNS、信任服务和 RuntimeBoard 使用独立端口和串行监听队列，MobileGestalt 使用 NSXPCListener。RuntimeServices 通过 RB_WATCH_DEVICE 获取设备状态快照，后续变化由 PID 1 推送。宿主退出时 RuntimeManager 回收对应端口并重建宿主，工作区停止期间关闭重启。

## 已知限制

NativePanelActivity 持有硬件桥，RuntimeService 持有 GPU 和 Guest。返回首页保留面板实例和会话，停止或启动失败结束面板并清理资源；系统销毁面板后的无线恢复仍需设备验收。

原生网页组件的扩展点资源、LaunchServices 注册、CFNetwork 公共后缀数据及验证入口见 [原生网页组件](../guest/runtime-webkit/README.md)。
