# CarPlay 服务与显示专项验证

日常运行从 [APK 首页](../README.md#构建和安装)进入无线桌面。开发顺序和交付条件见[实施路线图](runtime-roadmap.md)。本文保留各次隔离实验的配置、观测值与当时的限制。

| 范围 | 验证目标 | 边界 |
| --- | --- | --- |
| 1 至 8 节 | 原生 carkitd 及必要服务的注册、车辆查询和传输依赖 | 服务探针可独立运行，不能确认接收端画面 |
| 9.1 至 9.11 | 1280×720 本地虚拟显示、原生 CarPlay.app 与 DashBoard 框架 | 本地辅助库提供的壁纸、图标、场景和触控只用于对照 |
| 9.12 至 9.14 | 无线协议与 MacPlay 分阶段记录 | 无线联调按 P3 在真实接收端验收，单次握手或本地地图不能替代 |

正式运行依赖由[系统组件](services.md)和随包配置管理。独立探针的部署命令仅用于复现实验，[脚本索引](testing.md)列出设备影响和互斥条件。

## 1. 独立服务探针架构

```
独立车载服务探针（scripts/run-carplay.sh）
  └── 准备或复用设备测试根目录 /data/local/tmp/iosruntime-androidruntime-carplay/root
      └── ikernel
          └── RuntimeManager (客体进程 1)
              ├── 基础服务：notifyd、cfprefsd、MobileGestaltHelper
              ├── CarPlay 服务：carkitd（mobile persona，按需由 RuntimeManager 拉起）
              └── runtime-carplay（CarKit 客户端就绪探针）
```

- `RuntimeManager` 仍是唯一的客体进程 1 和服务管理器，没有第二套 ikernel 或启动框架。
- 固件根目录复用现有的 `tools/fwprep` 裁剪结果和 `local/firmware/root`。
- APK 通过现有 `scripts/package-runtime-assets.py` 打包新增的 `runtime-carplay` 可执行文件；`RuntimeAssets.install()` 根据 manifest 差异增量释放并保留 `seed` 用户数据。
- Android 侧沿用 `scripts/generate-amap-launcher.py` 生成 `launch.c`，新增 `carplay` 模式；该模式只向 `RuntimeManager` 注册 cfprefsd、MobileGestalt、notifyd 和 carkitd，不启动 backboardd、SpringBoard、Preferences.app 或应用。
- `guest/runtime-carplay/` 是独立客体组件，使用 CarKit.framework 的 XPC 接口进行真实请求。

## 2. 实际启用的系统服务及职责

| 服务 | 运行身份 | 职责 | 来源 |
| --- | --- | --- | --- |
| `notifyd` | mobile | Darwin notification，服务和客户端注册通知 | `launchd.plist` |
| `cfprefsd` | mobile | 偏好配置读写，carkitd 配置及状态 | `launchd.plist` |
| `MobileGestaltHelper` | mobile | 设备信息查询 | `launchd.plist` |
| `carkitd` | mobile (uid/gid 501) | CarKit 服务端，提供车辆管理和 CarPlay 会话服务 | `launchd.plist` |
| `runtime-carplay` | mobile | 原生客户端探针，加载 CarKit.framework 并发起真实 XPC 请求 | `guest/runtime-carplay` |

`carkitd` 的 MachServices（例如 `com.apple.carkit.service` 等）由 `tools/fwprep/launchd.go` 从固件 `launchd.plist` 中保留，`RuntimeManager` 通过 `--provider-no-args <service> <executable>` 注册。`tools/fwprep` 只清理 `RunAtLoad`/`KeepAlive` 等自动启动属性，保留 Mach 服务定义，避免 carkitd 在系统启动时被无关拉起。

## 3. 服务依赖关系

启动链：

1. Android 侧解包运行时资产并启动 ikernel。
2. RuntimeManager 注册并启动基础服务：`notifyd` → `cfprefsd` → `MobileGestaltHelper`。
3. RuntimeManager 注册 `carkitd` 的 MachServices，并按需拉起 `carkitd`，以 mobile persona（uid 501/gid 501）运行。
4. RuntimeManager 启动 `runtime-carplay`。探针通过 `NSXPCConnection` 连接 carkitd 的 Mach 服务，完成真实往返查询。

权限：carkitd 会校验客户端 entitlement。`guest/runtime-carplay/entitlements.plist` 声明 `com.apple.private.carkit`，`build.sh` 使用 ad-hoc codesign 写入 entitlement；缺失时 carkitd 日志会输出 `Process N does not have the com.apple.private.carkit entitlement` 并断开连接，客户端得到 `NSXPCConnection` 4097 错误。

当前阶段依赖候选中，`airplayd` 已作为无线 CarPlay 会话候选按需启用（`--autostart-provider dev.iosruntime.airplayd /usr/libexec/airplayd` 由 RuntimeManager 拉起，MachServices 可查）；`caraccessoryd`、`bluetoothd`、`rapportd`、`RunningBoard`、`CoreMedia`、`CarPlaySupport` 等其余服务仍未全量启用。真机日志显示部分相关缺失（例如 containermanagerd、biome、bluetooth/WiFiManager、carplay mobile assets），但不阻塞无车状态下的 CarKit 车辆查询。

## 4. 隔离服务探针

按[构建说明](build.md)安装 Debug APK。停止设备内活动工作区，将 `ANDROID_SERIAL` 设置为目标设备序列号。以下基线仅供脚本复用。

第一次启动（使用本地固件根并部署到设备基线 `/data/local/tmp/iosruntime-androidruntime-carplay`）：

```sh
IOSRUNTIME_TEST_SECONDS=70 scripts/run-carplay.sh
```

若设备上已经存在 `/data/local/tmp/iosruntime-androidruntime-carplay` 基线，可直接：

```sh
IOSRUNTIME_TEST_SECONDS=8 scripts/run-carplay.sh --device-root
```

`run-carplay.sh` 默认运行 86400 秒；`--device-root` 使用设备上的 prepared root，`--no-build` 跳过 Gradle，`--root` 指定本地 prepared root。入口最终调用 `guest/runtime-render/test-backboard.sh --carplay`，由后者完成安装、启动、探针等待和服务日志校验。停止时脚本结束会按现有测试框架回收 ikernel 客体进程；再次运行 `run-carplay.sh --device-root` 可重新启动。

高德与车载隔离探针共享设备资源，一次只运行一个。fwprep 使用的工具链及产物见[构建说明](build.md)。

## 5. CarKit 就绪判定方式

`guest/runtime-carplay` 使用 CarKit.framework 的 `CRPairedVehicleManager`（具体以当前固件头文件/符号为准）发起真实 XPC 查询，输出以下阶段日志：

```
[CarPlay] runtime.started
[CarPlay] framework.loaded
[CarPlay] service.registered
[CarPlay] carkitd.started
[CarPlay] xpc.connected
[CarPlay] vehicle.query.completed count=0
[CarPlay] service.ready
```

判定要求：

- 必须真实加载 `CarKit.framework`，不能只创建本地对象。
- 必须连接 carkitd 的 Mach/XPC 服务并获得服务端响应；仅找到 Mach port 或进程存活不算就绪。
- 查询成功且返回空车辆列表（`count=0`）是合法的无车状态。
- 必须区分查询成功、服务错误、XPC connection invalidated、interrupted、请求超时和 carkitd 启动后崩溃。
- 探针按周期重复查询，`test-backboard.sh --carplay` 要求至少 2 次成功查询且持续运行达到测试时间；失败时打印 guest 日志尾部并退出非 0。

## 6. 真机验证结果

设备：Android 真机 `aeeed727`（K70）。

- 构建：`tools/fwprep` host / Android 构建通过；`./gradlew :app:assembleDebug` 生成 APK（含新 `runtime-carplay` 资产），固件准备测试和 unittest 通过。
- 启动验收：`ANDROID_SERIAL=aeeed727 IOSRUNTIME_TEST_SECONDS=70 scripts/run-carplay.sh --device-root` 成功，输出 `CarPlay probe completed 14 successful vehicle queries`。日志位于 `build/carplay-accept.log`，探针日志位于 `build/runtime-render/carplay.033XMF/`。
- 最小化进程证据（`build/carplay-processes.txt`）：仅 `runtime-carplay`、`carkitd`、`notifyd`、`MobileGestaltHelper`、`cfprefsd`；未发现 SpringBoard、Preferences、MobileSafari、AppStore、amap/AMap、backboardd。
- 无车状态：carkitd 正常启动并保持运行，探针成功查询车辆列表为 0，无持续崩溃或重启。
- 稳定性与重启：70 秒内 14 次查询全部成功；停止后 `run-carplay.sh --device-root` 再次运行成功并完成 2 次查询，`build/carplay-resume.log`。
- 原有高德回归：安装新 APK 后执行 `ANDROID_SERIAL=aeeed727 scripts/run-amap.sh --device-root --no-build`，NativePanelActivity 成功启动，`libikernel.so` 以 `/data/user/0/dev.androidruntime.ikernel/files/amap/root` 运行 `backboardd,runtime-scene-host,AMapiPhone,runtime-trustd`。截图 `build/amap-regression.png` 显示高德原有地图界面（深圳湾/后海区域、既有用户数据与地图视野保留）；执行上滑触摸后截图 `build/amap-regression-touch.png` 显示地图界面正常响应并上拉出功能面板，渲染与触摸均正常。进程证据保存在 `build/amap-regression-processes.txt`，未启动 SpringBoard 或 Preferences。

## 7. 独立探针的已知限制

- 当前仅实现 A 类基础服务 + carkitd；车辆连接会话、车载显示器、CarPlay.app 桌面、高德 CarPlay Scene、音视频传输均未启用。
- 真机日志存在若干非阻塞缺失依赖（containermanagerd、biome、bluetooth/WiFiManager、carplay mobile assets 等），后续阶段按真实调用链逐步补齐，不影响当前车辆查询。
- carkitd 对客户端 entitlement 有要求；当前使用 ad-hoc 签名和 `com.apple.private.carkit`，若后续更换真实服务身份或增加其他客户端，需要评估对应 entitlement 集合。
- 无真实车机连接时的配对/连接流程未验证；本阶段仅验证服务空闲与无车查询。
## 8. 服务与正式运行环境的关系

服务探针用于定位 iAP、蓝牙、Wi-Fi 和音视频服务的注册与权限问题。原生服务依赖由正式运行环境提供。显示设备、工作区所有权及输入路由按[多屏设计](display.md)管理。GPU 源码与驱动配置见[依赖说明](dependencies.md)。

## 9. 本地虚拟车载显示与无线协议记录

### 9.1 架构

```
Android 面板（NativePanelActivity，carplay_viewer 模式）
  └── 图形宿主（libamapgpu.so 与显示中继）
      └── RuntimeDisplay / RuntimeRender（1280×720 @ 30fps 虚拟车载屏）
          └── ikernel / RuntimeManager (客体进程 1)
              ├── 基础服务：notifyd、cfprefsd、MobileGestaltHelper、backboardd
              ├── RunningBoard：runtime-board-xpc（com.apple.runningboard）
              ├── 场景与窗口：runtime-scene-host（FBSDisplayIdentity 与场景接入）
              └── 原生桌面：CarPlay.app → DashBoard.framework
```

- Android 侧 `NativePanelActivity` 新增 `carplay_viewer` / `panel_control` 选项。隔离探针的车载面板不自动启动 `AmapRuntimeService`，不连接高德的 panel control socket，仅作为 GPU 显示输出的接收器；高德入口行为保持不变。
- `scripts/run-carplay-desktop.sh` 复用现有 `test-backboard.sh` 和 `generate-amap-launcher.py`，新增 `carplay-desktop` 模式，不建立第二套 ikernel 或进程管理。
- 虚拟车载屏使用 `--panel 1280x720 --panel-scale 2`，对应 640×360 逻辑坐标（CarPlay 标准 5×3 网格）；GPU Host 以 `--display 'run-as dev.androidruntime.ikernel .../libdisplayrelay.so' --mode 1280x720` 输出帧。此前传入 `--refresh 60` 会写入 `CA_HEARTBEAT_RATE=60` 并抑制桌面 SwapEnd，现已移除该覆盖，使用默认刷新路径。
- 桌面使用本地 `local/carplay/CarPlay.app` 与 `local/carplay/resources`，由 `tools/ikernel/pack-app.py` 打包为系统应用 IPA（`--allow-arm64e`）；`generate-amap-launcher.py` 在 `carplay-desktop` 模式注入 `libRuntimeLocation.dylib` 和 `libRuntimeCarPlayDesktop.dylib`，设置 `XPC_SERVICE_NAME=com.apple.CarPlayApp`、`__CFBundleIdentifier=com.apple.CarPlayApp`，并注册 `com.apple.CarPlayApp` 的 MachServices。
- CarPlay 首页第 0 页的小组件直接复用原生 `DBTodayViewController` 的三张玻璃卡片（`DBNavigationMapWidgetViewController` 小地图、`DBNavigationInstructionWidgetViewController` 天气、`DBNowPlayingWidgetViewController` 日历），由 `runtime-carplay-desktop` 填入实时内容，不依赖 WidgetKit 扩展或 SpringBoard：小地图使用高德公开瓦片（`webrd0{1-4}.is.autonavi.com`，Web Mercator、缩放/平移、当前定位蓝点与“高德地图”署名），天气来自 Open-Meteo（当前温度/天气码/最高最低温）并使用 Nominatim 反查城市名，日历由 Foundation 本地生成月视图与实时时钟，位置来自宿主定位桥 `libRuntimeLocation.dylib`（`CarPlay.app/Info.plist` 增加定位用途说明）。
- 高德 CarPlay 场景由 `guest/runtime-carplay-app` 提供原生桥接：在 `AMapiPhone` 进程内还原历史工程验证过的链路，`iosruntime_vehicle_*` 使用 `CPTemplateApplicationScene` + `CPInterfaceController` + `CPTemplateProviding` 本地模板宿主，响应 `setRootTemplate`/`pushTemplate`/`requestNavigationProvider` 等选择器，并创建 `CPWindow` 挂载 `WINCarPlayViewController`。`test-backboard.sh` 在存在 `extra-launch-*.json` 时把备选应用可执行文件加入 `--gpu-only` 白名单，确保高德 `AMapSurface` 的 Metal 地图能真实出帧。`run-carplay-desktop.sh --with-amap` 会把本地高德 IPA 作为备选应用一并部署；桌面点击高德图标后 `runtime-scene-host` 创建并激活 `CPTemplateApplicationScene`，模板宿主接管 `setRootTemplate:`，输出原生 CarPlay 地图模板（收藏/语音/搜索/导航/平移/缩放控件）与真实高德地图瓦片。
- `guest/runtime-carplay-desktop/main.m` 提供宿主适配：应用目录/真实图标模型、DashBoard 环境类、`RBSProcessIdentity`/`FBSDisplayIdentity`、UIKit/CoreAnimation 兼容方法、HMF bundle 兼容、IconServices 图标与 SpringBoardHome `SBIcon` 图像 hook、CarPlay 壁纸和左侧状态栏，并在场景激活后挂载 `DBDashboardRootViewController` 和首页控制器。左侧状态栏的状态区域接入 DashBoard 原生 `DBStatusBarViewController` + `STUIStatusBar`，并将可视化 provider 指定为 `STUIStatusBarVisualProvider_CarPlayVertical`，由 `DBStatusBarStateProvider` 提供时间、电池、Wi-Fi/蜂窝状态；最近应用图标使用 DashBoard 原生 `DBAppDockButton`，九宫格 Home 按钮使用原生 `DBHomeButton`。宿主面板触摸通过 `hostlink.cpp` 写入客体 `/private/var/tmp/runtime-panel-touch`，由 `runtime-carplay-desktop` 合成 UIKit `UITouch`/`UIEvent` 注入当前 `UIWindow`：Home 按钮触发原生按钮事件并滚动回应用首页，最近应用图标触发 `LSApplicationWorkspace openApplicationWithBundleID:`。状态数据来自 Android 宿主的真实 `dumpsys battery` / `cmd wifi status` 快照，由 `test-backboard.sh` 写入客体 `/private/var/tmp/runtime-host-status`，不在客体侧伪造常量。图标目录使用本地已安装 CarPlay 应用与高德的真实图标；壁纸来自固件 `CarPlayUIServices.framework/WallpaperHero-*.jpg`。不修改 CarPlay.app 或 Apple 系统二进制。

### 9.2 启动与停止

CarPlay 的网络服务使用同版固件的 `usr/libexec/configd`、`System/Library/SystemConfiguration` 和 `System/Library/FeatureFlags/Domain/CoreWiFi.plist`。若设备基线缺少这些资源，分别放入 `local/carplay/configd`、`local/carplay/SystemConfiguration/`、`local/firmware/root/System/Library/FeatureFlags/Domain/CoreWiFi.plist`。RuntimeManager 以 `-d` 前台模式启动 configd，保证登记服务的进程和启动进程一致。确认 `com.apple.SystemConfiguration.configd` 和 `com.apple.private.corewifi-xpc` 均有成功的 check-in 记录。

CarPlay 两种模式都使用原生 `powerd` 处理电源断言。若设备基线缺少该组件，将同版固件的 `System/Library/CoreServices/powerd.bundle` 整个目录复制到 `local/carplay/powerd.bundle`。启动脚本将其部署到本次客体目录，RuntimeManager 按需启动服务。

`airplayd` 创建 CarPlay 端点后自行注册 `com.apple.carkit.sessionRequestHandler`。会话跟踪只记录原生实例的 Helper 和请求，不创建额外的监听实例。

仅此隔离脚本需要第 4 节的设备基线和已安装的 Debug APK。

```sh
export ANDROID_SERIAL="目标设备序列号"
# 一次释放本地 CarPlay 资源并部署启动；默认运行 30 秒
IOSRUNTIME_TEST_SECONDS=40 scripts/run-carplay-desktop.sh

# 设备已有 local/carplay/resources 基线时跳过重复推送
IOSRUNTIME_TEST_SECONDS=40 scripts/run-carplay-desktop.sh --no-resource-push

# 仅用面板抓帧验证，不启动 GPU 实时面板
IOSRUNTIME_TEST_SECONDS=16 scripts/run-carplay-desktop.sh --no-resource-push --capture-panel
```

- 默认启动 GPU 实时面板（`NativePanelActivity` 的 `carplay_viewer` 模式）并显示 CarPlay 桌面；脚本在测试时长到达后回收客体进程和 GPU Host，viewer Activity 留在前台。
- `--capture-panel` 使用 `verify-panel.py` 抓取单个 IDFB 帧并保存到 `build/runtime-render/backboard.*/native-panel-first.png`，适合自动化验证像素，不依赖 GPU 宿主。
- 停止由脚本退出时的 `cleanup` 完成；再次执行同一条命令即可重新启动。`run-carplay-desktop.sh` 与 `run-carplay.sh`、`run-amap.sh` 互斥，不要同时运行。

### 9.3 真机验证结果（K70 `aeeed727`）

最终验证命令：

```sh
ANDROID_SERIAL=aeeed727 IOSRUNTIME_TEST_SECONDS=22 scripts/run-carplay-desktop.sh --no-resource-push
```

结果：

- 退出码 0，guest 日志出现 `desktop.ready`、`RuntimeSceneHost native attach pid=3 ... rendered=1`、`home.loaded view=yes frame=640x360`、`desktop.attached` 与 `SwapEnd`（最近验证 3 次提交）；GPU Host 日志出现 `the display: the app shows it`，画面连续输出；无持续崩溃或无限重启。
- 截图 `build/carplay-native-final.png`（以及 `build/carplay-final-light.png` / `build/carplay-ui8.png`）显示与真实车机一致的 CarPlay 首页：640×360 逻辑屏、浅色 CarPlay 壁纸、5×3 应用网格（电话/音乐/地图/信息/播放中/车辆/收音机/气候/播客/图书/日历/设置/高德地图）、应用名称标签、分页圆点，以及左侧 64pt 车载状态栏。状态栏顶部时间为 DashBoard 原生 `DBStatusBarStateProvider` 生成的实时时钟，Wi-Fi 与电池图标来自原生 `STUIStatusBarVisualProvider_CarPlayVertical`，数据源为宿主真实状态（电池 100% 充电中、Wi-Fi 已连接 RSSI 约 -60dBm）；最近应用图标（`DBAppDockButton`）与九宫格 Home 按钮（`DBHomeButton`）已使用原生控件并接入宿主触摸桥。日志出现 `sidebar.recent.native id=com.apple.Maps class=DashBoard.DBAppDockButton`、`sidebar.home.native class=DBHomeButton`、`touch.bridge.down p=28,326 view=DBHomeButton`、`sidebar.home.pressed.`、`sidebar.home.completed offset=640`、`touch.bridge.down p=28,103 view=_TtGC7SwiftUI14_UIHostingViewVS_7AnyView_`、`sidebar.recent.pressed id=com.apple.Maps`、`sidebar.recent.launch id=com.apple.Maps opened=0`、`sidebar.recent.completed id=com.apple.Maps`；以及 `nativebar.ready view=UIView inner=STUIStatusBar foreground=4`、`nativebar.battery source=host-status percent=100 charging=2`、`nativebar.wifi source=host-status powered=1 associated=1`。
- 验证日志 `build/carplay-final-light.log`、`build/runtime-render/backboard.ov8fZR/guest.log`；进程表确认客体进程为 `usermanagerd`、`CarPlay.app/CarPlay`、`notifyd`、`backboardd`、`runtime-board-xpc`、`cfprefsd`、`MobileGestaltHelper`、`runtime-scene-host`、`containermanagerd_system`、`lsd`、`containermanagerd`；`carkitd` 仅注册 MachServices，按需未拉起。
- 最小化确认：没有启动 SpringBoard 主进程、Preferences.app、Safari、App Store、高德地图；CarPlay 桌面模式不注册 `AMap` 可执行文件。
- 小组件验证：命令 `ANDROID_SERIAL=aeeed727 RUNTIME_CARPLAY_WALLPAPER=WallpaperHero-Light.jpg IOSRUNTIME_TEST_SECONDS=34 scripts/run-carplay-desktop.sh --no-resource-push --seconds 34`，在首页第 1 页执行宿主触摸左滑到第 0 页后截图 `build/carplay-widget-swipe4.png` / `build/carplay-widget-swipe10.png`；加入 Nominatim 城市反查后的最终截图 `build/carplay-widget-final.png`：小地图显示深圳湾/后海真实高德路网与定位蓝点，天气显示实时 `10° 阴`（最高 16° 最低 10°）和城市名“南山区”，日历显示 2026 年 12 月并高亮 19 日；日志出现 `widgets.location.started`、`widgets.installed map=339x352 weather=240x114 calendar=240x234`、`widget.map.tile.loaded`、`widget.weather.updated temp=9.8 code=3`、`widget.geocode.city=`（最终日志 `build/runtime-render/backboard.bJovVH/guest.log`、`build/widget-final.log`）。无车机、不启动高德/SpringBoard/Preferences.app。
- 图标与壁纸：固件 `CarPlayUIServices.framework/Icons/*.jpg` 与 `WallpaperHero-Light.jpg` / `WallpaperHero-Dark.jpg` 已打入 APK 运行时资产，安装后无需再手工推送；`RUNTIME_CARPLAY_DARK=1` 可切换深色壁纸。

### 9.4 依赖排查结论

| 依赖 | 实际状态 | 说明 |
| --- | --- | --- |
| RunningBoard | 已由 `runtime-board-xpc` 提供 `com.apple.runningboard` | DashBoard 场景、前后台和 Workspace 请求正常；`Error acquiring assertion: NSPOSIXErrorDomain Code=45 "Operation not supported"` 等断言失败为部分断言类型未实现，不阻塞桌面渲染。 |
| FrontBoard / BackBoard | 已启用 `backboardd`、`runtime-scene-host` | 1280×720 车载 Display 和场景上下文挂接成功，SwapEnd 正常送出。 |
| CarPlayServices | 共享缓存中加载，无需额外守护进程 | `CRSIconLayoutController` 等负责图标分页/布局；图标使用固件 `CarPlayUIServices.framework/Icons` 真实资源，分页与标签正常。 |
| CoreMedia | 框架可从共享缓存解析，本阶段未启动媒体会话 | `airplayd` 已按需拉起并注册 Mach 服务；`mediaplayd`、`mediaremoted` 与 CoreMedia 音视频会话留待真实车机阶段。 |
| carkitd | 已注册 `com.apple.carkit.service`，按需拉起 | 桌面不请求车辆服务时不启动；`run-carplay.sh` 独立探针可发起真实车辆查询。 |
| SpringBoard 相关服务 | 未启动 | 日志中出现 `com.apple.SpringBoard.continuity-display` 布局超时以及 `BacklightServices`、`springboard.homescreen`、`frontboard.layout-monitor` 未知服务，均为非阻塞；不通过启动 SpringBoard 消除。 |

非阻塞日志还包括 `com.apple.UIKit.KeyboardManagement.hosted`、`com.apple.biome.access.user`、`com.apple.locationd.synchronous`、`com.apple.fontservicesd` 等 1102 查找失败、CoreBluetooth/TCC 不可用等。这些调用在当前无车机、桌面只读展示场景下没有阻断 UI 渲染或进程存活。

### 9.5 已知限制

- 输入注入：`runtime-carplay-touch` 优先通过 `runtime-carplay-app` 暴露的 `RuntimeCarPlayCurrentWindow` 选中 `CPWindow`，并在 `_touchesEventForWindow:` 对无 windowScene 的 CPWindow 返回空时回退到其他可见窗口的触摸事件；真机验证点击高德地图模板搜索按钮可命中 `IOSVehicleButton` 并触发 `AM1 CarPlay action CPMapTemplate`。`CPInterfaceController pushTemplate:animated:completion:` 已由本地宿主回退到 `CPTemplateProviding` 的 `pushSearchTemplate`/`pushListTemplate`/`pushMapTemplate`，`CPListTemplate updateSections:` 会刷新本地列表；真机验证点击搜索后进入高德“历史记录”原生 `CPListTemplate` 页面（截图 `build/carplay-list-test.png`），不再黑屏。列表行支持 `CPListItem.handler` 与 `CPListTemplateDelegate` 两种回调路径；真机设置 `RUNTIME_CARPLAY_TEMPLATE_LIST_PROBE=1` 后推送含两行的 `CPListTemplate`，点击第一行命中 `probe.select itemA`（证据 `build/carplay-list-probe.png`、`build/carplay-list-probe-selected.png`、`build/carplay-list-probe2.log`）；侧栏 Home 可正常切回 CarPlay 桌面。
- 高德原生 CarPlay 地图模板已通过 `--with-amap` 在真机验证：点击桌面高德图标会启动 `AMapiPhone`（`pid=16`）并创建 `CPTemplateApplicationScene`，`runtime-carplay-app` 注入模板宿主后画出原生 CarPlay 地图与控件（截图 `build/carplay-native-final-map.png`、`build/carplay-native-scene28.png`）。`setRootTemplate:` 在 `CPInterfaceController` 本地校验中会抛出 `Unsupported object ... Allowed classes: (null)`，桥接层捕获后直接调用 `CPTemplateProviding` 的 `setRootTemplate:animated:reply:` 完成模板提交；该回退路径不依赖真实车机。
- 桌面已加载真实图标与壁纸；左侧最近应用和 Home 按钮点击已通过真实触摸链路验证。最近应用和桌面应用图标现在通过 `runtime-scene-host` 的 `launch-app`/`activate-app` 请求 `RuntimeManager` 拉起客体应用并创建 CarPlay Scene：已安装的高德地图可从桌面图标真实拉起，进入独立全屏 CarPlay Scene（`pid=16`），宿主触摸注入可操作其隐私同意页与地图首页；左侧栏保持叠加在应用上层，点击 Home 可切回 CarPlay 桌面（`activate-app com.apple.CarPlayApp`）。最近应用列表已改为真实历史：`runtime-scene-host` 在应用场景创建/激活时写入 `/private/var/tmp/runtime-recent-apps`（最多 3 个，最新在前），桌面侧定时同步并重建 `DBAppDockButton`；实测启动高德后左侧 Dock 立即出现高德图标（`sidebar.recent.reloaded ids=com.autonavi.amap`），再次点击最近应用图标会复用已存在场景（`launch-app reused existing bundle=com.autonavi.amap pid=16`）并切回高德。当前客体根未安装地图/音乐/信息等系统应用时，这些默认占位项请求会如实失败或回退到桌面，属于缺少对应应用资源，不是触摸或场景链路故障。

### 9.6 音频输出与宿主能力桥

- `NativePanelActivity` 新增独立音频接收线程：连接 ikernel 在 `panel_port + 1` 开放的音频端口（`--panel-port` 自动启用），按 16 字节 `IDAU` 头（采样率/声道/位宽）创建 Android `AudioTrack`，持续消费 PCM 并输出到媒体音量通道。真机端到端验证已通过：在 `IOSRUNTIME_AUDIO_PROBE=1` 下，`test-backboard.sh` 将 `guest/runtime-carplay-audio-probe` 部署为 `/usr/libexec/audiomxd`，桌面点击高德图标后由 ikernel 以真实 `audiomxd` 身份启动；探针打开 `/dev/idroid-audio` 写入 48kHz/mono/16bit 的 440Hz 测试音（220 个 20ms 块），kernel 日志出现 `ikernel: audio link on 127.0.0.1:<panel_port+1>`，Android 侧 logcat 出现 `Audio link connected on port 38292` 与 `Audio playback 48000 Hz channels=1 bits=16`。desktop 进程直接打开 `/dev/idroid-audio` 仍会被真实权限拒绝（`EPERM`），这是预期的权限语义。
- `test-backboard.sh` 的宿主状态桥新增 Bluetooth 状态采集（`settings get global bluetooth_on`），并在客体根写入 `/private/var/tmp/runtime-host-capabilities`：`wifi_available=1`、`wifi_enabled`、`wifi_connected`、`wifi_rssi`、`bluetooth_available=1`、`bluetooth_enabled`、`bluetooth_state`、`bluetooth_name`、`bluetooth_bonded`（来自真实 `dumpsys bluetooth_manager`）。`runtime-carplay` 探针启动时读取并输出真实能力：实测 `[CarPlay] host.capabilities phase=compat wifi_available=1 wifi_enabled=1 wifi_connected=1 wifi_rssi=-60 bluetooth_available=1 bluetooth_enabled=1 bluetooth_state=ON bluetooth_bonded=8`（`build/host-capabilities-check3.log`），随后 CarKit 探针仍正常完成 `vehicle.query.completed count=0` 与 `service.ready`。
- 这些能力文件仅描述宿主真实状态，不伪造 CarPlay 建联；后续原生 CarPlay 建联逻辑继续由 carkitd/CarPlay 原生协议负责，兼容层只补齐其需要的蓝牙/Wi-Fi 基础能力。
- 蓝牙底层宿主桥：`NativePanelActivity` 在 CarPlay 视图模式下启动 `AndroidBluetoothBridge`（`app/src/debug/java/dev/iosruntime/ikernel/AndroidBluetoothBridge.java`，需 `BLUETOOTH_CONNECT` 运行时权限；首次可在 Activity 授权或执行 `adb shell pm grant dev.androidruntime.ikernel android.permission.BLUETOOTH_CONNECT`），使用真实 `BluetoothAdapter.listenUsingRfcommWithServiceRecord("iAP2", 00000000-deca-fade-deca-deafdecacafe)` 注册 Apple 无线 iAP2 电话侧 RFCOMM 端点，仅接受已配对设备并保持读取会话。真机验证：logcat 出现 `iDroidBLE: Incoming RFCOMM listening service=iAP2`、`iDroidBLE: Bluetooth bonded devices=8`，`dumpsys bluetooth_manager` 出现 `STATE_LISTENING ROLE_LISTEN ... RFCOMM iAP2`（`build/bluetooth-bridge-desktop.log`、`build/bluetooth-bridge-desktop.png`；`runtime-render/carplay.FpPnHe/guest.log` 出现 `host.capabilities ... bluetooth_state=ON bluetooth_bonded=8`）。该桥把接受后的 RFCOMM 字节流经回环 TCP 转发到 ikernel 蓝牙 hostlink（`panel_port + 3`）。客体侧不再使用自建 iAP2 协议守护进程：`guest/runtime-acc-transport/main.m` 作为 `/usr/local/bin/runtime-acc-transport` 由 RuntimeManager 以 `--autostart-provider dev.iosruntime.acc-transport` 拉起，通过 dlopen CoreAccessories.framework 的 `ACCTransportClient` 在原生 `accessoryd` 上创建 Bluetooth/iAP2 端点，只负责把 `/dev/idroid-bt` 字节流与 `ACCTransportClient` 的 `processIncomingData:forEndpointWithUUID:` / `dataOutHandler` 双向转发；iAP2 链路、鉴别、认证与后续 EA 会话均由客体原生 CoreAccessories/accessoryd 负责。`hostlink.cpp` 实现 `/dev/idroid-bt` 双向非阻塞字节转发，`bsd.cpp` 仅允许 `runtime-acc-transport`/`bluetoothd` 以 `O_RDWR` 打开。

- Wi-Fi 底层宿主桥（状态 + 扫描 + 入网 + 热点 + 单 socket 路由 + mDNS 发现）：ikernel 的 `--wifi-socket` 除 Unix socket 外支持回环 TCP 地址（`--wifi-socket tcp:<port>`，仅绕过本地 TCP 测试客户端的 `SO_PEERCRED` 同 UID 限制，不改变 Unix socket 的真实权限语义）。CarPlay 视图窗口在 `NativePanelActivity` 中启动 `AndroidWifiBridge`（`app/src/debug/java/dev/iosruntime/ikernel/AndroidWifiBridge.java`），通过真实 Android Wi-Fi API 完成：
  1. **状态上报**：`WifiManager` / `ConnectivityManager` 读取真实电源/关联/SSID/BSSID/RSSI/频率/速率/安全类型与绑定网络的 IPv4/掩码/网关，向 ikernel 发送 `IDWF` 报告（`panel_port + 2`）；`test-backboard.sh` 在 CarPlay 桌面窗口模式自动向 ikernel 传入 `--wifi-socket tcp:<panel_port+2>`。
  2. **双向控制命令（IDWC）**：ikernel `wifi.h` 的 `Command` 扩展为 124 字节（`kCmdScan=1` / `kCmdJoin=2` / `kCmdDisconnect=3` / AP 控制等，含 SSID/security/BSSID/passphrase 字段）。客体 `Apple80211` ioctl 的 scan 请求（type 10/86）在存在 Android 宿主 client 时进入等待态，由 Android `WifiManager.startScan()` + `getScanResults()` 真实扫描后返回 `IDWS` 结果（最多 64 条，含真实 RSSI/频率/SSID/BSSID/安全类型）；SET type 1 暂存 SSID，passphrase 归类 WPA2-PSK，type 20 ASSOCIATE 触发 `kCmdJoin`，type 22 DISASSOCIATE 触发 `kCmdDisconnect`。Android 侧通过 `WifiNetworkSpecifier` + `ConnectivityManager.requestNetwork` 执行真实入网（支持 WPA2/WPA3/开放网络，WEP/EAP 明确拒绝），`onAvailable` 后通过 `IDWF` 上报新网络；断开时 unregister。
  3. **单 socket Wi-Fi 路由**：不再调用 `bindProcessToNetwork` 绑定整个应用进程。ikernel `wifi::route_socket` 只对 CarPlay 进程新建的 socket 调用 `setsockopt(SO_BINDTODEVICE, "wlan0")`（`why=carplay`），普通进程 socket 不受影响，避免影响手机其他流量；连接建立时记录 `wifi.route fd=... iface=wlan0 result=... why=carplay port=...`。
  4. **AP / P2P 热点模式**：Android bridge 实现真实热点开启/关闭（`WifiManager.startSoftAp/stopSoftAp`，logcat `Wifi AP started ssid=AndroidShare_...`），客体 `Apple80211` 的 OP_MODE 可在 STA(1) 与 AP(3) 间切换；同时保留作为 STA 加入车机 AP 的能力。P2P/Wi-Fi Direct 通过真实 `WifiP2pManager` 实现 discover/start-group/remove-group/query，客体 `net.idroid.p2p` sysctl 与 `Apple80211` 状态联动；Android 要求 P2P group 名称以 `DIRECT-xy` 开头，桥会在缺少前缀时规范化。
  5. **mDNS / Bonjour 主机发现与 DNS-SD**：Android `NsdManager` 在 WiFi LAN 上浏览并解析服务（`_airplay._tcp`、`_raop._tcp`、`_carplay._tcp`、`_companion-link._tcp`；调试用 `_carplay._tcp` 注册 `RuntimeCarPlayTest` 验证），通过 `IDWN` 上报到 ikernel 的 mDNS 表（`wifi.discovery`）；客体通过 `net.idroid.resolve4` sysctl 解析 `.local`（`wifi.mdns ... match=1`）。`idroid-dns` 同时提供 `/var/run/mDNSResponder` Unix socket 兼容层：处理 `getaddrinfo`、`DNSServiceBrowse`、`DNSServiceResolve`、A/AAAA 查询（包括 libc `getaddrinfo("*.local")` 路径），并复用同一 mDNS 表与 Android 解析器。DNS-SD 发现/解析与 libc `.local` 解析已真机验证。真实车机侧的 Bonjour 配对、AirPlay 会话协商仍需要车机/证书等外部条件。
  6. **原生 wifid**：固件中的 `/usr/sbin/wifid` 与 `WiFiPolicy.framework` 资源已纳入客体资源部署；真机日志确认 `posix_spawn /usr/sbin/wifid -> pid 4` 且进程持续运行，不再因缺少 CoreData 模型 SIGTRAP。
  7. **权限**：`AndroidManifest.xml` 新增 `CHANGE_WIFI_STATE`、`ACCESS_NETWORK_STATE`、`CHANGE_NETWORK_STATE`、`NEARBY_WIFI_DEVICES`（`neverForLocation`）及 `ACCESS_FINE_LOCATION`（NSD/扫描）；设备需授予 `NEARBY_WIFI_DEVICES`、`BLUETOOTH_CONNECT`、`ACCESS_FINE_LOCATION`。
- Wi-Fi 真机验证：
  - 单 socket 路由（`build/test-wifi-route.log`、`build/runtime-render/backboard.LEVpRD/guest.log`）：客体 selftest 连接宿主 Mac `100.86.201.185:45678` 得到 `wifi.selftest.route ... rc=0 errno=0`，kernel 日志 `wifi.route fd=24 iface=wlan0 result=0 why=carplay port=45678`。
  - AP 模式（`build/test-wifi-ap.log`）：logcat `Wifi AP start requested seq=1 mode=3`、`Wifi AP started ssid=AndroidShare_... passphraseLen=15`、`Wifi AP stop requested`；客体 `/usr/sbin/wifid` 运行中，状态 `ap_on state=4 mode=3`、`ap_off state=4 mode=1`。
  - mDNS 发现与解析（`build/test-wifi-mdns3.log`、`build/runtime-render/backboard.HBLVST/guest.log`）：logcat `Wifi mDNS found name=RuntimeCarPlayTest type=_carplay._tcp.`、`Wifi mDNS resolved ... host=/100.86.212.144 port=5000`、`Wifi mDNS report count=1`；kernel `wifi.discovery count=1 first=RuntimeCarPlayTest.local ip=90d45664`；客体 selftest `wifi.selftest.mdns.sysctl ... rc=0 len=4 addr=100.86.212.144`，kernel `wifi.mdns name=runtimecarplaytest.local host=RuntimeCarPlayTest.local ip=90d45664 match=1`。
  - P2P（`build/test-carplay-p2p8.log`、`build/runtime-render/backboard.5LOGxD/guest.log`）：Android logcat 真实 `Wifi P2P discover started`、`Wifi P2P group active=true owner=true ssid=DIRECT-xyRuntimeP2P passLen=11 iface=p2p0 freq=5320`、`Wifi P2P group removed`；客体 `wifi.selftest.p2p.group ... flags=7 ssid=DIRECT-xyRuntimeP2P passLen=11 iface=p2p0 freq=5320 owner=02:00:00:00:00:00`，停止后 `flags=0`。
  - DNS-SD / 无线会话服务（`build/test-carplay-wireless5.log`、`build/runtime-render/backboard.QIDELj/guest.log`）：`airplayd` 由 RuntimeManager 拉起，Mach 服务查询 `com.apple.airplay.endpoint.xpc`、`com.apple.carkit.sessionRequestHandler`、`com.apple.airplay.receiver.services` 均 `rc=0`；客体 `wifi.selftest.wireless.discovered type=_carplay._tcp name=RuntimeCarPlayTest`、`wifi.selftest.wireless.resolved ... host=RuntimeCarPlayTest.local. port=5000`。
  - 仍存在的真实限制：无线 CarPlay 建联还需要真实车机 AP/Bonjour 配对协商与 `mediaplayd`/CoreMedia 音视频传输；真实 MFi 证书认证、真实车机 RFCOMM/iAP2 会话仍缺外部硬件/证书条件，不能伪造。
- 稳定渲染需要桌面在场景 host 挂载之后进行 `beginAppearanceTransition` 与 CoreAnimation 提交；此前在首帧前修改 `home.view.frame`、在首帧前强制 `CATransaction` 提交或提前触发多轮布局会偶发 0 SwapEnd。当前实现按已验证顺序加载首页、设置壁纸/状态栏，并在 host 挂载后触发渲染。深色壁纸模式仍偶发 CarPlay 进程启动阶段 `signal 11`（在桌面挂载前），可作为后续排查项；默认浅色模式验证通过。
- 本地虚拟车载屏当前是 Android 侧 GPU 输出窗口，尚未接入 `carkitd` 的真实 Display 协商和会话生命周期；无车机时只能验证桌面与服务就绪，不能验证配对/投屏。
- 小组件天气/地图依赖宿主网络桥访问 Open-Meteo、Nominatim 和高德公开瓦片；断网时地图显示重试提示、天气显示不可用，室内定位精度受 Android 宿主定位质量限制。
- `caheartbeatrate`（`--refresh 60`）路径会抑制 SwapEnd，当前启动脚本已避开该参数；后续若需要可配置刷新率，应补齐该路径而不是恢复旧参数。
- SpringBoard 缺失产生的 Backlight/布局/键盘等日志当前按非阻塞处理；后续若某条真实调用链被证明必需，应通过独立原生服务或现有 RuntimeBoard/RuntimeSceneHost 承担，不启动 SpringBoard。
- 桌面状态栏的时间/电池/Wi-Fi 已使用 DashBoard/SystemStatus 原生状态栏视图（`STUIStatusBar` + `STUIStatusBarVisualProvider_CarPlayVertical`），没有启动 SpringBoard；电池和 Wi-Fi 读取 Android 宿主真实状态桥。左侧最近应用图标使用原生 `DBAppDockButton`、九宫格 Home 按钮使用原生 `DBHomeButton`，宿主触摸桥已接入；Home 按钮实测回到应用首页（`offset=640`），最近应用点击实测触发 `LSApplicationWorkspace` 请求，但由于当前最小客体根未安装对应应用，`openApplicationWithBundleID:` 返回 `opened=0`，待后续接入真实应用安装/场景启动后即可打开。蓝牙侧已由 Android 宿主发布真实 iAP2 RFCOMM 端点并串流到客体 `/dev/idroid-bt`，客体 `runtime-acc-transport` 已把字节流接入原生 `accessoryd` 的 iAP2 链路并完成原生鉴别/认证请求的真实真机验证（见 9.7）；真实 MFi 证书认证及真实车机 RFCOMM 连接仍待后续原生建联阶段补齐；EA 会话消费者与虚拟 SDP/L2CAP 基础协议引擎已补齐（见 9.8），因此当前还不能连接真实车机完成 CarPlay 建联。蜂窝信号缺少真实 SIM/信号对象映射（当前宿主无蜂窝服务），后续可按 `STTelephonyStatusDomainSIMInfo` 接口补齐；`getStatusBarData:` 需要至少 64KB 缓冲区，4096 字节会导致栈损坏崩溃，代码中已改为动态分配。

### 9.7 客体原生 iAP2 链路（CoreAccessories/accessoryd）

- 兼容层不再自建 iAP2 协议/认证实现：删除了旧的 `guest/runtime-iap2`，`test-backboard.sh` 不再复制或拉起该二进制；`runtime-acc-transport` 仅做传输桥。
- `guest/runtime-acc-transport/main.m` 使用 `ACCTransportClient sharedClient` 的 `createConnectionWithType:andIdentifier:`（Bluetooth）和 `createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:publishConnection:` 在原生 `accessoryd` 中注册 iAP2 端点，将 `/dev/idroid-bt` 收到的字节交给 `processIncomingData:forEndpointWithUUID:`，并把原生 `dataOutHandler`（3 参数 block，第三个参数为 `NSData`）的数据写回 `/dev/idroid-bt`；修复了 block ABI 不匹配导致的崩溃（原 1 参数 block 收到 `__NSCFString` 时崩溃）。
- 真机端到端验证（清理旧 `runtime-iap2` 路径后复测：`build/acc-real-probe19.log`、`build/acc-real-probe19.out`、`build/acc-real-probe19-helper.log`；初次验证见 `build/acc-real-probe18.*`）：探针经 `adb forward` 连接 ikernel `bluetooth link on 127.0.0.1:<port>`；helper 日志出现完整双向字节转发 `bt->acc`/`acc->bt`；原生 accessoryd 发起 SYN+ACK 和 `0x1D00 StartIdentification`；探针回复符合原生校验规则的 `0x1D01 IdentificationInformation`（参数 0-10/12-13/17/24，消息列表不含 identification 消息本身，Bluetooth transport MAC 为 6 字节，EA protocol 与 transport id 合法），原生返回 `0x1D02 IdentificationAccepted`；随后原生发出 `0xAA00 RequestAuthenticationCertificate`，探针发送故意无效证书，原生返回 `0xAA04 AuthenticationFailed`。这证明原生 iAP2 link/鉴别/认证入口已真实工作，认证结果由原生栈判定而非兼容层伪造。
- `tools/ikernel/iap2-probe.py` 作为附件侧对端探针，支持原生链路握手、StartIdentification/IdentificationInformation 往返、无效证书反向校验；`--auth-cert/--auth-key` 仅用于协议测试（原生 accessoryd 仍要求真实 MFi 证书链）。`tests/ikernel/test_iap2_probe.py` 覆盖链接帧、TLV、控制消息与鉴别信息往返。
- 已知剩余：真实车机 RFCOMM 建联、真实 MFi 证书链认证仍需后续阶段；当前验证覆盖“Android RFCOMM 字节流 ↔ ikernel hostlink ↔ 原生 accessoryd iAP2”链路。

### 9.8 虚拟 SDP/L2CAP 与 EA 会话消费者

- 新增 `guest/runtime-ea-consumer/` 原生 ExternalAccessory 消费者，bundle 声明 `UISupportedExternalAccessoryProtocols=com.apple.test.iap2`，注册 `EAAccessoryManager` 本地通知并对匹配的 `EAAccessory` 创建真实 `EASession`（打开 input/output stream 并记录事件）。`test-backboard.sh` 将其部署到 `/usr/local/libexec/runtime-ea-consumer.app/`，`generate-amap-launcher.py` 在 CarPlay 模式下通过 `--autostart-provider dev.iosruntime.ea-consumer` 拉起。
- 真机验证（`build/ea-consumer-test.log`、`build/ea-probe.log`）：EA 消费者成功注册到原生 EA XPC Server（`EA client com.iosruntime.ea-consumer registering`、`connected to EA XPC Server`），日志输出 `[EA] start protocols=(com.apple.test.iap2)` 和 `connectedAccessories count=0`。结合 `iap2-probe.py` 探针，原生 accessoryd 完成 `0x1D00 → 0x1D01 → 0x1D02 IdentificationAccepted → 0xAA00 → 0xAA04 AuthenticationFailed`；因为探针使用故意无效证书，原生栈不会把未认证附件作为可打开 EA 会话的附件发布，因此 `connectedAccessories=0` 属于真实认证语义结果。真实 MFi 证书/附件认证后可继续用同一消费者验证 `EASession` 打开与字节收发。
- 新增 `tools/ikernel/virtual-bluetooth.py` 虚拟 SDP/L2CAP/RFCOMM 协议引擎：实现 L2CAP 信令（连接/配置/断开）、SDP 服务记录（iAP2 UUID `00000000-deca-fade-deca-deafdecacafe`、L2CAP PSM 0x0003、RFCOMM channel 1）、RFCOMM SABM/UA/UIH 多路复用与 iAP2 数据回调；`tests/ikernel/test_virtual_bluetooth.py` 3 项测试覆盖 SDP 记录、L2CAP/RFCOMM 建链及 UIH 数据、未知 PSM 拒绝。当前真实车机路径仍由 Android 原生蓝牙栈处理真实 SDP/L2CAP；该虚拟引擎用于后续 native bluetoothd/HCI 与离线协议验证。

### 9.9 原生 Dashboard / Instrument Cluster 仪表盘场景

- 高德 IPA 在 `Info.plist` 中声明 `CPSupportsDashboardNavigationScene=true` 与 `CPSupportsInstrumentClusterNavigationScene=true`，并实现独立 delegate `AMapCarPlayDashboardSceneDelegate` / `AMapCarPlayInstrumentClusterSceneDelegate`。`guest/runtime-carplay-desktop/main.m` 的 `IOSAppSceneManifestFlag` 现在从已安装应用的 `Info.plist` 动态读取这两个能力位，而不是硬编码为 `NO`。
- `guest/runtime-carplay-app/main.m` 的 `RuntimeCarPlayConfiguration` 按 `UISceneSession.role` 返回三种原生配置：`CPTemplateApplicationScene`、`CPTemplateApplicationDashboardScene`（`AMapCarPlayDashboardSceneDelegate`）和 `CPTemplateApplicationInstrumentClusterScene`（`AMapCarPlayInstrumentClusterSceneDelegate`）。`RuntimeProbeAuxScene` 在原生 `CPDashboardController` / `CPInstrumentClusterController` 与窗口就绪后调用对应 delegate 方法，等待应用自身设置根控制器。
- `guest/runtime-scene-host/main.m` 在启动应用主 CarPlay Scene 后，按应用能力创建并激活 `<bundle>.dashboard`（`CPUITemplateDashboardSceneSpecification`）与 `<bundle>.cluster`（`CPUITemplateInstrumentClusterSceneSpecification`）场景，并通过 `submitAuxContext:display:scale:peer:cluster:` 挂接其 `FBSceneLayer`。Dashboard/Cluster 图层默认隐藏，不影响主界面。
- 在无真实多屏硬件的当前阶段，可用客体标记文件 `/private/var/tmp/runtime-show-cluster` 或 `/private/var/tmp/runtime-show-dashboard` 在本地虚拟车载屏上全屏预览对应场景：scene-host 会隐藏 CarPlay 主图层并显示目标辅助图层，用于验证原生仪表盘/分屏渲染。
- 真机验证（`build/cluster-test3.log`、`build/cluster-test3-applog.txt`、截图 `build/cluster-test3.png`）：启动高德后，`configuration.dashboard` / `configuration.cluster` 均命中；`carplay.dashboard.delegate.call: manual` / `done`、`carplay.cluster.delegate.call: manual` / `done` 出现，根控制器分别为 `WINCarPlayDashboardViewController` 与 `WINCarPlayInstrumentClusterViewController`（640×360）；scene-host 创建并挂接 dashboard（context=1173912110，preview=0）与 cluster（context=3325028378，preview=1）图层；截图显示高德原生仪表盘地图视图（定位蓝点、实时路况与道路图层），不再是 iOS 手机版首页。无预览标记的回归验证（`build/cluster-regression-main.log`、`build/cluster-regression-main.png`）仍显示正常的 CarPlay 主屏高德地图模板，辅助场景图层保持 `preview=0`。
- Dashboard 预览同样验证：`build/dashboard-test1.log`、`build/dashboard-test1-applog.txt`、截图 `build/dashboard-test1.png` 显示 `carplay.dashboard.delegate.call: manual` / `done`，根控制器为 `WINCarPlayDashboardViewController`；全新高德数据会先在 Dashboard 场景显示隐私确认页，接受后与主场景共享同一份高德数据。
- 说明：当前 instrument cluster 预览映射到现有 1280×720 虚拟车载屏并沿用同一显示链路，尺寸并非真实车机仪表分辨率；真实多屏/Display 协商仍属于后续接入 `carkitd` 会话与显示管理阶段的内容。

### 9.10 车道级导航（Lane Guidance）

高德在 CarPlay 上的车道级导航有两层实现：

- **高德自有 CarPlay 视图**：高德二进制不含 `CPLaneGuidance` 调用，车道箭头由其自身的
  `WCPNaviLaneInfoView` / `WCPNaviManeuverCard` / `WCPLaneInfoViewLayout` 绘制，
  通过 `updateLaneImage:`、`updateLaneViewFrame:` 等刷新；数据来自高德导航 SDK 的路线引导
  与车道数据（`currentLaneData`、`laneprofiles`）。主屏、Dashboard 和 Instrument Cluster
  的 `WINCarPlay*ViewController` 都可以承载这层视图。
- **CarPlay 标准模板 API**：CarPlay 还提供 `CPLaneGuidance` / `CPLane` /
  `CPLaneStatus` 与 `addLaneGuidances:` / `setCurrentLaneGuidance:` /
  `clearCurrentLaneGuidance` 等回调。

我们在 `guest/runtime-carplay-app/vehicle-navigation.m` 的本地模板宿主中补齐了标准车道接口：
维护 `laneGuidances` / `currentLaneGuidance`，在路线开始、切换和新增车道数据时自动刷新；
导航卡片在存在车道数据时增加一行车道箭头（按角度与 `CPLaneStatus` 着色）。高德自身车道
视图走普通 UIKit 渲染，只需进入真实路线导航后会出现在地图/仪表盘场景中。

要完整验证高德车道级导航，还需要一条真实导航路线（规划并开始导航）以及高德导航 SDK
的车道数据返回；在进入导航前，车道条不会出现。相关常驻测试见
`tests/ikernel/test_carplay_runtime.py::test_carplay_lane_guidance_contract`。

### 9.11 高精度定位数据映射

- `AndroidLocationBridge` 在真实定位之上补充来源与 GNSS 元数据：修复字段从 11 个扩展为 13 个（新增外部配件标记与来源代码），通过 `GnssStatus.Callback` 采集可见/参与定位卫星数、C/N0 最大/均值、星座 bitmask 和逐卫星信息（`svid`/`constellationType`/`azimuthDegrees`/`elevationDegrees`/`cn0DbHz`/`usedInFix` 等）；通过 `registerGnssMeasurementsCallback` 采集原生 `GnssMeasurementsEvent`（卫星原始测量与 `GnssClock`），同时读取 `Location.getExtras()` 的 `satellites`/`usedInFix`/`maxCn0`/`meanCn0` 作为回退。`guest/runtime-location/bridge.m` 兼容旧的 11 值发送端，并把 `isProducedByAccessory` 传入 `CLLocationSourceInformation`。
- 安卓侧把本机定位声明为外部 GNSS 来源：默认所有非 mock 的 `Location` fix 置 `accessory=1`（`CLLocationSourceInformation.isProducedByAccessory=YES`），同时 `source` 仍按 provider 映射（gps=1/network=2/fused=3/passive=4）；可通过 `Location` extra `isExternalAccessory=false/true` 显式覆盖。卫星数/C/N0 仅透传宿主真实 `GnssStatus`，不伪造 RTK/原始观测数据。
- 外部声明数据透传：`guest/location.m` 在 `CLLocation` 上通过关联对象和 `IOSRuntimeExternalGNSS` category 提供 `externalGNSSInfo`/`gnssSatellites`/`gnssMeasurements`/`gnssClock`/`satellitesInfo`/`satelliteNum` 等只读属性（不伪造值，无宿主数据时返回空/nil），供兼容层与协议适配代码读取；`tests/ikernel/test_location_metadata.py` 覆盖这些契约。
- 真机验证（`build/location-meta-verify.log`、`build/runtime-render/backboard.HkIM67/guest.log`、`build/external-gnss-verify.log` / `backboard.WmU1w7/guest.log` 及本轮 `build/external-gnss-metadata-verify.log` / `backboard.BSxaUj/guest.log`）：运行 CarPlay 桌面时客体日志连续出现 `RuntimeLocation received fix accuracy=30.0 ... simulated=0 accessory=1 source=3`、`source=2`，并输出 `provider=fused sats=0/23 cn0=0.0/0.0 mask=13 satInfo=23 raw=0 clock=1`（K70 仅暴露卫星列表与时钟，未暴露原始观测，故 `raw=0`）；Android logcat 同时显示 `Fix provider=fused/network`；确认非 mock 安卓定位已声明为外部 GNSS 来源，卫星列表/时钟随外部来源附带，37 项 unittest 通过。高德是否进入 `isExternalAccessory`/高精度/车道级分支仍需在真实导航路线中观察。
- 仍无法通过兼容层生成厘米级 RTK：需要真实高精度 GNSS 接收机/CORS 差分源；当前已透传 Android 实际提供的卫星列表、`GnssMeasurements`（若设备支持）与 `GnssClock`，缺失字段不以伪造值填充。

### 9.12 无线协议专项实验记录

| # | 原限制 | 该轮结果 | 证据 / 阻塞 |
| --- | --- | --- | --- |
| 1 | 整进程 `bindProcessToNetwork`，无法避免影响手机其他流量 | 已解决 | `wifi::route_socket` 按 socket `SO_BINDTODEVICE wlan0`，只在 CarPlay 进程 socket 上生效；真机 `wifi.route fd=24 ... port=45678 result=0` 且 TCP 连接成功（`build/test-wifi-route.log`、`backboard.LEVpRD/guest.log`） |
| 2 | 只有 STA 入网，没有 AP/P2P 热点模式 | 已解决 | AP：`WifiManager.startSoftAp/stopSoftAp` 真机 `ap_on mode=3`（`build/test-wifi-ap.log`）；P2P：`WifiP2pManager` discover/start-group/remove-group + 客体 `net.idroid.p2p`，真机 `DIRECT-xyRuntimeP2P passLen=11 owner=true freq=5320 flags=7`，停止后 `flags=0`（`build/test-carplay-p2p8.log`、`backboard.5LOGxD/guest.log`） |
| 3 | 无 Bonjour/mDNS 发现与无线会话协商 | 发现/解析与服务链路已解决，真实车机会话待外部条件 | Android `NsdManager` 浏览/解析经 `IDWN` 写入 ikernel mDNS 表；`idroid-dns` 提供 `/var/run/mDNSResponder` Unix socket，libc `getaddrinfo(*.local)`、`DNSServiceBrowse`/`DNSServiceResolve` 真机 `rc=0`，解析 `RuntimeCarPlayTest.local port=5000`；`airplayd` 按需拉起且 `com.apple.airplay.endpoint.xpc`/`com.apple.carkit.sessionRequestHandler`/`com.apple.airplay.receiver.services` Mach 查询成功；真实车机 AirPlay 配对/会话协商仍需真实车机 |
| 4 | 客体缺少原生 `/usr/sbin/wifid` 驱动 | 已解决 | 从固件解密 DMG 提取 `wifid` + `WiFiPolicy.framework` 资源并纳入客体根；真机 `posix_spawn /usr/sbin/wifid -> pid 4` 且持续运行，不再 SIGTRAP |
| 5 | 无真实 MFi 证书/认证、真实车机 RFCOMM/iAP2 会话与视频音频服务 | 证书验证与 MFi 认证已通过 MacPlay 真机链路验证；配对提示/会话与音视频服务未解决 | MacPlay 真实 RFCOMM/iAP2 链路完成 `IdentificationAccepted`，原生 `accessoryd`/`trustd` 对 MacPlay 的 Apple Accessories 证书链做真实 PKIX 验证后返回 `bAuthPassed=1`、`Authentication state: [Passed]`（见 9.14）；`airplayd` 已随 CarPlay 环境拉起并注册 Mach 服务；开发调试用的证书全信任与 MFi 认证绕过代码已按要求移除；下一步是配对提示/会话建立及 `mediaplayd`/CoreMedia 音视频通道 |

### 9.13 无线验收边界

应用目录来自 P0 的安装记录，进程及端点由 P1 的生命周期服务管理，车载场景依赖 P2 的显示和工作区机制。P3 以实际接收端点击、地图交互、返回和重连为验收路径。P4 再处理壁纸、图标布局、仪表盘与媒体体验。

### 9.14 MacPlay 真实 iAP2 / MFi 证书验证链路

- 目标：不使用证书全信任或 MFi 绕过，使用真实 Apple Accessories 证书链完成 MacPlay 与原生 `accessoryd`/`trustd` 的认证往返。
- 问题根因：
  - MacPlay 使用 Apple Accessories 证书链（叶子证书序列号 `24ACBB48646F8077F7463523085B60D2`，签发者 `Apple Accessories Certification Authority - 00000002`），trustd XPC 请求 policy OID 为 `1.2.840.113635.100.1.52`，并携带 6 张证书与 3 个显式 anchors（`anchorsOnly=1`）。
  - `guest/runtime-trustd/main.m` 原先只接受 TLS policy，遇到 Apple Accessory policy 直接返回拒绝；随后发现 Android host 的 Java PKIX 不识别该证书链叶子上的 Apple 私有 critical 扩展 `1.2.840.113635.100.6.36`，错误为 `unhandled critical extension` / `SunCertPathBuilderException`。
- 实现：
  - `guest/runtime-trustd/main.m` 明确接受 Apple Accessory policy `1.2.840.113635.100.1.52`，将证书链、显式 anchors、`anchorsOnly` 与验证时间发送给宿主 `AndroidTrustService`/`ServerTrust`；不再输出调试请求 dump，也不包含全信任开关。
  - `app/src/main/java/dev/iosruntime/ikernel/ServerTrust.java` 增加 `AppleAccessoryExtensionChecker`（`PKIXCertPathChecker`）：在 PKIX 路径构建中声明宿主理解 Apple 私有 critical 扩展 `1.2.840.113635.100.6.36`，仍由 Java PKIX 对原始证书字节执行签名、有效期、锚点链与 `anchorsOnly` 校验，不修改证书 DER，也不放宽 TLS hostname/EKU 校验。
- 真机验证（K70 `aeeed727` + MacPlay `MacPlayReceiver`，无任何 trust-all/MFi 绕过注入）：
  - 运行日志：`build/macplay-phone-trustdiag7.log`、`build/macplay-k70-trustdiag7.log`；guest 运行目录 `build/runtime-render/backboard.UnqS9C`。
  - MacPlay：`MacPlay iAP2 service found ... channel=7` → `MacPlay RFCOMM connected` → `[cp] bt: identification accepted` → `[cp] bt: MFi auth succeeded` → `{"stage":"配件认证已通过"}` → `[cp] vehicle status: subscribed`。
  - 客体 trustd：`RuntimeTrust host= accepted=1 operation=8 certs=6 anchors=3 anchorsOnly=1`；原生 accessoryd 输出 `bAuthPassed=1`、`Authentication state changed: [Passed]`、`_logAuthPassedEvent`。
  - 同期 HTTPS 仍走真实系统证书校验：`RuntimeTrust host=api.open-meteo.com accepted=1 operation=8 certs=4 anchors=0 anchorsOnly=0`。
- 该轮观测：认证通过后 `carkitd` 配对提示因当前无配对展示会话而失败（`failed to present setup prompt`、`cannot perform prompt presenter action, no session`），尚未完成车机配对/会话建立和无线 CarPlay Display/音视频协商；下一步可在不伪造认证结果的前提下补齐配对提示/会话管理。
