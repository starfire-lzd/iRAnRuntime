# locationd XPC 协议审计

## 服务声明与监听

`/System/Library/xpc/launchd.plist` 中 `com.apple.locationd` 的 `MachServices` 声明（已确认）：

- `com.apple.locationd.registration`
- `com.apple.locationd.synchronous`
- `com.apple.locationd.simulation`
- `com.apple.locationd.spi`
- `com.apple.locationd.diagnostic`
- `com.apple.locationd.gathering`
- `com.apple.locationd.harvester`
- `com.apple.locationd.routine`
- `com.apple.locationd.smoother`
- `com.apple.locationd.eedhelper`
- `com.apple.locationauth.pairedsync`
- `com.apple.locationd.pairedsync`
- `com.apple.aps.eed`
- `com.apple.aps.locationd.coldstorage.cloudkit`
- `com.apple.aps.locationd.vo2max.cloudkit`
- `StatusKit.local.client-com.apple.locationd`
- `com.apple.usernotifications.delegate.com.apple.findmy`
- `com.apple.usernotifications.delegate.com.apple.locationd.LocationNotificationBundle`

`ProgramArguments` 为 `/usr/libexec/locationd`。另有 `PublishesEvents`：`com.apple.locationd.nomovement.stateupdate`、`com.apple.locationd.workout.workoutStateStopDetectionOrAutoPauseUpdate`。

普通应用只直接使用 `registration` 与 `synchronous`；其余服务用于模拟、诊断、采集、配对同步、通知扩展等。AndroidRuntime 当前只注册前两个，边界正确。

## 消息信封

`LocationSupport` 中出现的信封键（已确认字符串）：

- `kCLConnectionMessageNameKey`：消息名，字符串。
- `kCLConnectionMessageInfoKey`：消息体，NSData（keyed archive）。
- `kCLConnectionMessageIsReplyingKey`：是否为回复。
- 回复使用 `xpc_dictionary_create_reply` 并保留原消息名。

当前 `service.m` 的 `sendEvent` 与回复都使用这三个键和 `NSKeyedArchiver` 归档的 `NSDictionary`。原生客户端的 `CLConnection` 也使用同名键与归档消息体；这一点与现有实现一致。项目仅支持有限的消息名，遇到其他消息通常直接返回，不会伪造成功。

## registration 服务（异步订阅）

### 订阅与事件

| 消息名 | 方向 | 请求/响应结构 | 当前实现 | 说明 |
| --- | --- | --- | --- | --- |
| `LocationManager/kCLConnectionMessageRegistration` | 客户端→服务端 | 归档字典（客户端注册信息）；服务端随后发送授权状态 | 已实现：记录 pid、置 registered、回 `AuthorizationStatus` | 原生会带客户端身份与注册参数；项目忽略负载 |
| `kCLConnectionMessageAuthorizationStatus` | 服务端→客户端 | `kCLConnectionMessageStatusKey`、`kCLConnectionMessageCompensationKey`、`kCLConnectionMessageAuthorizedForWidgetUpdatesKey` | 已实现 | 只在值变化时发送；未带完整 `CLClientManagerAuthorizationContext` |
| `kCLConnectionMessageRequestAuthorization` | 客户端→服务端 | 请求使用期间/始终授权 | 已实现：转给 Android 授权请求 | 不区分 when-in-use/always 的原生语义，宿主只有统一授权 |
| `kCLConnectionMessageLocation` | 双向 | 请求含 `kCLConnectionMessageSubscribeKey`、`DistanceFilterKey`、`DesiredAccuracyKey`、`ActivityTypeKey` 等；响应含 `LocationCount`、`Locations`、可选 `LocationsPrivate`、`CoarseMetaData`、`Diagnostics` | 部分实现：只读取 subscribe/distance；响应发 `LocationCount`=1 与 156 字节 `Locations` | 未处理精度、活动类型、后台指示、批量、诊断等 |
| `kCLConnectionMessageHeading` | 双向 | 请求含 `SubscribeKey`、`HeadingFilterKey`、`HeadingInterfaceAngleKey`；响应含 `HeadingDataKey`（88 字节） | 已实现 | 未发送 `HeadingBodyUUIDKey`；未处理 `HeadingCalibration` 事件 |
| `kCLConnectionMessageHeadingCalibration` | 服务端→客户端 | 校准提示事件，触发条件待核 | 未实现 | 与常规航向更新、CoreMotion 校准数据查询分开验收 |
| `kCLConnectionMessageAllowsBackgroundLocationUpdates` | 客户端→服务端 | `AllowsBackgroundLocationUpdatesKey` | 已实现 | 记录客户端意愿，PID 1 校验后台模式后决定是否授予运行断言；未实现原生后台指示条与更细的后台策略 |
| `kCLConnectionMessageAllowsMapCorrection` | 客户端→服务端 | 布尔 | 未处理 | 只影响客户端地图匹配修正，当前不启用地图修正 |
| `kCLConnectionMessageLocationUnavailable` | 服务端→客户端 | 空字典或错误信息 | 未发送 | 定位不可用时原生会通知代理 |
| `kCLConnectionMessageError` / `kCLConnectionMessageErrorKey` | 服务端→客户端 | `NSError` | 未发送 | 缺少错误通知 |
| `kCLConnectionMessagePausesLocationUpdatesAutomatically` / `PauseAutoPauseKey` | 客户端→服务端 | 布尔 | 未处理 | 自动暂停未实现 |
| `kCLConnectionMessageShowsBackgroundLocationIndicator` / Key | 服务端/客户端 | 布尔 | 未处理 | 后台指示条未实现 |
| `kCLConnectionMessageDesiredAccuracyKey` / `ActivityType` / `ActivityTypeKey` | 客户端→服务端 | 数值/枚举 | 收到但忽略 | 无精度/活动类型策略 |
| `kCLConnectionMessageRegisterAsLocationClient` | 客户端→服务端 | 注册参数 | 未处理 | 对应 `CLLocationManager registerAsLocationClient` |
| `kCLConnectionMessageRequestTemporaryPrecise` | 客户端→服务端 | 临时精确定位请求 | 未处理 | 精确定位临时开关 |
| `kCLConnectionMessageFetchRecentLocationAtDate` / `DateKey` / `LocationKey` | 客户端→服务端 | 日期与位置 | 未处理 | 历史/最近位置查询（另有 synchronous 方法） |
| `kCLConnectionMessageFetchEstimatedLocationAtDate` | 客户端→服务端 | 日期 | 未处理 | 估算位置 |
| `kCLConnectionMessageHistoricalLocations` / StartDate/EndDate | 客户端→服务端 | 日期区间与结果 | 未处理 | 历史位置 |
| `kCLConnectionMessageSignificantLocationChange` | 双向 | 显著位置变化订阅 | 未处理 | `startMonitoringSignificantLocationChanges` 不可用 |
| `kCLConnectionMessageSignificantLocationVisit` / Key/State/TypeKey | 双向 | 访问地点订阅与事件 | 未处理 | `startMonitoringVisits` 不可用 |
| `kCLConnectionMessageVehicleHeading` / Key、`VehicleSpeed` / Key | 服务端→客户端 | 车辆航向/速度 | 未处理 | 对应车辆运动 API |
| `kCLConnectionMessageRegionMonitoring` 及 `RegionMonitoringError`、`RegionMonitoringSetupCompleted`、`RegionMonitoringNoLocationWatchdog`、`RegionState` | 双向 | 区域集合、状态、错误 | 未处理 | 地理围栏/区域监控不可用 |
| `kCLConnectionMessageBatch` / `BatchAllowedKey` / `BatchDistanceKey` / `BatchTimeoutKey` | 双向 | 批量定位 | 未处理 | 延迟/批量定位 |
| `kCLConnectionMessageCompassCalibrationData` | CoreMotion 同步查询 locationd | 成功字典键 `CMCompassCalibrationData`，缺数据回复 `kCLConnectionMessageError` 和 `CMErrorMessage=103` | 自定义扩展键 | 详见 05 |
| `kCLConnectionMessageRanging`、`BeaconRegionKey` 等 | 双向 | Beacon 测距 | 未处理 | 依赖蓝牙/Beacon 服务 |
| `kCLConnectionMessageDiagnostics` / `DiagnosticsKey` | 双向 | 诊断数据 | 未处理 | 客户端可订阅诊断字段 |
| `kCLConnectionMessageFusionInfoEnabled`、`GroundAltitudeEnabled`、`TrackRunInfoEnabled`、`MatchInfoEnabled` | 客户端→服务端 | 请求私有扩展 | 未处理 | 只影响 `LocationsPrivate` 等扩展 |

以上消息名中，`Location`、`Heading`、`Registration`、`SubscribeKey`、`CompassCalibrationData`、`AuthorizationStatus`、`Error`、`LocationUnavailable` 等均有 `CoreLocation` 或 `locationd` 中的字符串与代码引用支持。完整集合中部分键只在客户端代码出现，当前固件的服务端处理路径尚未逐个动态验证，标注为“高可信推断”或“待确认”。

### 位置事件的实际结构

`kCLConnectionMessageLocation` 的响应不是单个 156 字节对象，而是一个字典：

- `LocationCount`：NSNumber，条目数。
- `Locations`：NSData，长度为 `LocationCount × 156`，每条即一个 `CLClientLocation`。
- `LocationsPrivate`：可选 NSData，长度为 `LocationCount × 608`（`CLDaemonLocationPrivate`，按当前固件类型编码大小）。
- `CoarseMetaData`：可选，用于模糊定位扩展。
- `kCLConnectionMessageDiagnosticsKey`：可选诊断 NSNumber。

已确认 `_LocationEssentials` 中 `CLLocationUpdater` 的消息解析路径会取 `Locations`、`LocationCount`、`LocationsPrivate`、`CoarseMetaData`；`CoreLocation` 的 `CLLocationManager` 位置事件处理方法从事件数组取最后一个 `CLLocation` 的 `clientLocation` 得到 156 字节记录。当前 `service.m` 发送 `LocationCount` 与单条 `Locations`，字段名正确；不发送私有扩展，符合未请求私有能力的常见路径。

注意一个与布局无关但会影响解析的事实：原生客户端的 `CLLocationManager` 事件处理会先检查 `horizontalAccuracy`（记录偏移 0x14）是否小于 0，并对旧于已交付时间戳的记录做比较/丢弃逻辑。当前 `service.m` 直接转发记录，不检查这两个条件；若 fix 的 horizontalAccuracy 为 -1，原生客户端会将其视为无效定位。

### 客户端身份

- 原生 locationd 通过 XPC 连接、审计令牌以及注册消息中的 bundle ID/路径识别客户端；同一 bundle 的授权与后台状态由 `CLClientManagerAdapter` 判定。
- 当前 `service.m` 只保存 `xpc_connection_get_pid`（用于 RunningBoard 断言），不解析 bundle ID，也不按 bundle 区分授权。所有 IPA 共用宿主 Android 定位权限。这是当前架构的已知简化，需在 06、07 中记为差异。

## synchronous 服务（NSXPC）

服务端在 `CLInternalService`（locationd）暴露以下方法（由字符串与类方法确认）：

| Selector | 参数 | 响应 | 当前实现 |
| --- | --- | --- | --- |
| `getLocationServicesEnabledWithReplyBlock:` | reply(NSError*, int) | 系统定位开关 | 已实现 |
| `getAuthorizationStatusForBundleID:orBundlePath:replyBlock:` | bundleID、bundlePath、reply(NSError*, int) | 授权状态枚举 | 已实现，忽略 bundle 参数 |
| `getLocationForBundleID:orBundlePath:dynamicAccuracyReductionEnabled:allowsAlteredAccessoryLocations:replyBlock:` | bundleID、bundlePath、两个 BOOL、reply(NSError*, NSData*) | 156 字节 `CLClientLocation` | 已实现，返回最近两分钟内的一帧；两个 BOOL 未影响结果 |
| `setLocationServicesEnabled:replyBlock:` | BOOL、reply | 设置系统定位开关 | 未实现 |
| `setAuthorizationStatus:withCorrectiveCompensation:forBundleID:orBundlePath:replyBlock:` | 状态、补偿、bundle 信息、reply | 设置授权（内部/测试接口） | 未实现 |
| `getGroundAltitudeForBundleID:orBundlePath:replyBlock:` | bundle、reply | 地面高度 | 未实现 |
| `timeZoneForLocation:replyBlock:` | 含 156 字节记录的位置参数、reply | 位置所在时区 | 未实现 |
| `getPrecisionPermissionForBundleID:orBundlePath:replyBlock:` | bundle、reply | 精确定位权限 | 未实现 |
| `getIncidentalUseModeForBundleID:orBundlePath:replyBlock:` | bundle、reply | 临时使用模式 | 未实现 |
| `registerCircularInterestZone...`、`checkAndExerciseAuthorizationForBundleID:...` | 兴趣区域/授权检查 | 区域与授权状态 | 未实现 |
| `getClientManagerInternalStateWithReplyBlock:`、`getAppsUsingLocationWithReplyBlock:` | reply | 内部状态、使用中应用 | 未实现 |

`synchronous.m` 声明的协议方法名、参数顺序、块签名与原生一致，且 `synchronous-check.m` 用 `method_getTypeEncoding` 锁定类型。缺口是服务端方法覆盖不完整、忽略 bundle 身份、没有错误返回。

## 其他服务与命名空间消息

locationd 字符串中还存在以下命名空间消息（不是 CoreLocation 公开客户端的常规路径）：

- `LocationManager/kCLConnectionMessageRegistration`
- `Monitor/kCLConnectionMessageMonitorAdd`、`MonitorRemove`、`MonitorUpdateEvent`
- `DeviceImpact/...`、`DistributedSensing/...`、`GNSSMotion/...`、`Health/...`、`IMUCal/...`、`MotionActivityLite/...`、`PedestrianFence/...`、`SpringTracking/...`、`WaterSubmersion/...`

这些服务面向系统组件（如 CoreMotion、健康、可穿戴），不应由 LocationService 实现。若未来真实应用需要它们，应优先复用对应原生系统服务或单独建服务，而不是扩大定位服务。

## 与当前实现的协议结论

1. **已对齐**：服务名 `registration`/`synchronous`；信封键与归档方式；`LocationCount`/`Locations`；156 字节 `clientLocation`；`HeadingDataKey` 88 字节；`SubscriptionKey`/`DistanceFilterKey`/`HeadingFilterKey`/`HeadingInterfaceAngleKey`；三个同步查询方法签名。
2. **授权与扩展键**：当前授权由宿主统一提供，尚无逐应用授权上下文。按实际消费者核对 `LocationsPrivate`、`CoarseMetaData`、诊断与批量记录的发送条件。
3. **待核对的行为**：错误与不可用通知、注册及重连恢复、定位有效性、后台授权撤销和指示。罗盘校准数据的封装与消息方向见[航向与校准](05-heading-motion.md)。
4. **暂时无需实现**：区域监控、Beacon、访问地点、历史/批量定位、车辆航向、GNSS 查询、模拟服务等；这些需要额外系统服务或用户场景，当前没有消费者。
