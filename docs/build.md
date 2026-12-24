# Gradle 构建与打包

在 macOS 仓库根目录使用 Gradle Wrapper。先按[依赖说明](dependencies.md)准备工具链和本地输入。构建无需手机，安装和设备测试需要 Android 设备。

| 命令 | 用途 |
| --- | --- |
| `./gradlew :app:assembleDebug` | 生成 `app/build/outputs/apk/debug/app-debug.apk` |
| `./gradlew :app:installDebug` | 构建并安装 Debug 包，建议仅连接目标设备 |
| `./gradlew :app:assembleRelease` | 构建 Release 变体，分发签名及设备验收另行确认 |
| `./gradlew :app:check` | 执行已接入 Gradle 的检查，独立测试见[测试说明](testing.md) |
| `./gradlew :app:assembleDebug --dry-run` | 排查任务遗漏和依赖顺序，不生成 APK |
| `./gradlew clean` | 清理 Gradle 构建输出，不清除设备用户数据 |

依赖已缓存时可加 `--offline`。项目只有 [`:app`](../app/build.gradle) 一个模块。查看编译任务用 `./gradlew :app:tasks --all`。

## 当前任务和产物

| Gradle 任务 | 输入与工具 | 产物或使用方 |
| --- | --- | --- |
| `buildIkernel` | 内核源码、Android NDK、CMake、`scripts/build-kernel.sh` | `app/build/ikernel/ikernel` 与 APK 原生库 |
| `buildRuntimeGpu` | GPU 源码、Rust、NDK、`scripts/build-apk-gpu.sh` | `app/build/generated/gpu/jni/` |
| `buildRuntimeManager`、`buildSceneHost` 等 | Guest 源码、组件构建脚本、Xcode iPhoneOS SDK | `app/build/generated/guest/assets/` 下的 Mach-O 文件 |
| `buildRuntimeServices` | DNS、Trust、RuntimeBoard、MobileGestalt、配对提示、配件传输和服务宿主源码、Guest XPC 与 IPC 静态库 | `app/build/generated/guest/assets/RuntimeServices`，部署为 `/usr/local/bin/runtime-services` |
| `buildGuestXpc` | `guest/xpc/`、iPhoneOS SDK、clang、libtool | `app/build/xpc/iphoneos-arm64e/libruntime_xpc.a`，供 RuntimeManager 与 RuntimeServices 链接 |
| `buildRuntimeDns`、`buildRuntimeTrust` | 自研 DNS 和信任服务源码 | `app/build/standalone/guest/` 下的独立诊断程序，正式包使用 RuntimeServices |
| `stageGpuBundle` | `runtimeFirmwareRoot` 所选固件的 reims 图形资源 | `app/build/generated/guest/assets/reims-graphics.bundle/` |
| `buildHostFwprep` | Go、cgo、`scripts/build-fwprep.sh host` | 构建机使用的 `build/host/fwprep` |
| `buildH264H7Videoencoder` | Guest 视频编码器、Xcode iPhoneOS SDK | `H264H7.videoencoder`，部署到 Guest 的 `/System/Library/VideoEncoders/` |
| `buildRuntimeAudio` | Xcode 的 macOS SDK 提供 AudioServerPlugIn 声明，iPhoneOS SDK 编译插件，依赖 generateHostLinkProtocol | `RuntimeAudio.driver`，进入 Guest 的 `System/Library/Audio/Plug-Ins/HAL` |
| `packageRuntimeAssets` | 固件、Guest 资产、Python 3、fwprep | `app/build/generated/runtime/assets/`，随 APK 打包 |

`main` 源集统一接入原生库、Guest 服务和运行资源，Debug、Release 使用同一组构建任务及资源目录。`preBuild` 汇集组件任务，`packageRuntimeAssets` 显式依赖服务和宿主 fwprep 的构建产物，并声明固件、无线资源及生成工具输入。资源工具每次扫描文件元数据，仅重压缩变化的文件。两个变体均重新执行最终 APK 打包，以适配超过 2 GiB 的资源归档。

固件根目录默认是 `local/firmware/root/`，可通过 `-PruntimeFirmwareRoot=/path/to/root` 覆盖；系统资源与 `stageGpuBundle` 同时采用该路径。GPU 源码配置见[依赖说明](dependencies.md)，驱动从 `local/gpu/driver/` 打包。

APK 构建不读取用户 IPA，不生成预装应用。安装后的首页通过系统文件选择器导入应用，由 Android Host 进程内解析和解包；本地测试样本独立于 APK 资源和构建依赖。APK 不打包 Go 运行时工具。

[资源打包工具](../scripts/package-runtime-assets.py) 保留同版固件的 `System/Library/xpc/launchd.plist`，将[补充服务声明](../guest/runtime-manager/providers.plist) 放入 `/usr/local/share/runtime/`。服务发现、进程环境与启动顺序由 [RuntimeManager](runtime-manager.md) 管理。

设备固件探针还可通过 `scripts/build-fwprep.sh android` 交叉编译 `build/android/fwprep`。常规 APK 构建由 Gradle 调用宿主工具。

[Guest CMake 构建设计](guest-cmake.md)列出目标依赖、特殊签名和迁移验收。当前任务仍按上表执行。

## 修改构建链

新增二进制时，由构建任务声明源码、头文件、资源和配置输入，输出写入构建目录。通过 Gradle 任务依赖把产物交给打包任务。新增运行组件还需登记[服务来源和调用方](services.md)。

排查运行时缺文件时，沿源文件、组件输出、打包清单、APK 内容、设备释放目录逐层定位。只在某台设备上补文件无法验证构建可复现性。

## 本机协议生成

Gradle 通过 `scripts/generate-protocol.py` 将各模块的字段定义分别生成 C 头文件、同名 C 实现和 Java 消息类。定义包含字段顺序、整数与浮点宽度、小端序、固定长度、变长载荷及范围。生成器只依赖 Python 3。头文件只声明常量、类型和 C ABI，编解码函数由对应的 `.c` 实现。修改消息后同步更新这两个文件。

| 任务 | 输入 | 原生接口和实现 | Java 类 |
| --- | --- | --- | --- |
| generateHostLinkProtocol | scripts/hostlink-*.json | app/src/main/cpp/kernel/hostlink/protocol.{h,c} | HostLinkProtocol |
| generateRuntimeControlProtocol | scripts/runtime-control.json | guest/runtime-scene-host/control-protocol.{h,c} | RuntimeControlProtocol |
| generateCarPlayPromptProtocol | scripts/carplay-prompt.json | guest/runtime-services/carplay-prompt/prompt-protocol.{h,c} | CarPlayPromptProtocol |

## IPC 静态库

| 环境 | 构建入口 | 产物 | 链接方 |
| --- | --- | --- | --- |
| Android NDK arm64-v8a | `./gradlew :app:buildIkernel`，CMake 目标 runtime_ipc | `app/build/ikernel/libruntime_ipc.a` | ikernel、runtime_display、displayrelay |
| iPhoneOS arm64e | `./gradlew :app:buildGuestIpc` | `app/build/ipc/iphoneos-arm64e/libruntime_ipc.a` | 位置、信任、输入、场景、CarPlay 提示和会话组件 |

Guest 构建使用 Xcode 的 iPhoneOS SDK、clang 和 libtool。`guest/ipc/build.sh OUTPUT.a` 编译独立静态库。Gradle 通过 `RUNTIME_IPC_LIBRARY` 向各组件传入归档路径。单独运行组件的 build.sh 时，`guest/ipc/prepare.sh` 在输出目录临时构建同一份库，结束时回收。独立桌面探针也走此入口。协议实现与各自调用方一同编译。APK 只打包链接完成的可执行文件与动态库。

## Guest 管理与服务宿主

RuntimeManager 是 Guest PID 1，链接 XPC 静态库的 Bootstrap 端，读取 `/System/Library/xpc/launchd.plist` 与 `/usr/local/share/runtime/providers.plist`。全部六个服务模块由同一任务 `dev.iosruntime.services` 的独立 RuntimeServices 进程承载，PID 1 不链接其业务实现。

独立构建入口为 `guest/runtime-manager/build.sh OUTPUT`、`guest/runtime-services/build.sh OUTPUT` 和 `guest/xpc/build.sh OUTPUT.a`。两个程序均由 iPhoneOS SDK 编译为 arm64e 并签名。Gradle 通过 `RUNTIME_XPC_LIBRARY` 传入归档；独立构建未指定时，由 `guest/xpc/prepare.sh` 临时构建并回收。RuntimeServices 同时链接 Guest IPC 库。Release 从 runtime-manifest.json 和 runtime-files 下的 RTD 文件释放 Guest 资源。Debug 额外提供诊断程序与探针使用的 RuntimeManager、RuntimeServices 和定位库。
