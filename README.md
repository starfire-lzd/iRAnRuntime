# AndroidRuntime

AndroidRuntime 通过 ikernel 在 Android 设备上运行原生 iOS 客体程序。项目包含一个 Gradle 模块 `:app`，Android 包名为 `dev.androidruntime.ikernel`。当前 Debug 测试首页提供高德地图和无线车载桌面两个工作区。

## 构建和安装

在 macOS 上使用 JDK 17、Android SDK 35、NDK `30.0.16248370`、Xcode iPhoneOS SDK、Python 3、Go 和 Rust。Android SDK 由 `local.properties` 的 `sdk.dir` 或 `ANDROID_HOME` 指定。按[依赖说明](docs/dependencies.md)准备[本地输入](local/README.md)。当前打包需要固件、GPU 组件、高德测试 IPA 和无线桌面资源。

```sh
./gradlew :app:assembleDebug
```

将 `app/build/outputs/apk/debug/app-debug.apk` 安装到 arm64 Android 设备，从桌面打开 **AndroidRuntime**。也可在只连接一台设备时直接运行 `./gradlew :app:installDebug`。

- **高德地图** 以手机主屏启动高德。首次使用时在手机上完成协议和定位授权。
- **无线桌面** 启动外接显示工作区。手机与接收端连接同一 Wi-Fi，开启蓝牙，授予附近设备和定位权限。如果系统未提供本机蓝牙地址，首次启动时按提示填写手机系统设置中的蓝牙地址。停止运行后可在首页修改。在接收端启动接收，在手机上确认连接。
- **返回测试首页** 后可重新进入当前工作区。切换工作区前点 **停止运行**。

首次启动会在应用私有目录释放固件和应用。两个工作区共用高德数据，覆盖安装保留数据。日常测试无需向设备推送目录、指定端口或启动电脑端部署脚本。详见[运行环境](docs/amap-desktop.md)。

## 功能范围

当前工作区使用构建时准备的应用。正式首页迁入主源集、从文件管理器打开 IPA 和安装任意受支持应用的进度见[实施路线图](docs/runtime-roadmap.md)。主屏地图、无线桌面与车载地图分别验收，设备实测见[测试记录](docs/testing.md#历史设备记录)。

## 文档导航

| 需要了解 | 文档 |
| --- | --- |
| 开发规则和优先级 | [开发规范](AGENTS.md) · [实施路线图](docs/runtime-roadmap.md) |
| 构建和准备本地输入 | [Gradle 构建](docs/build.md) · [依赖清单](docs/dependencies.md) · [固件范围](docs/apple-firmware.md) |
| 系统如何运行 | [整体架构](docs/architecture.md) · [服务目录](docs/services.md) · [客体组件](docs/guest.md) |
| APK 与应用管理 | [测试 APK](docs/amap-desktop.md) · [正式首页设计](docs/android-app.md) · [IPA 安装与目录](docs/application.md) |
| 进程及设备接口 | [运行服务](docs/runtime.md) · [显示与场景](docs/display.md) · [网络](docs/network.md) |
| 诊断和真机验证 | [测试与脚本索引](docs/testing.md) · [CarPlay 专项](docs/carplay-runtime.md) |

## 来源与归档

代码选择性迁自原 `idroid` 提交 `6a6b761` 和 `iOSRuntime` 提交 `35b0f0f`。两个旧仓库在原位置保留归档，新项目独立维护单一 Git 历史。旧版独立高德应用、CarPlay 和完整系统启动流程留在旧仓库。多进程高德所需 GPU host、兼容组件和上游补丁位于 `tools/gpu/`。

本仓库保存自研源码及其原有许可声明，不保存苹果固件、官方库、共享缓存、密钥或解包产物。这些本地输入放在 `local/` 下，具体约定见 [local/README.md](local/README.md)。
