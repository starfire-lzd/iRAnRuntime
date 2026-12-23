# 工具链与本地依赖

[本地输入清单](../local/README.md)维护文件布局，[固件说明](apple-firmware.md)记录资源范围，[GPU 说明](../tools/gpu/README.md)记录源码获取和构建。以下按使用方定位依赖。

| 使用方 | 输入 | 位置及配置 |
| --- | --- | --- |
| Android 构建 | macOS、JDK 17、SDK 35、NDK `30.0.16248370`、CMake 3.22.1 | SDK 路径使用 `local.properties` 的 `sdk.dir` 或 `ANDROID_HOME` |
| Guest 编译 | Xcode、iPhoneOS SDK、xcrun、codesign | 使用当前选中的 Xcode |
| 资源准备 | Python 3、Go 与 cgo | [工具目录](../tools/)和 [Gradle 任务](build.md) |
| GPU | Rust、GPU 源码、上游补丁及驱动 | [版本与来源](../tools/gpu/gpu/sources.lock)，驱动见本地输入清单 |
| 系统根目录 | 同版固件、共享缓存、系统服务、框架和图形资源 | 默认 `local/firmware/root/`，资源打包可指定 `-PruntimeFirmwareRoot=…` |
| 无线桌面 | 桌面应用、网络与电源管理组件、系统资源 | `local/carplay/` |
| 当前高德样本 | 有权使用的未加密 IPA | 默认 `local/apps/amap.ipa`，可指定 `-PruntimeAmapIpa=…` |

GPU 源码查找优先级为 `IDROID_GPU_SRC`、`local.properties` 的 `gpu.src.dir`、仓库内 `tools/gpu/work/src`。切换工作区时检查前两项，避免意外编译其他目录的源码。

## 当前限制

- `stageGpuBundle` 仍从默认固件目录读取 reims 图形资源。覆盖固件根目录时需要保证两处资源版本一致。
- 当前打包流程读取高德样本及无线桌面资源。移除用户 IPA 的构建期依赖属于 [P0 应用管理](application.md)。
- 首次准备根目录时核对 `registry.bin`、已准备的 arm64e 共享缓存、ICU、`usr/share/langid`、FontServices、CoreUI、HID 插件和匹配的 reims 图形 bundle。固件目录应保留 dyld 和服务程序的执行权限。私有输入与设备日志留在本地。
