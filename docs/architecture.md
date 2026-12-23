# AndroidRuntime 架构与职责

```text
原生应用       高德地图、CarPlay 车载桌面、其他 iOS 应用
    │
进程内原生库   UIKit 界面、LaunchServices 应用查询、Metal 图形渲染
               RunningBoardServices 进程管理、FrontBoardServices 场景管理
    │
跨进程通信     XPC 服务调用、Mach IPC 消息与端口、Bootstrap 服务发现
    │
    ├── 自研服务   RuntimeInstaller 安装注册、RuntimeManager 进程启动
    │             RuntimeBoard 生命周期、RuntimeSceneHost 窗口与场景协调
    │
    └── 原生服务   lsd 应用查询、iconservicesagent 图标、backboardd 输入
                  wifid 无线网络、carkitd 车载连接、airplayd 投屏会话
    │
ikernel        Darwin 系统调用、Mach 内核接口、IOKit 设备、IOSurface 图像共享
    │
Android Host   显示、触控、GPU、视频编解码、音频、网络、蓝牙和定位
```

延续已经可运行的自研服务。新增的状态查询、配置读写和简单通知优先自研。涉及复杂协议、多进程协作或专有数据库的新增服务优先复用原生进程。应用进程内优先加载同一固件的原生框架和依赖库。

Android Host 提供实际硬件能力与运行状态。外接设备的能力取自当前连接协商结果。Guest 根据这些信息发布设备、分发事件和创建场景。应用目录、数据容器和显示设备管理是职责划分，可由现有组件承担，无需各自启动守护进程。

## 代码边界

| 位置 | 职责 |
| --- | --- |
| [app](../app/) | Android 用户入口、工作区控制和硬件桥接 |
| [ikernel](../app/src/main/cpp/kernel/) | 加载客体进程，提供系统调用和设备接口 |
| [guest](../guest/) | 自研客体组件，详见[组件实现](guest.md)与[系统服务](services.md) |
| [tools](../tools/) | 固件、IPA、GPU 构建工具 |
| [scripts](../scripts/) 与 [tests](../tests/) | [构建辅助](build.md)与[专项验证](testing.md) |

## 数据与控制关系

[APK 首页](android-app.md)从[应用目录](application.md)取得应用标识，向[运行服务](runtime.md)请求启动。进程由 RuntimeManager 创建，生命周期由 RuntimeBoard 协调。[显示与场景](display.md)按工作区组织窗口，图层经宿主 GPU 与显示桥输出。网络请求经[网络设备和路径](network.md)接入宿主网络。

系统资源由 Gradle 构建并随包提供。设备运行时产生的用户数据独立保存。实施顺序与验收边界见[路线图](runtime-roadmap.md)。
