# MotionService 运动传感器子服务

原生 CoreMotion 的接口按固件的实际服务端归属实现。运动采样由 IOHID 分发。罗盘校准查询通过 `com.apple.locationd.registration` 交给 [LocationService](../location/README.md)。`dev.iosruntime.motion` 是 RuntimeServices 内部的启停标识，不分配 Mach 端口。

- [service.c](service.c) 以运动订阅方身份连接 hl-panel，接收加速度、角速度、磁场、设备姿态和气压的采样间隔。订阅者通过 PanelControl 选择运动通道。重连时接收当前各传感器的订阅状态。
- [source.m](source.m) 通过 hl-location 向 AndroidLocationBridge 汇总运动采样需求，断连后重新订阅。Android 按可见状态和硬件能力采样。kind 5 的第 24 项按低四位标记加速度、角速度、磁场和设备姿态是否已有真实样本。每次重新注册传感器均清空标记，四元数、角速度和线性加速度准备完成后才发送姿态。
- PanelMotionVector 传递以 g 表示的加速度、以 rad/s 表示的角速度和磁场。PanelDeviceMotion 传递四元数、角速度和用户加速度。ikernel 负责 IOHID 报告格式和陀螺仪单位转换。
- 停止时先断开面板订阅并等待线程退出，再停止硬件数据源。位置和罗盘订阅由各自的连接持有。

## 气压与相对高度

正式入口和调试入口都用 Android SensorManager 查询 TYPE_PRESSURE。存在传感器时向 ikernel 传入 `--barometer`，由 IOKit 注册传感器页 0x20、用途 0x31 的大气压服务。硬件存在性独立于身体活动授权。

24B156 的原生 CMAltimeter 初始化时检查 CoreMotion 机型能力掩码的第 4 位，结果缓存在进程中。无气压计时，[ikernel 加载器](../../../app/src/main/cpp/kernel/loader.cpp)在首次映射共享缓存时核对固件版本、CoreMotion 可执行段和[五处能力常量](../../../app/src/main/cpp/kernel/motion_capabilities.h)，在私有映射中只清除 0x10。其余位、机型身份和原生调用路径保持不变。有气压计时保留固件原值。fork 后的 exec 复用只读映射时保留该页，完整重映射时按同一启动参数重新处理。

原生 CMAltimeter 订阅后，IOHID 写入 ReportInterval。MotionService 通过同一面板通道的 6 号传感器接收间隔，通过 hl-location 动作 12、13 启停气压。Android 前台且已授权时采样，kind 6 携带 hPa 和自开机起的秒数。MotionService 按请求间隔过滤并将 hPa 除以 10，经 PanelMotionVector 的 x 字段发送 kPa。ikernel 按 IOHID 类型 31 写入 16.16 定点气压和序号，原生 CoreMotion 负责滤波、相对高度计算与重订阅基准。

## 设备姿态快速读取

设备树的 IOCFPlugInTypes 指向同版固件 IOHIDLib.plugin。ikernel 为设备姿态节点发布与映射容量一致的 QueueSize。原生插件打开类型 2 的连接并映射内存，复制时按长度和 IOHID 事件读取最近 250 毫秒内的姿态。过期时长度为零，取消映射或关闭连接时释放。普通事件队列继续交付订阅回调。

## 身体活动权限

安装器按主应用的 NSMotionUsageDescription 请求 Android 身体活动权限。AndroidLocationBridge 在连接建立和前台状态改变时发送 motionAuthorized。断连或者停止时清除授权状态。[运行时权限服务](../permissions/service.m) 在 com.apple.tccd 接收原生 TCCAccessRequest，按 XPC 对端可执行文件定位用途声明。只有用途声明有效且宿主已授权时才允许 kTCCServiceMotion。授权在 Android 设置中调整，原生运动接口查询时不重复弹窗。普通四类实时传感器订阅独立于身体活动权限。

## 验证

在已授权且正式工作区已停止的设备上使用 Debug APK。

```sh
adb -s DEVICE shell am start -n dev.androidruntime.ikernel/dev.iosruntime.ikernel.HostActivity --es probe native-motion
adb -s DEVICE shell run-as dev.androidruntime.ikernel grep NATIVE_MOTION files/runtime/debug-host/ikernel.log
```

原生客户端检查加速度、陀螺仪、磁场和设备姿态两轮订阅的回调、时间戳和停止后的静默。每轮订阅期间用独立 IOHID 客户端匹配设备姿态服务，直接读取 FastPath 样本并关闭。核对两次 `fastpath services=1 sample=1`、映射释放和 `summary=PASS`。权限预检与申请应返回一致的授权结果。

气压探针对比 Android 硬件能力、IOHID 服务和原生 API 的可用性。设备具备气压计且已获身体活动授权时，执行两轮独立订阅，每轮至少三次回调。检查气压、相对高度、首样本基准、时间戳递增和停止后的静默。

## 已知限制

无气压计时仅适配 24B156。镜像、范围或任一常量不符时保留全部原值，日志出现 `CoreMotion: pressure capability unchanged`。K70 待复测 `barometer=0 hid=0 native=0`，有气压计设备待复测三项均为 1。
