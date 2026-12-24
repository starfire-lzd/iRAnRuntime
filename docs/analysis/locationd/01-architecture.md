# locationd 与 CoreLocation 原生架构

## 证据基础

- 固件：iPhone14,7，iOS 27.2.1（24B156）。
- 原始二进制：
  - `/usr/libexec/locationd`（40,271,920 字节，arm64e；提取副本 `build/locationd-analysis/firmware/locationd`）。
  - dyld shared cache 中的 `CoreLocation`（基址 `0x1a7b82000`）、`_LocationEssentials`、`LocationSupport`、`CoreMotion`、`MapKit`、`LocationAuthorizationFramework`、`LocationAuthorizationXPC`、`LocationAccessStore` 等镜像。
  - `/System/Library/xpc/launchd.plist` 中 `com.apple.locationd` 条目。
- 证据以 Objective-C 元数据、字符串、反汇编中的字段偏移与调用关系为准。本文把直接静态证据标为“已确认”，多源间接证据标为“高可信推断”。

## 参与组件与职责

| 组件 | 位置 | 职责 | 证据 |
| --- | --- | --- | --- |
| `CoreLocation.framework` | 共享缓存 | 公开 API 实现：`CLLocationManager`、`CLHeading`、连接 locationd、事件分发、应用侧过滤 | 类表与事件方法，见 02、03、05 |
| `_LocationEssentials.framework` | 共享缓存 | `CLLocation`、`CLLocationInternal`、`CLLocationSourceInformation` 的内存对象与 156 字节 `clientLocation` 记录 | `CLLocation -clientLocation` 0x1b2047554；`CLLocationInternal` 类型编码 |
| `LocationSupport` | 共享缓存 | `CLConnection` 客户端/服务端消息层、XPC 信封、归档与分发（源码路径字符串指向 CoreMotionFramework/Shared/IPC/CLConnection*.mm） | 信封键 `kCLConnectionMessageNameKey/InfoKey/IsReplyingKey` 在该镜像 |
| `locationd` | `/usr/libexec/locationd` | 原生守护进程：采集、融合、过滤、授权状态缓存、向客户端发定位/航向/区域等事件，并提供同步查询 | launchd.plist；类表与 provider/controller 方法 |
| `CoreMotion` | 共享缓存 | 运动采样、查询并消费设备罗盘标定数据 | `0x1a85cf8a0` 同步请求，见[航向与校准](05-heading-motion.md) |
| `MapKit` | 共享缓存 | 中国地图的 GCJ-02 偏移与显示层处理 | `gcj02`、`Not shifted`/`Shifted` 字符串 |
| `LocationAuthorizationFramework/XPC/AccessStore` | 共享缓存 | 授权状态存储、跨进程查询与缓存 | 独立镜像与类表 |
| TCC / RunningBoard / SpringBoard / FrontBoard | 系统组件 | 授权判定、前后台状态、运行断言与应用生命周期 | locationd 与 CoreLocation 中的适配层与消息；未在 locationd 内实现这些系统服务本身 |

## 原生调用链

```
普通 IPA
  → CoreLocation.framework（CLLocationManager / CLHeading / CLLocation）
  → LocationSupport CLConnection（XPC 信封 + keyed archive）
  → com.apple.locationd.registration（异步事件与订阅）
  → com.apple.locationd.synchronous（同步查询，NSXPC）
  → locationd
      ├─ CLClientManagerAdapter / CLClientAuthorizationCache / CLApplicationLifecycleManagerAdapter
      ├─ GNSS、Wi-Fi、蜂窝、网络、流式、外部配件、模拟、管线 provider 适配器
      ├─ CLLocationController（输入缓冲/输出缓冲/过滤/缓存/地图匹配）
      └─ CLLocationProviderAdapter（通知分发、syncgetLocation）
  → 回到 CoreLocation.framework
      ├─ CLLocationManager 事件处理（过滤、CLLocation 构造、delegate 回调）
      └─ CLLocationInternalClient 封装 synchronous 服务
```

已确认的支撑点：

- `CLLocationProviderAdapter` 有 `updateNotification:withRegistrationInfo:forClient:`、`register:forNotification:distanceFilter:`、`syncgetLocation:`、`syncgetLocationPrivate:`、`fetchLocationWithReply:` 等方法；它是 locationd 面向客户端的通知与同步查询出口。
- `CLLocationControllerAdapter` 提供 `fetchLocationAtDate:withReply:`、`fetchLocationAtMachContinuousTime:withReply:`、`fetchLocationsInLastSeconds:withReply:`、`fetchRecentLocationsWithOptions:withReply:`。最近的定位由 controller 的缓冲/缓存提供，不是每个应用单独触发一次硬件采样。
- `CLClientManagerAdapter` 管理注册、授权、使用中断言、后台指示、`markReceivingLocationInformation:`、精度降低等，属于 locationd 内部策略层。
- `CLLocationInternalClient` 的同步 API（如 `getLocationForBundleID:orBundlePath:dynamicAccuracyReductionEnabled:allowsAlteredAccessoryLocations:location:`）通过 `com.apple.locationd.synchronous` 调用；异步订阅通过 `com.apple.locationd.registration`。

## 定位数据生产端

locationd 中可确认的 provider/适配器：

| 类别 | 类 | 说明 |
| --- | --- | --- |
| GNSS/GPS | `CLGnssProviderAdapter`、`CLRavenControllerAdapter`、`CLCoreGPSShim` | GNSS 原始与融合数据；具备控制面状态、电离层、气压高度、节律客户端等接口 |
| Wi-Fi | `CLWifiLocationProviderAdapter`、`CLWifiServiceAdapter`、`CLWMWifiScans` | Wi-Fi 扫描与位置查询 |
| 蜂窝/网络 | `CLUnifiedCellLocationProviderAdapter`、`CLNetworkLocationProviderAdapter`、`CLCellTilesManagerAdapter` | 蜂窝小区、网络定位、缓存查询 |
| 流式/外部设备 | `CLStreamedLocationProviderAdapter`、`CLAccessoryLocationProviderAdapter`、`CLHarvestAccessoryLocationProviderAdapter` | 通过 XPC/配件提供的定位；`CLStreamedLocationInternal` 可携带可选原始坐标 |
| 模拟 | `CLSimulatedLocationProviderAdapter`、`CLSimulationControllerAdapter` | 模拟定位；与 `fromSimulationController` 标志对应 |
| 管线/融合 | `CLPipelineLocationProviderAdapter`、`CLFilteredLocationControllerAdapter`、`CLCachedLocationControllerAdapter`、`CLCorrectiveCompensatedLocationProviderAdapter` | 融合、过滤、缓存与校正 |
| 高度/气压 | `CLBarometricAltimeterAdapter`、`CLBarometerCalibration*` | 气压计高度校准；属于高度辅助，不直接替代水平定位 |
| 航向/地磁 | `CLGeomagneticModelProviderLocationdAdapter`、`CLSensorCalibrationControllerAdapter`、`CLWMCompassCalibration` | 地磁模型与罗盘校准消费/转发 |
| 信号环境/视觉 | `CLSignalEnvironmentProviderAdapter`、`CLVisionControllerAdapter` | 信号环境分类与视觉辅助 |

生产链的已确认结构是：多个 provider adapter 写入 `CLLocationController` 的输入缓冲，controller 产生 `CLDaemonLocation`；`CLLocationProviderAdapter` 再按注册信息与过滤条件发送事件。`CLDaemonLocation` 的类型编码与 `CLLocationInternal.fLocation` 的 156 字节布局完全一致（见 02）。

辅助数据（如 `CLDaemonLocationPrivate`、GNSS 卫星/测量/时钟、气压高度）存在于 locationd 内部或扩展消息中。它们不必然进入 156 字节记录；例如 `LocationsPrivate` 是独立的按条数组，只有请求了对应能力才发送。当前 AndroidRuntime 的 156 字节记录不含这些私有结构，属于有意的边界，而不是遗漏。

## 与 AndroidRuntime 的结构对应

```
Android LocationManager / SensorManager
  → AndroidLocationBridge（app/src/main/java/dev/iosruntime/ikernel/AndroidLocationBridge.java）
  → UDS /private/var/tmp/hl-location（JSON 行）
  → LocationService/source.m（订阅与连接管理）
  → LocationService/service.m（com.apple.locationd.registration）
  → LocationService/synchronous.m（com.apple.locationd.synchronous）
  → 原生 CoreLocation.framework
```

| 原生组件 | AndroidRuntime 对应 | 结论 |
| --- | --- | --- |
| locationd 守护进程 | LocationService（RuntimeServices 子服务） | 以自研协议替代 daemon 对外接口；保留 CoreLocation.framework |
| locationd 的位置生产与融合 | AndroidLocationBridge + Android LocationManager | 仅把 Android 已给出的 `Location` 转为 fix 数组，未复刻融合，属于合理取舍 |
| locationd 的注册、授权与生命周期 | LocationService 与 RuntimeManager | 按连接登记定位需求，PID 1 校验应用后台模式并管理定位断言。宿主采集受面板前后台状态约束 |
| locationd 的同步查询 | synchronous.m | 原生协议方法名可对齐，仅实现 3 个方法 |
| CoreMotion 运动服务 | MotionService（独立） | 与 LocationService 分离正确 |
| TCC/SpringBoard 等系统策略 | 宿主 Android 权限与 RuntimeBoard 场景 | 不能放进 LocationService 的业务代码 |

## 边界结论

1. **保留 CoreLocation.framework**：客户端消息封装、156 字节记录解析、事件过滤、CLLocation 对象构造和公开 API 语义由苹果框架负责，LocationService 只应模拟 locationd 的服务端行为。
2. **LocationService 不应承担 CoreMotion 传感器采集**：加速度计、陀螺仪、磁力计、姿态和罗盘校准数据的生产属于 MotionService/CoreMotion 边界；LocationService 只处理定位、航向订阅与 `com.apple.locationd.registration` 上的必要兼容消息。
3. **后台运行资格由 RuntimeManager 管理**。`board/execution.c` 通过 `bootstrap_port` 向 PID 1 发送 `RB_QUERY` 和 `RB_LOCATION`。PID 1 校验代次和 `UIBackgroundModes`。AndroidLocationBridge 单独决定是否继续采集。
4. **LocationsPrivate、CoarseMetaData、GNSS 原始观测不是当前 156 字节交付的必要条件**：它们只在客户端订阅了对应能力或使用高级 API 时需要。当前不应为增加数据量而转发没有消费者的 GNSS 卫星/测量/时钟数组。
5. **地图坐标纠偏不属于 CoreLocation 的通用职责**：MapKit 负责中国地图显示偏移；locationd 仅在配件、地图匹配、出行片段等特定路径处理中国偏移。LocationService 不应引入 GCJ-02 转换。
