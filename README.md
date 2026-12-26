# iRAnRuntime

iRAnRuntime 通过 ikernel 在 Android 设备上运行原生 iOS 客体程序。项目包含一个 Gradle 模块 `:app`，Android 包名为 `dev.androidruntime.ikernel`。Debug 和 Release 共用的首页提供已安装应用和无线车载桌面入口。本项目参考iDroid的部分实现完成，感谢大佬的牛逼想法

## 构建和安装

在 macOS 上使用 JDK 17、Android SDK 35、NDK `30.0.16248370`、Xcode iPhoneOS SDK、Python 3、Go 和 Rust。Android SDK 由 `local.properties` 的 `sdk.dir` 或 `ANDROID_HOME` 指定。按[依赖说明](docs/dependencies.md)准备工具链和 GPU 输入。标准 APK 不包含苹果固件、系统框架或共享缓存，构建时不需要准备这些资源。用户应用通过设备内安装入口导入。

```sh
./gradlew :app:assembleDebug
```

将 `app/build/outputs/apk/debug/app-debug.apk` 安装到 arm64 Android 设备，从桌面打开 **iRAnRuntime**。也可在只连接一台设备时直接运行 `./gradlew :app:installDebug`。

首次启动工作区前，阅读 Apple 软件许可提示及其中的协议链接，确认后从 Apple 官方服务器下载所需的 iPhone14,7 / 24B156 固件组件，准备共享缓存、系统服务和设备环境。下载约 11 GB，建议连接 Wi-Fi 并至少预留 25 GiB 空闲空间；下载中断后再次启动可继续。取消协议弹窗不会开始下载。

- **安装 IPA** 从系统文件选择器导入未加密的 iOS arm64 应用，也可在文件管理器中选择用 AndroidRuntime 打开。核对名称与版本后确认安装。升级保留应用数据，卸载会删除该应用及数据。管理应用前先停止运行。
- **已安装应用** 按应用标识启动手机工作区。在同一工作区可切换应用，多个应用运行时可单独结束其中一个。
- **无线 CarPlay** 启动外接显示工作区。手机与接收端连接同一 Wi-Fi，开启蓝牙，授予附近设备和定位权限。如果系统未提供本机蓝牙地址，首次启动时按提示填写手机系统设置中的蓝牙地址。停止运行后可在首页修改。在接收端启动接收，在手机上确认连接。
- **返回首页** 后可重新进入当前工作区。切换工作区前点 **停止运行**。

固件和系统资源保存在应用私有目录。APK 不预装用户应用，手机与无线工作区共用应用目录和数据，覆盖安装保留数据。日常测试无需向设备推送目录、指定端口或启动电脑端部署脚本。详见[运行环境](docs/workspace.md)。推送 `main` 后由 [GitHub Actions](.github/workflows/build-apk.yml) 自动构建 APK，在本次运行的 Artifacts 中下载。

## 功能范围

用户应用从首页按应用标识启动，同一时间运行一个工作区。手机工作区可以返回首页切换应用，多个应用运行时可单独结束其中一个。应用登记与已知限制见[应用管理](docs/application.md)。主屏地图、无线桌面与车载地图分别验收，设备实测见[测试记录](docs/testing.md#历史设备记录)。

## 文档导航

| 需要了解 | 文档 |
| --- | --- |
| 开发规则和优先级 | [开发规范](AGENTS.md) · [实施路线图](docs/runtime-roadmap.md) |
| 构建和准备本地输入 | [Gradle 构建](docs/build.md) · [依赖清单](docs/dependencies.md) · [固件范围](docs/apple-firmware.md) |
| 系统如何运行 | [整体架构](docs/architecture.md) · [服务目录](docs/services.md) · [客体组件](docs/guest.md) |
| 定位与航向 | [CoreLocation 原生协议分析](docs/analysis/locationd/README.md) · [模拟器对照](docs/analysis/locationd/09-simulator.md) · [设备验证](docs/testing.md#原生-corelocation-设备验证) |
| APK 与应用管理 | [工作区运行环境](docs/workspace.md) · [正式首页设计](docs/android-app.md) · [IPA 安装与目录](docs/application.md) |
| 进程及设备接口 | [运行服务](docs/runtime.md) · [显示与场景](docs/display.md) · [网络](docs/network.md) |
| 诊断和真机验证 | [测试与脚本索引](docs/testing.md) · [CarPlay 专项](docs/carplay-runtime.md) |

## 来源与归档

代码选择性迁自原 `idroid` 提交 `6a6b761` 和 `iOSRuntime` 提交 `35b0f0f`。两个旧仓库在原位置保留归档，新项目独立维护单一 Git 历史。旧版独立高德应用、CarPlay 和完整系统启动流程留在旧仓库。GPU host、兼容组件和上游补丁位于 `tools/gpu/`。

本仓库保存自研源码及其原有许可声明，不保存苹果固件、官方库、共享缓存、密钥或解包产物。这些本地输入放在 `local/` 下，具体约定见 [local/README.md](local/README.md)。

## Apple 软件许可与商标

iRAnRuntime 是独立项目，与 Apple 或 Google 没有隶属关系，也未获得其认可。iOS、iPhone 是 Apple Inc. 的商标，Android 是 Google LLC 的商标。

标准 APK 不包含 Apple 固件。运行所需的 Apple 软件由应用在用户确认后从 Apple 服务器直接下载到用户设备，仍受适用的 [Apple 软件许可协议](https://www.apple.com/legal/sla/) 约束。下载、安装或使用前，应阅读相应版本的协议并遵守其设备、用途及其他限制；本项目的开源许可不授予 Apple 软件的使用或分发权利。
