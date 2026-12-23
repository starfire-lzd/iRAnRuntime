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
| `buildAmapGpu` | GPU 源码、Rust、NDK、`scripts/build-apk-gpu.sh` | `app/build/generated/gpu/jni/` |
| `buildRuntimeManager`、`buildRuntimeBoard`、`buildSceneHost` 等 | Guest 源码、组件构建脚本、Xcode iPhoneOS SDK | `app/build/generated/guest/assets/` 下的 Mach-O 文件 |
| `buildRuntimeDns`、`buildRuntimeInstaller` 等 | `scripts/build-runtime-dns.sh`、`guest/runtime-manager/build-installer.sh`、源码和权限声明 | Guest 服务资产 |
| `stageGpuBundle` | 匹配固件的 reims 图形资源 | Guest 图形 bundle |
| `buildHostFwprep` | Go、cgo、`scripts/build-fwprep.sh host` | 构建机使用的 `build/host/fwprep` |
| `packageRuntimeAssets` | 固件、Guest 资产、应用样本、Python 3、fwprep | `app/build/generated/runtime/assets/`，随 APK 打包 |

`preBuild` 汇集组件任务。当前 [资源打包工具](../scripts/package-runtime-assets.py) 调用 [启动器生成工具](../scripts/generate-amap-launcher.py)，由 Xcode 编译手机主屏与无线工作区启动器。服务选择和应用启动参数的迁移见[工程基础治理](runtime-roadmap.md#工程基础治理)。

设备固件探针还可通过 `scripts/build-fwprep.sh android` 交叉编译 `build/android/fwprep`。常规 APK 构建由 Gradle 调用宿主工具。

## 修改构建链

新增二进制时，由构建任务声明源码、头文件、资源和配置输入，输出写入构建目录。通过 Gradle 任务依赖把产物交给打包任务。新增运行组件还需登记[服务来源和调用方](services.md)。

排查运行时缺文件时，沿源文件、组件输出、打包清单、APK 内容、设备释放目录逐层定位。只在某台设备上补文件无法验证构建可复现性。
