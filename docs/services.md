# 系统服务与依赖入口

本页按职责定位实现。固件服务名、Mach 服务和启动条件以同版固件的 launchd 声明及项目对它的选择为准。表中顺序不代表所有服务都要在启动时拉起。

| 组件 | 运行位置与职责 | 依赖或调用关系 |
| --- | --- | --- |
| RuntimeAssets、AmapRuntimeService | Android Debug，释放资源、管理工作区 | [Android 实现](../app/src/debug/java/dev/iosruntime/ikernel/) 读取资源清单并启动 GPU 与 ikernel |
| [RuntimeManager](../guest/runtime-manager/main.c) | Guest 自研，创建进程并管理服务 | 注册 Bootstrap 服务，处理按需启动和退出 |
| [RuntimeInstaller](../guest/runtime-manager/register-applications.m) | Guest 自研，导入应用记录 | 读取随包目录，通过原生 LaunchServices 注册 |
| lsd、installd、containermanagerd | Guest 原生，应用查询、安装与容器管理 | 使用固件服务声明、安装记录和容器元数据 |
| iconservicesagent | Guest 原生，生成和缓存图标 | 依赖应用目录、图标资源和服务用户目录 |
| [RuntimeBoard](../guest/runtime-board/main.m) | Guest 自研，进程句柄、断言和状态 | 接受 RunningBoardServices 的 XPC 请求，与 RuntimeManager 核对进程 |
| [RuntimeSceneHost](../guest/runtime-scene-host/main.m) | Guest 自研，工作区与图层协调 | 使用 FrontBoard 原生接口、进程身份及显示配置 |
| backboardd | Guest 原生，显示和输入 | 通过 IOKit、HID 和图形桥接访问宿主设备 |
| configd、wifid | Guest 原生，网络配置与无线状态 | [网络设备与路径](network.md) |
| carkitd、airplayd、audiomxd | Guest 原生，车载连接、投屏和音频会话 | [车载专项说明](carplay-runtime.md)，依赖实际连接和媒体通道 |

## 如何追踪一个组件

1. 在 [Gradle 构建配置](../app/build.gradle) 查找组件的编译任务或固件输入，核对 [APK 资源打包](../scripts/package-runtime-assets.py) 中的目标路径。
2. 在现有[启动器生成代码](../scripts/generate-amap-launcher.py) 中核对服务标签、启动参数、运行用户和注册的 Mach 名称。组件实现及独立探针见[客体组件](guest.md)。
3. 在 RuntimeManager 的服务启动和退出路径核对实际提供者。区分资源未打包、服务未注册、进程退出和客户端未连接。

## 治理目标

运行依赖由正式 Runtime 读取和管理。构建工具负责把声明与资源装入 APK。测试按需请求同一能力，不另存一套启动顺序。新增服务应能从本页找到提供方、消费方、启动条件和资源来源。
