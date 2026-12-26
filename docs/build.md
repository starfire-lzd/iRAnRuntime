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

## GitHub 自动出包

[APK 流水线](../.github/workflows/build-apk.yml) 在推送 `main` 或从 Actions 页面手动运行时，执行 `:app:assembleDebug`。成功后从本次运行的 Artifacts 下载 `iRAnRuntime-debug-运行编号`，解压得到 `app-debug.apk`。产物保留 7 天，包含自研组件和 Debug 诊断能力，使用 Android Debug 签名。APK 不包含 Apple 固件、系统框架和共享缓存。

### 执行环境

使用 GitHub 托管的 `xcode-27` macOS runner 和 Xcode 27.2，无需注册自己的 Mac 或上传固件。流水线安装 JDK 17、Android SDK 35、NDK `30.0.16248370`、CMake 3.22.1 和 `tools/fwprep/go.mod` 指定的 Go 版本，按 GPU 锁定清单获取源码并准备 Rust Android target。Turnip 驱动与加载组件由锁定源码构建，随 APK 提供；PanVK 不在此流水线中构建。

在 Actions 中选择 `iRAnRuntime APK` → Run workflow 可手动构建。完成构建并上传 APK 才表示自动出包通过；安装、首次下载、启动与设备功能按[测试说明](testing.md)单独验收。

### 已知限制

Release 签名与 GitHub Releases 发布尚未接入。GitHub 托管环境的 Debug 签名可能随构建机更换而变化，签名不一致时不能直接覆盖安装旧包。

## 当前任务和产物

| Gradle 任务 | 输入与工具 | 产物或使用方 |
| --- | --- | --- |
| `buildIkernel` | 内核源码、Android NDK、CMake、`scripts/build-kernel.sh` | `app/build/ikernel/ikernel` 与 APK 原生库 |
| `buildRuntimeGpu` | GPU 源码、Rust、NDK、iOS SDK、`scripts/build-apk-gpu.sh` | `app/build/generated/gpu/jni/` 和 `reims-graphics.bundle/` |
| `buildRuntimeManager`、`buildSceneHost` 等 | Guest 源码、组件 CMake 定义、Xcode iPhoneOS SDK | `app/build/generated/guest/assets/` 下的 Mach-O 文件 |
| `buildRuntimeServices` | DNS、Trust、RuntimeBoard、MobileGestalt、配对提示、配件传输和服务宿主源码、Guest XPC 与 IPC 静态库 | `app/build/generated/guest/assets/RuntimeServices`，部署为 `/usr/local/bin/runtime-services` |
| `buildGuestXpc` | `guest/xpc/`、iPhoneOS SDK、clang、libtool | `app/build/xpc/iphoneos-arm64/libruntime_xpc.a`，供 RuntimeManager 与 RuntimeServices 链接 |
| `buildRuntimeDns`、`buildRuntimeTrust` | 自研 DNS 和信任服务源码 | `app/build/standalone/guest/` 下的独立诊断程序，正式包使用 RuntimeServices |
| `stageGpuBundle` | `buildRuntimeGpu` 从同套源码构建的 reims 图形资源 | `app/build/generated/guest/assets/reims-graphics.bundle/` |
| `buildHostFwprep` | Go、cgo、`scripts/build-fwprep.sh host` | 构建机使用的 `build/host/fwprep` |
| `buildAndroidFwprep` | Go、cgo、NDK、`scripts/build-fwprep.sh android` | APK 的 `libfwprep.so`，首次运行提取和准备固件 |
| `stageRuntimeSetup` | 固件路径清单、项目 Data 初始化脚本 | APK 的 `runtime-setup/`，供设备准备工具读取 |
| `buildH264H7Videoencoder` | Guest 视频编码器、Xcode iPhoneOS SDK | `H264H7.videoencoder`，部署到 Guest 的 `/System/Library/VideoEncoders/` |
| `buildRuntimeAudio` | Xcode 的 macOS SDK 提供 AudioServerPlugIn 声明，iPhoneOS SDK 编译插件，依赖 generateHostLinkProtocol | `RuntimeAudio.driver`，进入 Guest 的 `System/Library/Audio/Plug-Ins/HAL` |
| `packageRuntimeAssets` | Guest 资产、Python 3 | `app/build/generated/runtime/assets/`，仅打包项目组件和配置 |

`main` 源集统一接入原生库、Guest 服务和运行资源，Debug、Release 使用同一组构建任务及资源目录。`preBuild` 汇集组件、设备 fwprep 和初始化脚本，`packageRuntimeAssets` 显式依赖服务与图形 bundle。资源工具每次扫描文件元数据，仅重压缩变化的文件。两个变体均重新执行最终 APK 打包。

标准构建不读取 `local/firmware/root/` 或 `local/carplay/`。仅供本地研究的完整资源构建可显式传入 `-PruntimeIncludeAppleResources=true`，并按本文末尾准备输入，`-PruntimeFirmwareRoot=/path/to/root` 可指定固件根目录。图形 bundle 由 `buildRuntimeGpu` 构建。GPU 源码配置见[依赖说明](dependencies.md)，驱动从 `local/gpu/driver/` 打包。

APK 构建不读取用户 IPA，不生成预装应用。安装后的首页通过系统文件选择器导入应用，由 Android Host 进程内解析和解包；本地测试样本独立于 APK 资源和构建依赖。fwprep 仅用于首次固件准备，不参与 IPA 安装。

[资源打包工具](../scripts/package-runtime-assets.py) 将[补充服务声明](../guest/runtime-manager/providers.plist) 放入 `/usr/local/share/runtime/`。设备首次准备从固件提取同版 `System/Library/xpc/launchd.plist`。服务发现、进程环境与启动顺序由 [RuntimeManager](runtime-manager.md) 管理。

设备固件探针还可通过 `scripts/build-fwprep.sh android` 交叉编译 `build/android/fwprep`。常规 APK 构建由 Gradle 调用同一入口并打包到原生库目录，设备从该可执行目录启动工具。

[Guest CMake 构建设计](guest-cmake.md)列出目标依赖、特殊签名和迁移验收。正式目标用 `./gradlew :app:buildGuestMain`，五项 Debug 诊断用 `./gradlew :app:buildGuestDiagnostic`。一次请求可并列多个单目标，同一构建树只运行一次 Ninja。

Gradle 生成三组协议后调用 [build-cmake.sh](../guest/build-cmake.sh)。参数依次为 Android SDK 的 `cmake/3.22.1/bin`、构建树、产物目录、静态库根目录和目标列表。脚本通过 xcrun 选择 Xcode，用 SDK 自带的 Ninja 在 `app/build/guest-cmake/{main,diagnostic,standalone}/ninja` 保留对象文件。切换 clang 或 SDK 后重建相应缓存。独立宿主测试传入自己的输出目录，不访问设备。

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
| iPhoneOS arm64 | `./gradlew :app:buildGuestIpc` | `app/build/ipc/iphoneos-arm64/libruntime_ipc.a` | RuntimeServices、RuntimeSceneHost 与独立诊断程序 |
| iPhoneOS arm64e | 同上，同时构建两个架构 | `app/build/ipc/iphoneos-arm64e/libruntime_ipc.a` | RuntimeTouch、RuntimeCarPlaySession 等进程内库 |

Guest IPC 提供 `runtime_ipc`（arm64）和 `runtime_ipc_arm64e` 两个 CMake 目标；`buildGuestIpc` 通过 `guest_ipc` 聚合目标同时构建并导出两份归档。Guest 组件用 `target_link_libraries` 按消费方架构链接公共静态库。独立桌面、配对提示和 Board 探针按需调用 `buildGuestIpc` 或 `buildGuestXpc`。独立构建脚本按消费方架构选择 `iphoneos-arm64` 或 `iphoneos-arm64e` 下的 IPC 归档；XPC 仅提供 arm64 归档。APK 只打包链接并签名的程序、库和插件。

## Guest 管理与服务宿主

RuntimeManager 是 Guest PID 1，链接 XPC 静态库的 Bootstrap 端，读取 `/System/Library/xpc/launchd.plist` 与 `/usr/local/share/runtime/providers.plist`。自研服务模块由同一任务 `dev.iosruntime.services` 的独立 RuntimeServices 进程承载，PID 1 不链接其业务实现。

单独构建使用 `./gradlew :app:buildRuntimeManager :app:buildRuntimeServices`。两个程序均为已签名的 arm64 文件，共用 XPC 归档，RuntimeServices 另链接 IPC。Release 从 runtime-manifest.json 和 runtime-files 下的 RTD 文件释放 Guest 资源。Debug 额外提供诊断程序及正式 Manager、Services 的副本。

## 苹果资源一键准备

新 checkout 在仓库根目录运行：

```sh
python3 scripts/prepare-resources.py
./gradlew :app:assembleDebug
```

准备脚本自动构建宿主 fwprep，下载固定的 `iPhone14,7 / 24B156` IPSW，提取 OS 与 Cryptex 资源，处理整套 arm64e 共享缓存和设备树，再生成 `local/firmware/root/` 与 `local/carplay/`。依赖 Python 3、curl、Go、cgo 和 macOS 命令行开发工具；不需要连接设备，不调用 Android 版 ikernel。

下载由 [download-firmware.py](../scripts/download-firmware.py) 完成，默认使用脚本中固定的苹果官方下载地址，原始 IPSW、镜像和续传文件留在 `local/firmware/downloads/`。准备过程还需要提取后的系统资源及临时空间，建议至少预留 35 GB。固件下载中断后重跑会续传 `.ipsw.part`；提取或缓存处理失败会清理临时产物，保留正式资源。共享缓存每次都从原始镜像提取后处理，避免对已重定位的缓存重复操作。

已有正式资源时，显式指定 `--replace` 才会在准备成功后替换根目录和 CarPlay 资源。下载文件、GPU 目录和其他本地输入不受影响：

```sh
python3 scripts/prepare-resources.py --replace
```

已有同版 IPSW 或镜像时可以跳过下载；镜像目录需同时包含 BuildManifest.plist、两份 `.dmg.aea` 和设备树：

```sh
python3 scripts/prepare-resources.py --ipsw /path/to/Restore.ipsw
python3 scripts/prepare-resources.py --images /path/to/downloads
```

更换下载源时，用 `--url URL` 指定同版 IPSW 地址。`--output DIR` 可将 `firmware/root/`、`firmware/downloads/` 和 `carplay/` 放到另一个父目录；标准 Gradle 构建使用默认的 `local/` 布局。

### 资源范围

[OS 清单](../scripts/firmware/os-paths.txt)和 [Cryptex 清单](../scripts/firmware/cryptex-paths.txt)声明需要的系统程序、框架资源、字体、国际化、音频调音数据、HID 插件、服务启动声明及 WebKit 扩展。fwprep 的 `extract -paths FILE IMAGE DEST` 按卷内相对路径一次遍历提取，目录项包含整棵子树，文件项保留原路径及执行权限。准备脚本将 CarPlay 桌面、网络与电源管理组件以及桌面框架资源分配到打包工具读取的 `local/carplay/` 布局。

GPU 驱动和工具链按[依赖说明](dependencies.md)准备；GPU 源码与自研 Guest 程序仍由各自构建任务处理。苹果资源准备不包含用户 IPA、用户数据和设备采集文件。固件及派生资源保持 Git 忽略，不随源码提交。
