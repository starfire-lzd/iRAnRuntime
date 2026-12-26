# 工具链与本地依赖

[本地输入清单](../local/README.md)维护文件布局，[固件说明](apple-firmware.md)记录资源范围，[GPU 说明](../tools/gpu/README.md)记录源码获取和构建。以下按使用方定位依赖。

| 使用方 | 输入 | 位置及配置 |
| --- | --- | --- |
| Android 构建 | macOS、JDK 17、SDK 35、NDK `30.0.16248370`、CMake 3.22.1 | SDK 路径使用 `local.properties` 的 `sdk.dir` 或 `ANDROID_HOME` |
| 输入桥宿主测试 | [Robolectric 4.17](https://github.com/robolectric/robolectric)（MIT）、[JUnit 4.13.2](https://github.com/junit-team/junit4)（EPL 1.0） | 从 Maven Central 和 Google Maven 解析测试运行依赖，按[测试说明](testing.md#原生编辑与系统输入法)配置，仅供宿主使用 |
| Guest 编译 | Android SDK 的 CMake 3.22.1 与同目录 Ninja、Xcode、iPhoneOS SDK、macOS SDK、xcrun、codesign | 使用当前选中的 Xcode，音频输出插件编译时引用 macOS SDK 的 CoreAudio HAL 接口声明，自研独立程序默认 iPhoneOS arm64，原生进程内库和插件显式使用 arm64e，详见[客体架构规则](guest.md#客体架构规则) |
| 固件准备工具 | Python 3、Go 与 cgo | [工具目录](../tools/)和 [Gradle 任务](build.md)；Go 版本由 `tools/fwprep/go.mod` 指定，交叉编译 fwprep 随 APK 提供 |
| GPU | Rust、iOS SDK、GPU 源码、上游补丁及驱动 | [版本与来源](../tools/gpu/gpu/sources.lock)，驱动见本地输入清单 |
| 系统根目录与无线桌面 | 同版固件、共享缓存、系统服务、框架、桌面及网络与电源管理资源 | 标准 APK 首次运行在用户确认 Apple 协议后从官方服务器下载并在设备内准备；本地研究完整包才使用 `local/firmware/root/` 和 `local/carplay/` |

GPU 源码查找优先级为 `IDROID_GPU_SRC`、`local.properties` 的 `gpu.src.dir`、仓库内 `tools/gpu/work/src`。路径指向同时包含 `reims-vgpu/` 和 `metal2vulkan/` 的父目录；Gradle 将选中的绝对路径传给 `scripts/build-apk-gpu.sh`，再传给 GPU 编译工具。版本与补丁由 `tools/gpu/gpu/sources.lock` 和 `tools/gpu/gpu/patches/` 管理。首次缺少源码时，构建脚本调用仓库的 `gpu-sources.sh` 获取并应用补丁，需要网络。提前准备流程见[GPU 说明](../tools/gpu/README.md)。切换工作区时检查前两项，避免意外编译其他目录的源码。

`buildRuntimeGpu` 从同套 reims-vgpu 源码构建 Android 宿主库和 arm64e 客体 bundle，需要 Xcode 的 iOS SDK。`stageGpuBundle` 将生成的 `app/build/generated/gpu/reims-graphics.bundle/` 复制到客体资源目录；固件根目录中的旧图形 bundle 不作为此任务输入。构建不会从手机获取固件或图形资源。

Go 与 cgo 用于构建固件资源准备工具 `fwprep`。Android 版本随 APK 打包，由 RuntimeFirmware 调用 `runtime` 子命令完成双卷提取、缓存和设备注册表准备。IPA 导入由 Android Host 进程内实现，不依赖 fwprep。`tools/fwprep/cmd/runtime-ipa` 及其 Go 单元测试保留为开发参考，可在 `tools/fwprep` 目录运行 `go test ./cmd/runtime-ipa`。

## 苹果资源准备

标准 APK 从 Apple 官方 iPhone14,7 的 iOS 27.2.1 / 24B156 IPSW 按 HTTP Range 下载所需的 System、Cryptex 和设备树成员，在设备私有目录准备环境。下载地址与固定成员记录在 `RuntimeFirmware.java`、`tools/fwprep/install.go` 和 `scripts/download-firmware.py`，更换版本时需一起更新。资源范围由 `scripts/firmware/` 的卷内路径清单维护。Apple 软件仍受适用的 [Apple 软件许可协议](https://www.apple.com/legal/sla/) 约束，下载前由应用提示用户阅读并确认。

本地研究可执行 `python3 scripts/prepare-resources.py` 自动下载固定版本固件，并准备系统根目录与无线桌面资源；参数、空间需求和替换行为见[一键准备说明](build.md#苹果资源一键准备)。固件及其派生资源不随源码和标准 APK 分发。

- 用户 IPA 在设备内安装，不参与 APK 构建。
- 首次准备根目录时核对 `registry.bin`、已准备的 arm64e 共享缓存、ICU、`usr/share/langid`、FontServices、CoreUI、HID 插件和匹配的 reims 图形 bundle。固件目录应保留 dyld 和服务程序的执行权限。私有输入与设备日志留在本地。

## 原生 IOHID 和虚拟音频插件

iPhone14,7 的 24B156 固件在 BuildManifest.plist 中将 `141-10327-223.dmg.aea` 标为 OS。原生 VirtualAudio.plugin 1.0.0 位于该卷的 `/Library/Audio/Plug-Ins/HAL`，由 audiomxd 在进程内加载，入口为 `New_VirtualAudio_PlugIn`。同版共享缓存提供其 41 个强链接库和 12 个弱链接库。其余两个弱链接库为 AudioCapture 和 RemoteProcessingBlock。插件和调音资源属于苹果固件，仅保存在本地固件目录。

用项目的宿主 fwprep 从同版 OS 镜像向已准备的固件根目录补充 IOHID 和音频资源。IOHIDLib 的执行代码在共享缓存中，设备姿态 FastPath 还需要同版插件目录下的 Info.plist 注册工厂。设置 `OS_IMAGE` 指向该镜像。其他机型需要核对实际调音目录。

```sh
root=local/firmware/root
for path in System/Library/Extensions/IOHIDFamily.kext/PlugIns/IOHIDLib.plugin \
    Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin \
    Library/Audio/Tunings/AID8008/AU Library/Audio/Tunings/Generic/AU \
    Library/Audio/Tunings/AID8008/VAD Library/Audio/Tunings/AID8008/HAL \
    Library/Audio/Tunings/Generic/VAD Library/Audio/Tunings/Generic/HAL
do
    build/host/fwprep extract "$OS_IMAGE" "$root/$path" "$path" || exit 1
done
```

`packageRuntimeAssets` 将上述目录按原路径打包。物理设备驱动 RuntimeAudio.driver 独立放在 `/System/Library/Audio/Plug-Ins/HAL`，注册启动用的 `Null_Device`、数字输出设备 `RuntimeAudio` 和内置麦克风 `DigitalMic`。两组插件使用各自的工厂接口，VirtualAudio 无需新增启动声明。

录音输入使用固件 AU 目录中的 FIR 和波束成形预设。麦克风状态发布依赖同版 OS 卷 `System/Library/PrivateFrameworks/` 下的 `SystemStatus.framework` 和 `SystemStatusServer.framework`，后者包含 `Support/systemstatusd`。分享扩展使用同版 OS 卷的 `usr/libexec/pkd`、`System/Library/PrivateFrameworks/PlugInKitDaemon.framework`、`System/Library/Frameworks/Social.framework/Info.plist` 和 `System/Library/ExtensionKit/ExtensionPoints`。通过上述 fwprep 命令按原路径提取。另从同版 Cryptex OS 卷提取 `System/Library/PrivateFrameworks/PlugInKitDaemon.framework/PlugInKitDaemon` 到固件根目录下的 `System/Cryptexes/OS/System/Library/PrivateFrameworks/PlugInKitDaemon.framework/PlugInKitDaemon`。该可执行文件独立于共享缓存，苹果许可及本地保存要求与 OS 卷相同。

## Android 返回手势

[PanelBackSwipe](../app/src/main/java/dev/iosruntime/ikernel/PanelBackSwipe.java) 与 NativePanelActivity 的触点映射、手势排除区和收尾补间适配自 [iDroid 6a6b761](https://github.com/starfire-lzd/iDroid/tree/6a6b761/app/src/dev/idroid/panel) 的 MainActivity.java、PanelView.java，使用 GPL-3.0-or-later。源码随工程构建，无需准备外部工作区。

## 设备端固件下载

[FirmwareArchive](../app/src/main/java/dev/iosruntime/ikernel/FirmwareArchive.java) 的远程 ZIP 目录读取适配自 [iDroid 591e8c9 的 FirmwareDownload](https://github.com/starfire-lzd/iDroid/blob/591e8c96e6943b48b01ecc1bf902623a213bb512/app/src/dev/idroid/panel/FirmwareDownload.java)，保留 GPL-3.0-or-later 声明。下载采用 Android 和 Java 标准网络、文件与解压接口，无新增 Java 运行库。fwprep 复用已有 Go 模块与 APFS 补丁，来源、版本和模块校验记录在 `tools/fwprep/go.mod`、`go.sum` 及 `aea/LICENSE`。
