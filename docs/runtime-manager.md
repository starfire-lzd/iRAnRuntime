# P1.1 统一 Guest 启动与系统服务

[实施路线图](runtime-roadmap.md)将本阶段安排在 P1 多应用生命周期之后、P2 多屏场景之前。本文描述目标设计。现有实现见[服务目录](services.md)和[运行流程](runtime.md)。

同一次 Runtime 运行期间，Guest 只有一个 PID 1、一份应用目录和一个 Bootstrap 服务命名空间。采用方案 B，三个逻辑模块对应两个核心进程。RuntimeManager 担任 PID 1，RuntimeServices 是独立的自研服务宿主，二者按需链接同一份 XPC 静态库。IPA 继续通过系统 Framework 和苹果原生 libxpc 访问各自的服务名、端口和协议。接入车机只改变设备、连接和场景状态。

**服务实现归属**　已有自研服务继续由项目维护。合并时迁入 RuntimeServices，确需独立进程时保留自研程序。缺失的协议和行为在自研实现中补齐，不改用同名 iOS 原生守护进程，也不引入原生服务兜底。苹果原生 Framework 和 libxpc 继续承担客户端调用与通信职责。

## 一、取消启动器生成

ikernel 直接执行 RuntimeManager。固件服务声明、启动策略与应用选择分别由下列组件处理。正式包和独立探针共用该入口。

| 职责 | 接管位置 |
| --- | --- |
| 选择启动程序、传递初始应用和其他应用的命令行参数 | [RuntimeService](../app/src/main/java/dev/iosruntime/ikernel/RuntimeService.java) 只启动 ikernel 和固定入口 `/usr/local/bin/runtime-manager`。应用启动请求通过 [RuntimeControl](runtime.md) 传递 Bundle ID |
| 固件服务选择、Mach 名称、参数、身份和环境 | [RuntimeManager](../guest/runtime-manager/main.c) 读取同版固件的 launchd.plist，按需解析服务。随包补充声明记录自研提供方、依赖和必要差异 |
| 应用路径、容器、升级与卸载 | 从[应用目录](application.md)加载已提交的安装记录，复用原生登记流程。目录变更按事件同步，不轮询文件 |
| 首屏目标、应用激活与切换 | SceneHost 先建立控制端点，待目录和必需服务就绪后接收首个启动请求。复用 P1 的请求编号、响应和进程快照 |
| 动态库注入与应用环境 | 主应用和后续启动的应用共用一套进程环境构造。应用能力来自声明，设备状态通过事件更新 |
| 独立探针和调试参数 | 探针调用同一启动入口，专用样本和诊断选项留在测试路径 |

### 切换顺序

1. 以当前固件核对服务清单。逐项保留 Label、MachServices、Program、ProgramArguments、运行用户、persona、环境变量、按需启动、退出回收及 ResetAtClose 语义。一个任务发布多个名称时只初始化一次。自研实现接管某个名称后，原生进程不再重复注册。
2. 解除 PID 1 对首个应用和首个窗口的依赖。按启动依赖建立 Bootstrap、应用目录和控制端点。空目录也能启动、查询状态和停止。首页可先发起启动，控制连接就绪后再投递请求。禁止让控制端点等待首个应用启动，同时又让应用等待控制端点。
3. 让 Debug、Release、独立探针直接启动 RuntimeManager。删除 `scripts/generate-runtime-launcher.py`、生成的 `launch.c`、两个启动器及其 Gradle 输入、编译签名和打包步骤。同步更新 `scripts/package-runtime-assets.py`、`scripts/resume-app.sh`、`guest/runtime-render/test-backboard.sh` 与对应测试。
4. 用固件声明和实际服务查询验证新入口。构建工具只准备资源，设备端无需 Python。禁止把原有长参数表换成另一份按手机和车机分别生成的启动清单。

## 二、三个模块与两个核心进程

| 模块 | 交付物 | 职责 |
| --- | --- | --- |
| RuntimeManager | `/usr/local/bin/runtime-manager`，Guest PID 1 | 读取声明、维护应用目录和进程表、创建与回收进程、监督 RuntimeServices。使用 XPC 库提供 Bootstrap 服务 |
| XPC | `guest/xpc/` 下的独立静态库 `libruntime_xpc.a` | 提供 Bootstrap、服务名注册、端口权利管理、查找与 check-in、原生监听器和连接生命周期接口 |
| RuntimeServices | `/usr/local/bin/runtime-services`，由 PID 1 管理的独立 Guest 进程 | 注册并承载全部可合并的自研服务，管理业务状态、请求、订阅、队列和资源释放 |

两个进程指系统管理和自研服务宿主。用户应用、确需独立身份的组件和必要的固件进程另计。RuntimeServices 的 PID 由系统分配，不假定为 2。XPC 静态库不启动第三个进程。

```text
Guest 进程与通信关系

RuntimeManager（PID 1）── 创建、监督、回收 ──→ RuntimeServices（独立 PID）
  XPC 库 · Bootstrap 端 ←──── check-in ───── XPC 库 · 服务端
       ↑                                     ├── DNS 监听器与业务
       │ 按名称 lookup                        ├── Trust 监听器与业务
       │                                     └── 其他自研服务
IPA · 原生 Framework / libxpc ── 独立 Mach 端口 ──→ 对应服务监听器
```

### 静态库与构建边界

- 沿用单 `:app`。Gradle 独立构建 XPC 静态库，按 Guest 目标 ABI 声明源码、头文件、构建脚本、归档输出及两端链接依赖。独立构建入口复用同一构建逻辑。APK 部署两个签名后的 Mach-O 程序和声明文件，静态库只参与链接。
- 公共头文件只放类型和接口声明，实现放入独立的 C 或 Objective-C 编译单元。Bootstrap 端和服务端分别编译，按需链接。沿用苹果 libxpc 处理业务消息，保留现有 Bootstrap 协议兼容。已有 `guest/runtime-xpc/` 回声探针继续作为测试客户端或服务端。
- XPC 库不引用 RuntimeManager 或任何业务服务。注册表按名称返回提供方和激活请求，进程启动决策由 RuntimeManager 执行。RuntimeServices 持有业务模块描述表和启停入口。新增服务只增加声明、实现和注册项，不在 PID 1 内添加服务名判断。
- 静态链接不会共享进程内存。Bootstrap 端维护名称、端口和提供方归属，RuntimeServices 保存监听器、客户端和业务状态。进程表以 PID 1 为准，跨进程查询与订阅复用已有 Mach 或原生 XPC 接口。

[HostLink](hostlink.md)、GPU、Display、RuntimeControl 继续平级，按需复用[IPC](ipc.md)。跨环境本机套接字使用 UDS，保留图形缓冲区及同步栅栏的专用传递方式。Guest 内部继续使用 Mach 和原生 XPC。

### 运行时不区分手机与 CarPlay

- RuntimeManager 接收服务查询、进程请求和设备能力变化。启动参数中没有工作区模式，进程管理器不根据车机连接状态选择整套启动路径。
- 主屏、外接屏分别登记为显示设备。显示尺寸、输入焦点、编码和音频路由归各自组件。车载连接服务可在外接屏出现前按连接请求启动，协商完成后发布显示设备。接入普通虚拟屏不会自动启用车载协议。
- SceneHost 根据应用声明、目标显示和角色创建场景。已运行应用优先复用进程。断开时撤销对应场景、订阅和设备，保留主屏、其他应用及 PID 1。
- 连接状态通过可订阅事件传递，覆盖应用先启动、车机后接入的情况。必须在进程启动时加载的桥按应用能力准备，相关功能随场景激活和释放。不得通过重启应用补载车载能力。

P1.1 验证统一启动、服务按需激活和设备事件不重启 Runtime。P2 验证多屏显示与独立交互，P3 验证真实车机连接和断开重连。

## 三、跨进程注册与独立服务生命周期

1. **建立服务目录。** RuntimeManager 从固件和补充声明建立服务名到提供方的映射。所有合并项指向同一个 RuntimeServices 任务。按任务去重启动，并发查询多个名称不会产生多个宿主。Bootstrap 必须能接收请求后才启动依赖它的服务。
2. **交接端口。** RuntimeServices 继承 Bootstrap 端口。各模块使用原生 libxpc 为原有 Mach Service Name 分别建立监听器，向 PID 1 执行 check-in。Bootstrap 按实际提供方身份交付接收权，客户端通过 lookup 取得发送权。每个端口只有一个接收方。
3. **投递请求。** IPA 沿用原生 Framework、服务名、消息格式、请求关联、通知与错误语义。业务请求直接到对应监听器，PID 1 不转发。直接 Mach 协议仍走 Mach。服务共享宿主事件循环，按需初始化业务资源，耗时操作使用各自队列。
4. **独立停止。** 断开客户端只释放其请求与订阅。停用一个模块时撤销该模块的监听和连接，按声明处理接收权及 ResetAtClose，下一次激活重新登记。不得退出整个宿主或影响其他模块。
5. **宿主异常退出。** PID 1 回收子进程，清理失效端口和旧代次的待处理请求，按服务声明重新启动唯一宿主。客户端收到连接中断或失效后按协议恢复，重新查找并订阅。旧连接不得向新会话交付结果。恢复期间 PID 1 与应用进程保持运行。
6. **完整关停。** PID 1 停止重新拉起服务，通知 RuntimeServices 逆序停用模块，回收监听器、连接和端口后退出。PID 1 回收子进程并关闭 Bootstrap。

### 首批迁移

将 DNS 与 Trust 的服务实现、生命周期队列和链接依赖从 PID 1 移至 RuntimeServices。保留 `com.apple.dnssd.service` 和 `com.apple.trustd` 两个名称。将声明中的内置服务映射改为同一宿主任务，移除 PID 1 中的业务分发和重复监听。先验证两个真实客户端并发访问、单服务重启及服务宿主故障恢复，再迁移其余自研服务。

同一宿主的多个监听器共享进程身份和故障域。独立端口不提供独立审计身份。确需不同 persona、权限、应用 Bundle 上下文或独占主循环时保留最小独立边界，并记录可复现依据。禁止伪造调用方或服务端身份。

## 四、自研程序去留

表中所有合并项均进入 RuntimeServices。按正式 APK 的调用方和服务协议决定去留。构建产物数量与同时运行的进程数量分别统计。

| 当前程序 | P1.1 处理 | 保留的行为或合并条件 |
| --- | --- | --- |
| `launch-backboard`、`launch-wireless` | 删除 | RuntimeManager 直接成为 PID 1 |
| `RuntimeManager` | 统一入口 | 链接 XPC 库的 Bootstrap 端，管理进程和退出回收，不链接自研业务服务 |
| [idroid-dns](../guest/runtime-services/dns/idroid-dns.c) | 首批合并 | 保留解析、异步结果、取消和客户端断开处理 |
| [runtime-trustd](../guest/runtime-services/trust/main.m) | 首批合并 | 保留原生 XPC 客户端协议和 AndroidTrustService 验证通道，回归成功和失败结果 |
| [runtime-board-xpc](../guest/runtime-services/board/service.m) | 合并 | 对外保留 RunningBoard XPC，通过 Mach 向 PID 1 查询和订阅进程状态，核对断言和进程代次 |
| [MobileGestaltHelper](../guest/runtime-services/mobilegestalt/service.m) | 合并可共享的查询逻辑 | 核对调用者对身份、返回类型和设备属性的要求 |
| [runtime-installer](../guest/runtime-manager/register-applications.m) | 目录变更时短时运行 | LaunchServices 以 mobile 身份初始化，登记请求的 targetUserID 取进程 UID 501。完成原生查询校验后退出，PID 1 应答，Host 清除待注销记录 |
| [runtime-carplay-prompt](../guest/runtime-services/carplay-prompt/) | 合并配对请求管理 | 保留独立请求关联、取消、超时和 Android 确认界面 |
| [runtime-acc-transport](../guest/runtime-services/acc-transport/) | 合并可共享的传输逻辑 | 设备接入、断开及阻塞读写不能影响 PID 1 |
| [runtime-ea-consumer](../guest/runtime-ea-consumer/) | 按连接需求启动 | ExternalAccessory 通过应用主 Bundle 的 UISupportedExternalAccessoryProtocols 识别使用方 |
| [runtime-scene-host](../guest/runtime-scene-host/) | 独立运行 | UIKit 主线程和 FrontBoard 场景使用 mobile persona。进程状态统一归 RuntimeManager |
| `runtime-carplay` | 核对探针调用后移出正式包 | 与原生 CarPlay.app 分开核对，保留必要的专项测试 |
| `RuntimeDisplay`、`RuntimeRender` | 隔离到 Debug 或专项探针 | 保留正式 Display、GPU 链路，验证 Release 不再携带诊断程序 |

[LocationService](../guest/runtime-services/location/README.md) 在 RuntimeServices 内提供同步授权查询和定位订阅端口。应用通过原生 CoreLocation 访问服务。[MotionService](../guest/runtime-services/motion/README.md) 接入原生 CoreMotion 的 IOHID 路径。文本编辑由 RuntimeServices 的 TextInputService 通过原生 RTI 接入；后台执行资格由 RuntimeBoard 与 RuntimeManager 管理。

[TextInputService 文本输入设计](../guest/runtime-services/text-input/README.md) 在 RuntimeServices 内复用原生 RemoteTextInput 服务端，由 Android 输入法提供键盘和候选词。场景焦点归 RuntimeSceneHost，编辑状态归 UIKit。

原生守护进程按实际调用与依赖激活，不整批常驻。优先复用已有服务能力，保留 lsd 等已验证的原生查询路径。对保留的独立程序在[服务目录](services.md)记录调用方、启动条件、退出条件和具体隔离依据。

## 五、阶段验收

| 顺序 | 验证场景 | 通过条件 |
| --- | --- | --- |
| 1 | 干净构建 Debug 和 Release，检查 APK 和独立探针 | 核对两个可执行文件的链接记录，确认使用独立 XPC 静态库，PID 1 不含 DNS、Trust 业务实现。检查 APK 清单和固件导入目录，排除旧启动器和已合并服务的独立程序。无用户 IPA 也可构建，标准 APK 在 K70 上无需补文件 |
| 2 | 空目录启动、导入两个普通 IPA、交替激活、退出重启 | 入口直达 PID 1，目录与进程快照一致。单个应用退出不影响另一个应用，P0、P1 行为保持 |
| 3 | 同一客户端并发访问 DNS 和信任服务，再增加第二个客户端 | 从原生调用方获得正确响应，两个服务端均为 RuntimeServices 的 PID，且不同于 PID 1，端口独立。取消查询、断开客户端、停止并重启其中一个服务均不影响另一个 |
| 4 | 单独终止 RuntimeServices，保留 PID 1 和应用 | 只重建一个宿主，两个服务重新 check-in，旧连接失效，新连接能完成查询和订阅，PID 1 与应用代次保持 |
| 5 | 接入和移除外接设备，重复连接，停止并重新启动 Runtime | 同次运行内 PID 1 和原应用代次保持，设备退出后释放专属资源。完整停止后无残留进程、监听或重复注册 |
| 6 | 逐项核对正式包、进程树与资源开销 | 每个自研程序有去留结论。合并项不再独立拉起，探针不进 Release。保留项有可复现的依赖依据 |

在同一台 K70、同版固件及相同应用下，对比改造前后的空闲、单应用、双应用和外接设备接入状态。记录 Guest 进程数、总 PSS、线程数、空闲 CPU 和首次服务响应时间。按实际进程与内存变化判断收益，P5 继续精简常驻进程，优化自研服务的资源占用。

## 设备状态与首帧

RuntimeSceneHost 通过 RB_DEVICE 通知 PID 1。RuntimeServices 使用 RB_WATCH_DEVICE 订阅，收到当前快照后按接入状态启停配对提示和配件传输。PID 1 在宿主退出时释放订阅端口。新宿主订阅时直接取得当前状态。

外接工作区激活后允许接收端稍后加入。SceneHost 通过图层观察回调取得首个内容上下文，断开时撤销观察、可见性引用和场景。应用进程退出后，PID 1 回收由该应用领取的 Mach 名称对应的端口，后续接入可以重新 check-in。设备就绪、取得内容图层和接收端实际呈现分别验收。

## K70 资源采样

同一台 K70、同版固件，统计运行 ikernel 的 Android 进程。PSS 取各进程 smaps_rollup 之和，CPU 为 5 秒内进程用户态和内核态时间占一个核心的百分比。单应用启动 RuntimeMulti 1.1，双应用在此基础上切换至高德地图 17.06.0。接入状态为 RuntimeMulti 前台并启用无线设备，包含接入阶段开销。

| 场景 | Guest 进程 | 线程 | PSS（KiB） | CPU（%） |
| --- | ---: | ---: | ---: | ---: |
| 改造前单应用 | 13 | 143 | 309004 | 2.57 |
| 改造后单应用 | 11 | 132 | 449127 | 4.94 |
| 改造前双应用 | 15 | 298 | 1232577 | 43.89 |
| 改造后双应用 | 13 | 295 | 1411755 | 47.60 |
| 改造后首次空目录启动 | 12 | 130 | 504989 | 2.76 |
| 改造后无线设备接入 | 24 | 355 | 683139 | 143.99 |

单应用和双应用各减少两个进程。单次采样中总 PSS 和 CPU 均上升。双应用状态下 SceneHost 的 PSS 为 154542 KiB，其中文件映射占 147581 KiB，RuntimeServices 的 PSS 为 12026 KiB。空目录首次启动与外接设备没有改造前的同口径样本。

全新安装 Debug 后，从系统文件选择器导入三份 IPA。两个并发客户端从创建 XPC 连接起计时，DNS 首次确认分别为 2.318 ms、3.142 ms，Trust 首次有效证书响应分别为 26.660 ms、36.738 ms。DNS 确认只代表受理，最终解析结果由探针独立断言。改造前未记录同口径响应时间。

## K70 生命周期验收

- Debug 全新安装后空目录启动，PID 1 登记 255 个服务名。普通 IPA 经文件选择器导入，LaunchServices 对三个应用均返回 LSRecordPromise，错误为空。
- 双客户端并发请求后单独重启 DNS，宿主 PID 4 保持。终止宿主后仅创建 PID 15，四个常驻 Mach 名称分别重新领取端口。两客户端仍在 PID 14，取消与重连后复测通过。
- RuntimeMulti 的 PID 19、代次 4 收到退出回调，正常退出状态为 0。重启为 PID 20、代次 5。高德地图保持 PID 16、代次 3，挂起的测试应用恢复后保持 PID 14、代次 2。
- 两轮无线设备接入均取得 CarPlay 桌面内容图层。桌面进程先后为 PID 18 和 31，原应用 PID 12、宿主 PID 3 保持。每次断开均释放配对监听端点。完整停止后未发现 ikernel 或 GPU 进程及所测 UDS 监听端点。
- 外接接收端的实际呈现、地图操作和重连由 P3 单独验收。
