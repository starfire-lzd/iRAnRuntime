# 独立 QuartzCore 渲染服务

RuntimeRender 是用 iOS SDK 构建的 arm64e 客体。测试将 `com.apple.CARenderServer` 的提供方加入 `/usr/local/share/runtime/providers.plist`，由 RuntimeManager 按需启动。它通过
QuartzCore 原生 check-in，创建 CAWindowServer 并注册名为 `iOSRuntime` 的
320×240 虚拟显示。客体通过自身的 bootstrap namespace 查询服务，直接在
QuartzCore 的 Mach 端口上通信。

以下记录适用于独立显示探针。日常运行从 [APK 首页](../../README.md#构建和安装)进入，正式多屏能力按[显示与场景设计](../../docs/display.md)验收。

## K70 复验

在已准备好 iDroid shell root 的 K70 上运行

```sh
ANDROID_SERIAL=aeeed727 guest/runtime-render/test.sh
ANDROID_SERIAL=aeeed727 guest/runtime-render/test.sh --require-pixels
```

两次测试以 `/data/local/tmp/iosruntime-ikernel` 下的固件 root 为基线，顺序运行。
脚本通过 `test-backboard.sh` 创建隔离根目录，构建并部署 RuntimeManager、RuntimeServices 和测试客体，以 `--probe-exec` 启动查询客户端；结束后清理隔离目录。通过
`IOSRUNTIME_DEVICE_ROOT` 可指定其他已准备的设备目录。

默认测试验证独立客户端能在 CADisplay 中找到命名虚拟屏，建立有效 CAContext，
提交蓝色和红色事务，并在 ikernel 日志中看到 QuartzCore 接收相应的两个
`40002` 消息。K70 已通过，日志在 `build/runtime-render/bootstrap.log`。
跨进程 `40232` 收到带 OOL 显示属性的 56 字节 `40332` 回复。

严格像素测试要求原生显示的 IOSurface 在两次事务后分别有至少 90% 的像素呈不透明
蓝色和不透明红色。通过后会从设备导出两张 PPM。图层目标的回读用于定位问题。
当前退出码为 2，帧计数为 0。显示渲染接口返回成功，回读像素仍为透明黑，
按 context 和 layer 指定目标的渲染接口返回失败。接入 K70 上的 Turnip gpu-host
后也未观察到图形管线创建或有效像素，设备日志保留在
`/data/local/tmp/iosruntime-ikernel/render/gpu/host.log`。

## 原生显示进程与验收边界

K70 已安装的 `dev.carplayruntime` 自带原固件的 launchd 作业缓存。该缓存将
`com.apple.CARenderServer`、`com.apple.backboard.display.services`、HID 服务及虚拟
帧缓冲服务分配给 `/usr/libexec/backboardd`；`com.apple.frontboard.systemappservices`
由 SpringBoard 提供。backboardd 按 mobile、Interactive、RunAtLoad 和 KeepAlive
启动，声明 HID matching 事件、corebrightness 远程服务及 backboardd conclave。
二进制链接 IOMobileFramebuffer、IOKit、IOSurface、QuartzCore、BackBoard HID 框架
和 RunningBoardServices，并引用 FrontBoard workspace、应用启动和可见性服务。
这些是独立启动前需区分的服务和硬件接口。下文列出 K70 上已实测的依赖边界。

原始 backboardd 和 SpringBoard 的签名均包含
`com.apple.QuartzCore.displayable-context`。QuartzCore 24B156 根据真实调用方的
audit token 查询该权限，然后才将 displayable context 挂到目标显示。
仅运行 RuntimeRender 的虚拟显示探针验证了 CALayerHost 可以关联远端 context，
但两者的 context displayId 均为 0，窗口服务器对虚拟屏中心的命中测试也无 context。
已验收的边界是原生服务、显示枚举、跨进程 context 和图层事务送达；显示绑定、
帧提交及有效像素仍待验收。

### K70 原生 backboardd 依赖实验

脚本从已安装固件读取原始作业清单，并由原签名 backboardd 承接
`com.apple.CARenderServer`、`com.apple.backboard.display.services` 和 HID 服务。
独立 root 使用本目录的 `EventProcessorConfiguration.plist` 配置原生触摸处理链，并包含固件的 HID 服务插件，
UIKit fixture 使用新建的应用容器。默认加入原生 CMM 和用户初始化流程，
`--without-cmm` 用于容器路由对照。`--with-notifyd` 按固件作业声明启动原签名通知服务。
`--with-stock-container` 保留原固件已生成的 backboardd class-12 容器元数据，
并建立空容器目录。`--with-cmm-agent-persona` 将 agent CMM 以 persona 1000、
UID/GID 0 启动，供对照。系统 CMM 仍按原作业启动。

```sh
ANDROID_SERIAL=aeeed727 guest/runtime-render/test-backboard.sh
ANDROID_SERIAL=aeeed727 guest/runtime-render/test-backboard.sh --without-cmm
ANDROID_SERIAL=aeeed727 IKERNEL=/absolute/path/to/ikernel \
  guest/runtime-render/test-backboard.sh --with-notifyd \
  --with-stock-container --with-cmm-agent-persona
```

如需验证不同内核，可设置 `IKERNEL` 为本机编译好的 Android arm64 二进制。
`RUNTIME_MANAGER` 可指定一个已构建的签名 guest 管理器。脚本每次
建立独立设备 root 和 scratch，在 `build/runtime-render/backboard.*` 保留启动参数、
完整日志及 UIKit fixture 自身的日志。窗口通过需有真实 UIWindowScene、可见的 key
window 和红、绿、蓝、红绘制回调。`--capture-panel` 额外开启隔离的 IDFB 端口与
临时 ADB 转发，要求原生帧缓冲 SwapEnd 和接收端像素按相同顺序变化。
验收输出保存在 `native-panel.json`，收到的首张原生画面保存在 `native-panel-first.png`。

实验使用 `/data/local/tmp/iosruntime-backboard-probe` 内的独立 ikernel、固件副本和
scratch。RuntimeManager 按原作业声明的 21 个 Mach 服务以及 mobile 501:501 persona
启动原签名的 backboardd。下列命令复用已准备的实验目录，完整参数生成物和日志保留在
工作区的 `build/backboard-probe/`。

```sh
adb -s aeeed727 shell 'cd /data/local/tmp/iosruntime-backboard-probe && sh ./run-reset.sh'
adb -s aeeed727 shell 'cd /data/local/tmp/iosruntime-backboard-probe && sh ./run-mixed-reset.sh'
adb -s aeeed727 shell 'cd /data/local/tmp/iosruntime-backboard-probe && sh ./run-mixed-cmm.sh'
```

- **只读显示查询。** 原生 backboardd 完成 HID XPC 服务 check-in。在按固件
  `ResetAtClose` 语义重建已关闭的 HID 端口后，backboardd 继续启动，随后因共享系统
  容器查询返回 `51 XPC_INVALID_REPLY` 而终止。读显示的 `40232` 没有收到对应
  `40332`。见 `stock-reset.log`。
- **UIKit fixture 联调。** RuntimeRender 和独立 BackBoard 显示服务继续提供原有端口。
  UIKit 与原生 HID 服务双向交换 `bsxpc|activate`，服务收到 observer connect 和
  `setObservesDeferringChanges:` 请求。backboardd 在共享容器查询失败后退出，未观察到
  该同步请求的应答。UIKit 此后记录 scene connected，未记录 UIWindow 或实际像素。
  见 `mixed-reset.log`。
- **复用 M5 原生容器服务。** 同会话用户初始化成功，系统 CMM 实际接到查询并反复在
  PC `0x180608984`、fault `0x8` 处 SIGSEGV。backboardd 获得
  `52 XPC_INTERRUPTED_REPLY` 后终止。UIKit 到达 AppDelegate，显示和输入验收仍卡在
  服务依赖。见 `mixed-cmm.log`。该次测试的准备脚本为 `init-cmm.sh`，启动参数为
  `launch-mixed-cmm.c`。

### 最终内核复验

K70 上使用 `android-multiuser-v3/ikernel`、原生 notifyd、标准 Data 布局、
原固件的 backboardd class-12 元数据及 agent CMM persona 对照配置完成复测。
原生通知服务完成匹配流初始化，CMM 的 `NOTIFY_REGISTER_FAILED` 消失。
backboardd 的共享容器查询实际由系统 CMM 处理，同一查询未启动 agent CMM。
系统 CMM 仍在 `0x180608984`、fault `0x8` 退出，backboardd 最终收到了
`51 XPC_INVALID_REPLY`。UIKit fixture 到达 AppDelegate 和 workspace 场景注册，
可见 UIWindow、绘制回调和 HID 同步应答仍未观察到。该轮完整日志、启动参数和
设备目录记录位于 `build/runtime-render/backboard.iLU1X0/`。

该轮设备目录可继续独立复验显示和像素：

```sh
export ANDROID_SERIAL=aeeed727
export IOSRUNTIME_DEVICE_ROOT=$(cat build/runtime-render/backboard.iLU1X0/device-root)
guest/runtime-render/test.sh
guest/runtime-render/test.sh --require-pixels
```

实际结果为：显示 smoke 退出 0，命名虚拟屏 ID 为 3，两次远端事务都发送到服务端；
严格像素退出 2，context displayId 为 0、帧计数为 0，两色均为 0/76800 有效像素。
对应 `display-smoke.log` 和 `display-pixels.log`。

### v4 系统共享容器

K70 的原签名 backboardd 能打开 `/usr/share/icu/icudt78l.dat`，查询
`com.apple.backboardd` 的 class-12 系统容器，对返回的 `Library` 目录执行
`stat64=0`，并将同一路径交给 StartWindowServer 的 shader cache。
同一隔离 Data 再启动两次独立 arena，三次均访问同一容器并记录
`StartWindowServer: Setup complete`。证据在
`build/runtime-render/backboard.1sRefX/` 的 `guest.log` 和
`guest-restart-{1,2}.log`。UIKit 的可见窗口及绘制验收仍未通过。

省略 ICU 的匹配对照中，backboardd 尝试读取同一数据文件，随后原生共享容器查询返回
`51 XPC_INVALID_REPLY`。见 `build/runtime-render/backboard.HWo1Zx/guest.log`
第 13853、16456 行。通知服务保持真实运行，使用同一 v4 内核、RuntimeManager、
固件 class-12 元数据及测试启动参数。

```sh
ANDROID_SERIAL=aeeed727 IKERNEL=/absolute/path/to/android-multiuser-v4/ikernel \
  guest/runtime-render/test-backboard.sh --with-notifyd --with-stock-container \
  --with-cmm-agent-persona --trace-system-container
```

`--trace-system-container` 将路径和文件操作日志限定在原生 backboardd。
为复验缺失 ICU 的对照，可追加 `--without-icu`。容器回包与访问证据由
`guest.log` 中的 ICU 成功打开、class-12 容器 `Library` 的成功文件操作，
以及 StartWindowServer 使用同一目录的日志共同确认。脚本的最终退出码仍按
UIKit 可见窗口和绘制回调验收。

移除服务常驻对照后，`build/runtime-render/backboard.f43OMK/guest.log` 再次确认
原生 backboardd 成功打开同一 ICU 数据文件，对本次新 Data 的实际 class-12
容器执行成功的 `stat64`，并完成 StartWindowServer。之后原生 HID 初始化在
`BKHIDPrimaryEventProcessorFactory.m:56` 触发断言，本轮仍未取得可见
UIWindow 或像素。对应日志行 13782、15172–15173、28894 和 29461。

### K70 有限启动窗口与原生帧缓冲验收

原签名 backboardd 读取本目录的 `EventProcessorConfiguration.plist` 与固件 HID 服务插件，
同一进程提供 CA、BKS 和 HID。固件 MobileGestaltHelper 提供 @3x 的屏幕参数，
ProgressUI 读取对应的原始启动图片，随后原生显示服务提交两次 SwapEnd。
`build/runtime-render/backboard.xwo2zv/` 保留了这次有限启动的完整证据：

- `guest.log` 第 24596 行记录 MG scale 3，第 27546 行记录 screen class 24，
  第 29193 行打开原始图片，第 30963 和 31328 行是实际 SwapEnd。
- `native-panel.json` 记录接收端读到一帧 1170×2532 的原生 IDFB 像素。
- `UIKitProbe.log` 记录 scene 激活、可见 key window、16 次原生绘制回调，
  guest 退出码为 0。

面板复测使用包含 panel 标准流文件描述符修复的 ikernel：

```sh
ANDROID_SERIAL=aeeed727 IKERNEL=app/build/ikernel/ikernel \
  guest/runtime-render/test-backboard.sh --with-notifyd --with-stock-container \
  --with-cmm-agent-persona --trace-system-container --capture-panel
```

`build/runtime-render/backboard.TkJ7wp/native-panel-first.png` 是这条命令在 K70
接收的首张有效 IDFB 画面，分辨率 1170×2532，内容为原生启动覆盖层。
同目录的 `guest.log` 第 30708 和 32104 行记录原生 SwapEnd，`native-panel.json`
记录实际接收的帧。应用窗口红、绿、蓝、红四阶段 IDFB 像素条件仍未通过。

### K70 UIKit 离屏输出与 Android 展示

运行相同的原生服务和 UIKit fixture，追加 `--capture-offscreen`。fixture 用
窗口的 CALayer 将内容绘制到应用自己的 IOSurface，导出四张 PPM。主机逐像素
复验红、绿、蓝、红，要求每帧至少 90% 的像素与对应颜色匹配。
`build/runtime-render/backboard.jRF31I/` 保留了四张 390×844 PPM 和通过日志。
四帧匹配像素数依次为 328393、327624、326895、328393，每帧共 329160 像素。
同次测试中 UIWindow 的 CAContext commit ID 从 1 增至 40，display ID 为 0。

安装独立的 `ikernel-host` 调试 APK 后，可追加 `--show-offscreen` 启动 Android
上的实时测试 Activity。它从本机 TCP 39443 端口接收 fixture 的实际 IOSurface
像素，`live-screen.png` 保存 Android 当前画面。这条路径用单独的 IRSF 流，
通过 `--capture-panel` 启用的 IDFB 帧缓冲验收保持独立。
K70 上 Android Activity 实际显示了 16 帧，红、绿、蓝按约 0.5 秒的间隔轮换。
`build/live-surface-k70-final/` 内的 `android.log`、`pixel-samples.json` 和
`screen-05.png`、`screen-06.png`、`screen-08.png`、`screen-09.png`
共同记录了设备屏幕的红、绿、蓝、红顺序。

#### 已知问题

当前接收端只观察到启动覆盖层。UIKit fixture 通过本进程中的场景宿主触发窗口和绘制，
系统显示没有出现对应的颜色变化，因此原生窗口像素验收仍失败。固件命名的
应用窗口宿主是 SpringBoard 提供的 FrontBoard 服务。当前有限服务组合中，
尚无证据证明存在另一条将应用的 context 挂入原生 LCD 合成树的可用入口。

### 独立场景宿主原生面板实验

`--scene-host-probe` 仅启动 RuntimeSceneHost 探针，由原签名 backboardd 提供
CARenderServer。`--external-scene` 使用标准 UIKit scene 测试 IPA。应用进入
UIApplicationMain 前向 `dev.iosruntime.scene-host` 发出前台请求，实际 scene、
key window 和绘制出现后再报送应用的 CAContext。验收需要独立进程接受该 context，
并在 IDFB 收到红、绿、蓝、红四阶段画面。

```sh
export ANDROID_SERIAL=aeeed727
export IKERNEL=app/build/ikernel/ikernel
guest/runtime-render/test-backboard.sh --with-notifyd --with-stock-container \
  --with-cmm-agent-persona --scene-host-probe --capture-panel
guest/runtime-render/test-backboard.sh --with-notifyd --with-stock-container \
  --with-cmm-agent-persona --external-scene
```

K70 探针实测的主屏是 `LCD`，display ID 为 1，尺寸 1170×2532。原生 CA 服务
查询成功，创建了有效 CAContext，返回的 display ID 为 0。探针比较请求值和返回值后
返回 `EXDEV`，用于标记未关联到请求的显示屏。此值来自探针判断。见
`build/runtime-render/backboard.RQ15Vb/scene-host.log`。

K70 外部 IPA 实验中，应用 PID 3、外部宿主 PID 5 与原生 backboardd PID 6
在同一进程组运行。宿主用 XPC 对端 PID 识别应用并选择 LCD display 1。
应用在 UIApplicationMain 前收到宿主的前台决定，其中 `accepted=0`、`error=45`
表示原生场景激活尚不可用。应用仍进入 AppDelegate，并报告 390×844 点、@3x 的
UIScreen。UIKit 随后报告无法解析 `com.apple.frontboard.systemappservices` 的
默认 shell endpoint，采样无 scene、窗口绘制或 CAContext。

原生 backboardd 提交两次 SwapEnd，IDFB 接收一张启动覆盖层，没有通过应用颜色验收。
证据在 `build/runtime-render/backboard.E52XTG/` 的 `scene-host.log`、
`UIKitProbe.log`、`guest-processes.log`、`guest.log`、`native-panel.json` 和
`native-panel-first.png`。两次试验均由 RuntimeManager 启动有限服务。

当前外部场景由 RuntimeManager 内的 RuntimeBoard 分配前台槽位。
`--external-scene` 不安装或启动 runningboardd。前台槽位只表示宿主选中了该应用，
场景激活、显示挂载和实际像素由各自的日志单独验证。

下列对照来自先前的原生服务实验。
K70 上两组的宿主、UIKit 可执行文件、RuntimeManager、runningboardd 和策略均
逐文件比对一致。未注册服务时，RunningBoard 查询返回 1102，原生
FBWorkspaceEventDispatcher 拒绝无效的进程句柄，宿主触发断点。
注册服务后，宿主通过该步骤并回复真实前台请求，原生 workspace 调用返回 nil，
UIKit 仍无法解析默认 shell endpoint。两组均只收到一帧 IDFB 启动覆盖层。
证据分别在 `build/runtime-render/backboard.sv6qXl/` 和
`build/runtime-render/backboard.bMTYUH/`。

当前无 runningboardd 的外部场景与原生 IDFB 验收命令：

```sh
guest/runtime-render/test-backboard.sh --with-notifyd --with-stock-container \
  --with-cmm-agent-persona --external-scene
```

此前启用原生 runningboardd 并初始化 workspace 时，
有限宿主调用 `FBSWorkspaceInitialize` 得到实际 FBSWorkspace，且
`FBProcessManager.incomingWorkspaceEndpoint` 返回非空的 BSServiceConnectionEndpoint。
该宿主端点尚未完成应用的原生 scene 创建。K70 原生面板仍只收到启动覆盖层，
证据见 `build/runtime-render/backboard.1FTTZV/`。

使用同一有限服务清单，宿主在原生主线程中为实际 IPA bundle 创建
FBSceneWorkspace，将原生端点编码给真实 XPC 对端。UIKit 通过
`serviceForEndpoint:withIdentifier:` 选中具名服务，再调用
`requestSceneWithOptions:completion:`。K70 对照保持宿主和 RuntimeManager
二进制逐文件一致。原生服务返回 FBSWorkspaceErrorDomain Code 3
（ServiceUnavailable），明确指出没有 workspace
`dev.iosruntime.ikernel.uikit.scene` 处理请求。宿主已创建同名对象，但服务端尚未
将这个 workspace 注册到请求路由。当前回包未报告授权拒绝，后续授权阶段尚未验证。

该实验没有出现 UIWindowScene、应用 CAContext 或 IDFB 应用画面。
`build/runtime-render/backboard.6CKDWI/` 保留宿主和 UIKit 日志、进程列表、原生
IDFB 像素报告及首帧截图。

原生 delegate 对照保持具名客户端和 RuntimeManager 二进制逐文件一致。宿主在
主线程安装 FBSceneWorkspace delegate，UIKit 的具名请求仍在 workspace 查找时
返回 Code 3，delegate 未被调用。K70 的 IDFB 仍只有一帧启动覆盖层。
见 `build/runtime-render/backboard.iyN2Vm/scene-host.log`、
`UIKitProbe.log` 和 `native-panel.json`。

在 workspace 创建及 delegate 安装先于 `FBSWorkspaceInitialize` 的对照中，
原生服务仍对具名请求返回 Code 3，delegate 未进入。K70 日志显示 UIKit、独立宿主、
RunningBoard、backboardd 分别为 PID 3、5、6、11。backboardd 提交两次 SwapEnd，
IDFB 只收到一帧 1170×2532 的启动覆盖层。见
`build/runtime-render/backboard.qN5Yqi/`。

独立显示探针在没有 UIKit 应用的会话中提交自己的标记图层，运行主线程 run loop
两秒后，再检查提交确认、渲染状态和同一 CAContext 的 display ID。commit ID 从 0
增至 1，未观测到提交确认或渲染。请求 LCD display 1，实际仍返回 0，探针比较
请求值与返回值后返回 EXDEV。IDFB 只收到启动覆盖层，没有标记色。
见 `build/runtime-render/backboard.rTujf0/`。

### 手机触摸

`--show-panel --external-scene` 将原生合成画面显示到 Android 手机，并把手机触摸送回
BackBoard。输入配置按 `CreationOrder` 创建 `BKHIDDirectTouchEventProcessor`，并在
`ProcessorChains.Digitizer` 中注册。只有默认处理器、空触摸链的配置不能向 UIKit 分发点击。

查看器通过 AHardwareBuffer / SurfaceControl 直接显示 GPU host 的输出，需要
`IOSRUNTIME_GPU_SOCKET` 指向带 `--display` 的 GPU host，并安装含 native 显示库及 relay
的 APK。触摸、显示电源和刷新率仍走原面板 socket，定位和证书服务保持运行。
`--show-panel` 不启动 IDFB 像素采集；像素验收使用独立的 `--capture-panel` 模式。

K70 的标准 UIKit 应用已验证 `UIApplication.sendEvent:`、`UIWindow.sendEvent:` 和
按钮 action 均收到同一次手机点击；原版高德的“同意并继续”可进入中文首页。

### K70 高德地图

原版高德已在 Redmi K70（Adreno 740）显示地形、道路和中文地名，手机单指平移、
双指缩放及图层面板点击均可操作。画面通过 BackBoard 原生合成后送到手机。

运行依赖：

- RuntimeServices 中的 Trust 模块将原生 Security 请求接到已有 Android `ServerTrust`，保留证书链和
  HTTPS 主机名验证，见 `../runtime-services/trust/README.md`。
- RuntimeServices 中的 DNS 模块提供原生 DNS-SD 服务；系统资源须包含同固件的 `usr/share/langid`。
- iDroid 的 Metal 补丁 `0045-Runtime-combine-disposable-depth-and-stencil-attachm.patch`
  将兼容的 memoryless Depth16/Depth32 与 Stencil8 附件合并为 D32S8，管线格式同步。
  Depth16 转为浮点 32 位深度；不需要复制临时附件内容。
- ikernel 的 memory-entry 提取保持来源映射的原有保护权限。
- RuntimeBoard 使用原生 `__RBSXPCError__` 字段传递 NSError。

为 IPA 使用硬件渲染时，设置 `IOSRUNTIME_GPU_SOCKET` 为已启动 GPU host 的 socket，
测试脚本让目标应用和 BackBoard 使用 GPU，采用 FP16 帧缓冲，跳过离线管线预编译并保留原生计算模糊路径。部署时保留 `HDRProcessing.framework` 目录，供 dyld 解析共享缓存中的框架。Android 查看器启动证书服务。

系统资源包含同版本固件的 `System/Library/FeatureFlags`、`CoreMaterial.framework`、
`CoreMaterial3D.framework` 和 `MaterialKit.framework`。UIKit 使用原生 FeatureFlags 选择导航栏样式；
缺少这些配置时，新式系统导航栏退回 49 点高的旧式栏，与应用预留的浮动栏区域不一致。
K70 补齐资源后创建原生 Liquid Glass 导航栏，系统栏高为 83 点。
默认场景宿主通过自身 `BSServiceDomains` 声明的 UISApplicationSupportService 提供初始化上下文，主窗口安全区为顶部 47、底部 34 点。

K70 已验证 BackBoard GPU 合成、AHardwareBuffer 零拷贝显示、原生计算模糊、
图层面板开关、首页面板收起和单指地图平移。
画面记录：`build/backboard-gpu-k70/compute-clean-connected.png`、
`compute-clean-pan.png`、`compute-clean-layers.png`；GPU 日志为设备部署目录下的
`live.material-native/gpu-compute-clean.log`。
FP16 帧缓冲每像素占 8 字节。
双平面帧缓冲和 HDR 显示路径尚未验证。

验收记录位于 `build/native-panel/`；原生 SecTrust 正反例使用
`tests/ikernel/test-trust-service.sh`。定位与导航不包含在本次地图显示验收中。

## 启动输入回归

`python3 guest/runtime-render/test-launch-inputs.py` 在宿主验证附加 IPA 的 JSON 路径清单和
应用目录三元组参数，覆盖空格路径及首个启动目标的顺序。仅使用 Python 标准库和临时目录，
不连接设备。
