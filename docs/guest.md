# 客体组件

`guest/` 保存运行在 iOS 客体进程中的自研代码。它们由 iPhoneOS SDK 编译为 Mach-O 可执行文件或动态库，在 Android 上由 ikernel 加载；Android Activity 和硬件桥接代码位于 `app/`。

这些组件提供启动应用所需的有限服务、协议接口和 Android 能力桥接。UIKit、Foundation、QuartzCore、Security 等框架仍来自使用者本地准备的固件；`guest/` 不包含完整 iOS 实现或苹果系统库。

## 目录职责

| 内容 | 职责 |
| --- | --- |
| `runtime-services/` | 承载自研 XPC 服务，统一宿主启动、模块生命周期与共享基础设施。 |
| `runtime-services/acc-transport/` | 承载 ExternalAccessory iAP2 传输。 |
| `runtime-services/carplay-prompt/` | 维护 CarPlay 配对请求与用户确认。 |
| `runtime-services/dns/` | 将 iOS DNS-SD 和 DNS 查询接到 Android 解析器，提供网络解析桥接。 |
| `entitlements/` | 客体显示组件签名使用的权限声明，本身不实现服务。 |
| `runtime-services/location/` | 实现原生 CoreLocation 客户端的定位和罗盘服务。 |
| `runtime-services/mobilegestalt/` | 回答显示规格和设备能力等有限的 MobileGestalt XPC 查询。 |
| `runtime-services/board/` | 通过管理器的进程状态提供启动应用所需的 RunningBoard XPC 子集。 |
| `runtime-display/` | 回答 BackBoard 主屏尺寸、比例等查询的最小显示服务。 |
| `runtime-services/motion/` | 为原生 CoreMotion 提供 IOHID 运动采样。 |
| `runtime-manager/` | 管理客体进程、bootstrap 服务注册与查找、按需启动及 persona。 |
| `runtime-render/` | 使用原生 QuartzCore 建立独立渲染服务及虚拟显示，含原生显示联调脚本。 |
| `runtime-scene-host/` | 管理应用场景和 FrontBoard 退出请求，将应用窗口接入原生 BackBoard 的显示与输入链。 |
| `runtime-services/trust/` | 接收 Security XPC 请求，将证书链和主机名交给 Android 信任后端验证。 |
| `runtime-webkit/` | 当前只有 `prepare-data.sh`，用于初始化客体 Data 目录，不是 WebKit 实现。 |
| `runtime-xpc/` | XPC 回显和服务生命周期测试探针，不是应用运行所需的通用服务。 |

## APK 与应用启动路径

[app/build.gradle](../app/build.gradle) 的 `preBuild` 覆盖内核、图形组件、客体服务及资源打包。下表列出其中四项基础资产，完整构建关系见[构建说明](build.md)。

| Gradle 任务 | APK 资产 |
| --- | --- |
| `:app:buildRuntimeManager` | `RuntimeManager` |
| `:app:buildRuntimeDisplay` | `RuntimeDisplay` |
| `:app:buildRuntimeRender` | `RuntimeRender` |
| `:app:buildRuntimeServices` | `RuntimeServices` |

正式资产生成在 `app/build/generated/guest/assets/`。RuntimeDisplay 和 RuntimeRender 仅进入 Debug 的诊断资产目录。定位与运动通过 RuntimeServices 的原生服务接口接入。

日常测试从[APK 首页](workspace.md)进入。应用的原生场景路径由 BackBoard 显示与合成，应用和 BackBoard 连接 GPU host，Android 面板通过 AHardwareBuffer 显示。独立 RuntimeDisplay 和 RuntimeRender 用于其他显示路径。

[run-app.sh](../scripts/run-app.sh) 的隔离捕获路径调用 [test-backboard.sh](../guest/runtime-render/test-backboard.sh)，通过 `runtime-webkit/prepare-data.sh` 初始化 Data，使用 `runtime-render/EventProcessorConfiguration.plist` 配置触摸。各入口的输入与设备影响见[测试说明](testing.md)。

## 构建

所有命令均在仓库根目录执行。需要 macOS、完整 Xcode 的 iPhoneOS SDK、`xcrun` 和 `codesign`。脚本自动进行 ad hoc 签名；render 和 scene host 还嵌入显示权限及 DER entitlement。客体文件不能作为 Android ELF 直接执行。

### 客体架构规则

自研独立程序默认构建为 `arm64`，包括 RuntimeManager、RuntimeServices、runtime-installer、runtime-scene-host、runtime-ea-consumer 及独立诊断程序。各组件的 iOS 最低部署版本保持原有设置。

加载到原生进程内的 `libRuntimeTouch.dylib`、`libRuntimeCarPlay{Pairing,Session,Service,App}.dylib`、RuntimeAudio 和 H264H7 显式构建为 `arm64e`，以匹配所在原生进程的 ABI。苹果固件、共享缓存和第三方 GPU 组件沿用各自的架构。

IPC 静态库同时提供 arm64 和 arm64e，XPC 静态库仅提供 arm64。正式目标与独立构建脚本按消费方架构选择归档，路径和构建入口见[构建说明](build.md#ipc-静态库)。

构建 APK 还需要 JDK 17、Android SDK 35、NDK `30.0.16248370` 和 SDK 中的 CMake 3.22.1。Android SDK 通过 `local.properties` 的 `sdk.dir` 或 `ANDROID_HOME` 指定。

```sh
./gradlew :app:assembleDebug --offline
```

输出为 `app/build/outputs/apk/debug/app-debug.apk`，内核为 `app/build/ikernel/ikernel`。`--offline` 要求 Gradle 插件和依赖已缓存；首次构建可移除此参数。当前 APK 打包需要[本地固件和 GPU 输入](dependencies.md)，Gradle 构建 GPU 运行库。

单独验证表中四项资产时可执行以下命令。

```sh
./gradlew :app:buildRuntimeManager :app:buildRuntimeDisplay \
  :app:buildRuntimeRender :app:buildRuntimeServices --offline
```

场景宿主与独立探针可按需构建，Gradle 产物位置见[构建说明](build.md)。

```sh
./gradlew :app:buildSceneHost
mkdir -p build/guest
guest/runtime-services/board/build.sh build/guest/runtime-services/board-xpc
guest/runtime-services/mobilegestalt/build.sh build/guest/MobileGestaltHelper
guest/runtime-xpc/build.sh "$PWD/build/guest/runtime-xpc"
```

DNS、Trust、RuntimeBoard、MobileGestalt、配对提示和配件传输由 `:app:buildRuntimeServices` 编译。独立构建自动准备 Guest XPC 与 IPC 归档。

`entitlements/` 和 Data 初始化脚本不需要编译。

## 验证与运行前置条件

本机可运行脚本和 IPA 容器处理测试，不需要连接设备：

```sh
python3 -m unittest discover -s tests/ikernel
```

构建与签名只能证明产物可生成。客体运行测试还需要选定的 arm64 Android 设备、adb、已部署的 ikernel、准备后的固件根目录和原生系统服务。相关入口包括 [test-runtime.sh](../tools/ikernel/test-runtime.sh)、[runtime-render/test.sh](../guest/runtime-render/test.sh) 和 [test-location-service.sh](../tests/ikernel/test-location-service.sh)；它们会操作设备，不能作为纯本机测试运行。定位测试需要 Android viewer 位于前台并已获使用期间定位权限。

运行用户应用需要使用者有权使用的未加密 IPA、完整系统资源和匹配的 GPU host、驱动及客体 bundle。输入约定见 [local/README.md](../local/README.md)，GPU 构建见 [tools/gpu/README.md](../tools/gpu/README.md)，启动与保留 Data 复跑见 [项目 README](../README.md)。组件编译结果与 APK 设备验收分别记录。

固件、官方库、IPA、应用 Data、日志和构建产物留在 Git 忽略目录；自研客体源码、接口声明、权限配置和构建脚本进入版本控制。
