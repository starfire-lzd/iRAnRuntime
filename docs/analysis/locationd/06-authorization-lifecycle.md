# 定位授权、后台执行与生命周期

## 证据基础

- 固件：iPhone14,7，iOS 27.2.1（24B156）。
- 镜像：`/usr/libexec/locationd`、`LocationSupport.framework`、`LocationAuthorizationFramework.framework`、`CoreLocation.framework`。
- locationd 链接 RunningBoardServices（弱链接）、LocationAuthorizationFramework、SpringBoardServices（弱链接）、FrontBoardServices（弱链接）、TCC.framework、IOKit、CoreMotion。
- 当前项目源码：`guest/runtime-services/location/service.m`、`guest/runtime-services/location/synchronous.m`、`guest/runtime-services/location/source.m`、`guest/runtime-services/board/execution.c`、`guest/runtime-services/permissions/service.m`、`guest/runtime-manager/running-board.c`、`app/src/main/java/dev/iosruntime/ikernel/AndroidLocationBridge.java`。

## 结论摘要

1. 原生授权不是单一状态位：`CLClientManagerAuthorizationContext` 同时保存使用级别（InUseLevel）、注册结果（registrationResult）、瞬态注册结果、服务掩码、诊断掩码和 Widget 授权标志。公开的 `CLAuthorizationStatus` 是由这些状态计算出的结果。
2. 客户端身份由连接携带的审计信息/进程身份与 Bundle 标识确定。locationd 对非预期客户端返回 `Client %@ did not pass entitlement/tcc checks.`，并读取进程路径、Bundle 标识和 entitlements。
3. 授权提示由 locationd 发起（`#AuthPrompt` 路径），通过 CoreLocationAgent/SpringBoard 展示；系统锁屏或已有提示在进行时会延迟/拒绝新提示。授权提示与简单返回一个状态码不是同一接口。
4. 后台执行由 RunningBoardServices 进程监控和 in-use/visibility 断言共同管理。进程被挂起时 locationd 会移除客户端；`allowsBackgroundLocationUpdates` 还需要应用声明 `UIBackgroundModes=location`。
5. Android FINE 和 COARSE 都映射为 WhenInUse（4），授权范围与精度授权需分别核对。Guest 应用退到后台时，PID 1 根据声明和断言决定能否继续执行。Android 宿主面板暂停时，桥接层停止硬件采集。

## 原生授权模型

### 授权上下文与状态计算

已确认（直接字符串和方法）：

- `CLClientManagerAdapter` 实现客户注册与授权更新，方法名包括 `setClientAuthorization`、`requestPinnedLocationAuthorizationWithPayload`、`takeInUseAssertionForCkp:reason:assertionLevel:withReply`、`setClientBackgroundIndicator`、`markReceivingLocationInformation`、`getClientManagerInternalState`。
- `CLClientManager::requestClientAuthorization(CLDaemonClient *, CLClientManager_Type::AuthorizationRequest, NSDictionary *)` 处理授权请求。
- `CLClientManagerAuthorizationContext` 的字段包括 `inUseLevel`、`registrationResult`、`transientAwareRegistrationResult`、`serviceMaskTuple`、`diagnosticMask`、`authorizedForWidgetUpdates`。
- 日志格式：`AuthContext InUse:%d RegResult Transient:%s Effective:%s EffectiveMask:%d ProvisionalMask:%d DiagnosticMask:%d`。
- 相关符号：`kCLClientAuthorizationStatusAuthorizedWhenInUse`、`kCLClientRegistrationResultAllowedWhenInUse`、`kCLClientInUseLevelNotInUse`、`encodeInUseLevelAsInteger`、`decodeInUseLevelAsInteger`、`TransientAwareRegistrationResult`、`registrationResultToAuthorizationStatus`。
- 公开 `CLAuthorizationStatus` 以 0（notDetermined）到 4（authorizedWhenInUse）定义；固件中确认了 WhenInUse 对应的注册结果和授权名称，其余常量的具体数值尚未逐条从分派表反汇编，属于高可信推断。

高可信推断：

- `inUseLevel` 至少区分 NotInUse 与正在使用；`registrationResult` 区分 Allowed/AllowedWhenInUse/Denied/NotDetermined 等结果。
- 授权由服务掩码决定，不同服务（定位、显著位置变化、区域监控、访问地点等）可共享同一授权上下文，但注册结果不同。
- `transientAwareRegistrationResult` 用于临时授权（例如临时允许一次或有限时长），过期后回退到持久状态。

### 客户端身份与准入

已确认：

- locationd 的 `CLClientManager` 持有 `CLDaemonClient` 对象，按 Bundle 标识或 Bundle 路径查找客户端记录。
- 日志 `Client %@ did not pass entitlement/tcc checks.` 表明准入同时检查 entitlement 和 TCC。
- 授权查询/设置接口同时接受 Bundle ID 与 Bundle Path，说明身份来自连接传入的路径与系统记录，而不是仅靠连接 PID。
- locationd 链接 `TCC.framework`，但没有发现 `kTCCServiceLocation` 明文；定位授权的主数据库在 `LocationAuthorizationFramework`（`AuthorizationDatabase`、`AuthorizationCRDT`），TCC 更多用于附属服务（例如运动相关检查，日志中有 `#SystemState, Failed to get TCC for motion, suspending activity tracking.` 和 `kTCCServiceFallDetection`）。

高可信推断：

- 定位授权由 locationd 自身的客户数据库和 system policy 判定，TCC 负责部分跨服务权限（运动、跌倒检测等）。项目仅实现 `com.apple.tccd` 的 `kTCCServiceMotion` 查询，这与该分层一致，但定位授权本身应由 LocationService 与宿主映射完成，而不是在 tccd 里新增一个 location 服务。

### 授权提示与精确定位

已确认：

- locationd 存在 `#AuthPrompt` 日志域，字段包括 `InflightAuthPromptRequest`、`response from #CoreLocationAgent`、`screen locked`、`temporary precise prompt` 与 SPI entitlement 检查。
- 存在 `CLAuthPromptExtensionItem`、`CLAuthPromptShowOnlyHerePill` 和 `LOCATION_CLIENT_PERMISSION_*` 字符串。
- 交互涉及 SpringBoard：日志中有 `did not bug SpringBoard`、`MessagesSpringBoardCalled`、`com.apple.springboard.homescreenunlocked/lockstate/hasBlankedScreen` 和 `com.apple.frontboard.visibility`。
- 日志明确记录：`App is requesting authorization prompt while the screen is locked` 与 `App is already presenting the user with an authorization prompt`，说明并发提示被限制。
- 提示响应来自 `#CoreLocationAgent`，说明 locationd 不直接绘制 UI，而是通过系统代理与 SpringBoard 协作。
- 存在 `setTemporaryPreciseAuthorizationGranted`、`setTemporaryAuthorizationGranted`、`getPrecisionPermissionForBundleID:...`、`isEligibleForAlwaysAuthorizationRequest`、`requestPinnedLocationAuthorizationWithPayload` 等 SPI，说明精确定位与临时授权是独立状态。

尚未确认：提示 UI 的具体 XPC/SBS 消息结构；`LocationPromptUI` Bundle 与 CoreLocationAgent 的调用边界；各 SPI 的 entitlement 名称。

### 完整状态集合

按公开语义和固件符号，原生可区分：

| 状态 | 说明 | 固件证据 |
| --- | --- | --- |
| NotDetermined | 尚未询问用户 | `CLAuthorizationStatus` 0；提示流程未完成时保持 |
| Restricted | 系统策略限制（家长控制、MDM 等） | 公开状态 1；固件中未见专门字符串，属高可信推断 |
| Denied | 用户拒绝或系统关闭 | 公开状态 2；`CLClientRegistrationResult` 相关字符串 |
| AuthorizedAlways | 始终允许 | 公开状态 3；存在 `isEligibleForAlwaysAuthorizationRequest` 与 `requestAlwaysAuthorization` 路径 |
| AuthorizedWhenInUse | 使用期间允许 | `kCLClientAuthorizationStatusAuthorizedWhenInUse` |
| 临时/一次性授权 | 临时允许，可过期 | `setTemporaryAuthorizationGranted`、`TransientAwareRegistrationResult` |
| 精确定位状态 | 与授权状态分开的精度开关 | `getPrecisionPermissionForBundleID:...`、`setTemporaryPreciseAuthorizationGranted` |

## 后台执行与进程生命周期

### 进程状态监控

已确认：

- locationd 弱链接 RunningBoardServices，字符串包含 `RBSProcessMonitor is not available on this platform`、`Process state from RunningBoard`、`RBS #AppMonitor`，并出现类型编码 `v16@?0@"<RBSProcessMonitorConfiguring>"8`，确认使用 `RBSProcessMonitor` 观察应用进程状态。
- 日志 `'%{public}@' task suspended: removing client` 表明进程被挂起后客户端会被移除，恢复后需要重新建立连接与订阅。
- 日志 `Decaying in-use status from process state` 表明进程状态会驱动 in-use 状态衰减，而不是仅由客户端消息维持。
- 另有 `AppMonitor notification for unregistered MercuryPoster` 等日志，说明监控覆盖非普通应用进程。

高可信推断：

- 进程退出、挂起和进入后台会更新 `inUseLevel` 和注册结果；持续后台定位依赖显式的后台模式、断言或临时授权。

### 前台与后台定位

已确认：

- 存在字符串 `Application must support the location background mode (in app's Info.plist, {UIBackgroundModes=(location);}`，说明后台定位会检查应用 `Info.plist` 的 `UIBackgroundModes`。
- `kCLConnectionMessageAllowsBackgroundLocationUpdatesKey` 与 `kCLConnectionMessageAllowsBackgroundLocationUpdates` 是客户端设置消息。
- 存在 `CLVisibilityAssertion`，日志格式：`#visibility For %s (PID:%d) Background:%s Started:%s > Needed:%s Eligible:%s Action:%s`。
- `CLDaemonInUseAssertion`、`handleMessageInUseAssertion`、`takeInUseAssertionForCkp:reason:assertionLevel:withReply`、`CLStatusBarAssertion`（BlueBar）共同管理使用中断言和后台指示条。
- `markReceivingLocationInformation` 与 `setClientBackgroundIndicator` 用于通知系统客户端正在接收定位及后台指示状态。

高可信推断：

- 应用在前台时使用期间授权允许定位；进入后台后，只有当应用声明 location 后台模式并设置 `allowsBackgroundLocationUpdates`，并且系统授予相应状态（WhenInUse 在后台且已有后台任务/断言，或 Always）时，才继续交付位置。
- 系统通过 RunningBoard 的 in-use 断言、可见性断言与状态栏断言协调挂起、蓝条显示和应用恢复；应用被挂起时 locationd 移除客户端，恢复后客户端重新注册并收到授权状态与位置。

### 取消、暂停与重连

已确认：

- 挂起时移除客户端（`task suspended: removing client`）。
- 锁屏时拒绝授权提示（`#AuthPrompt screen locked`）。
- 应用退出通过连接失效和进程状态监控处理。
- 多客户端共享授权上下文，但每个客户端独立拥有订阅和后台断言。

尚未确认：进程恢复后 CoreLocation 客户端是自动重建 XPC 连接还是由 CLLocationManager 重新注册；需要动态验证。

## 当前项目实现

### 授权状态映射

`AndroidLocationBridge.java:158-166`：

- 定位总开关关闭时直接返回 2。
- `ACCESS_FINE_LOCATION` 或 `ACCESS_COARSE_LOCATION` 任一为 GRANTED 时返回 4。
- 否则如果 SharedPreferences 中 `location.requested=true` 且当前没有待处理权限请求，返回 2，否则返回 0。

`AndroidLocationBridge.java:168-175` 的 `state()` 另有 `precise`、`compass`、`motion`、`motionAuthorized`、`altimeter` 等服务能力标志；`precise` 只反映 FINE 是否授予，未作为授权状态参与订阅判断。

`AndroidLocationBridge.java:219-222` 只在收到 action 3 且当前状态为 0 时请求 FINE 与 COARSE 权限；`permissionResult`（258-262 行）只记录 `requested=true`，不区分用户选择精确/模糊。

差异：

| 原生行为 | 当前实现 | 影响 |
| --- | --- | --- |
| 区分 NotDetermined/Restricted/Denied/WhenInUse/Always | 仅返回 0、2、4，从不返回 1 或 3 | 请求 Always 的应用看到的状态与原生不一致；无法区分系统限制和用户拒绝 |
| 精确定位是独立状态 | COARSE 直接映射为 4，只在 state 里给出 precise=false | 对只授予模糊定位的宿主，应用会收到“已获得 WhenInUse”但定位精度可能退化为几百米；公开 API 以 FINE 判断精度的逻辑可能被绕过 |
| 权限请求经授权代理/系统提示执行 | 直接调用 Activity.requestPermissions | 不检查 Info.plist 用途字符串、锁屏、已有提示；Activity 重建/后台时可能丢失请求 |
| 提示完成后立即下发准确状态 | 依赖广播 state，permissionPending 期间状态为 2 | 用户拒绝后状态稳定为 2，而原生拒绝是 2；接受 COARSE 时仍报 4 |
| 支持临时/一次性授权 | 无 | 需要临时精确定位的应用无法区分 |

### 服务订阅与授权校验

`guest/runtime-services/location/service.m`：

- `authorization`（57-65 行）只在注册后下发 `kCLConnectionMessageAuthorizationStatus`，内容为 Status、Compensation=0、AuthorizedForWidgetUpdates=NO，并在值变化时重发。
- `updateDemand`（67-89 行）用 `state[@"enabled"]` 和 `authorization == kCLAuthorizationStatusAuthorizedWhenInUse` 作为总开关；关闭时清空 `previous`、`lastHeading` 和 `calibration`，同步位置状态清空，并释放所有后台断言。
- `source.m` 的 `requestAuthorization`（181-185 行）发送 action 3；`permission`（93-98 行）在状态非 0 后不再重复请求。
- `synchronous.m` 只实现 3 个同步方法（32-59 行），且只有状态为 4 才返回最近 120 秒的位置；`getAuthorizationStatusForBundleID` 忽略 Bundle ID 和路径，直接返回全局状态。
- 没有实现 `setAuthorizationStatus`、`getPrecisionPermissionForBundleID`、`getIncidentalUseModeForBundleID`、`setTemporaryAuthorizationGranted`、`getAuthorizationStatusForAppWithAuditToken` 等原生方法。

### 后台执行与断言

`service.m` 与 `board/execution.c`：

- `service.m` 的 `updateDemand` 汇总定位已启用且请求后台更新的订阅 PID，查询代次后通过 `board/execution.c` 向 PID 1 发送 `RB_LOCATION`。
- `running-board.c` 在授予时先调用 `runtime_background_location(pid)`。`main.c:510–525` 读取 `UIBackgroundModes`，缺少 `location` 时返回 `EPERM`。校验通过后 `slot->location` 才能维持进程运行。
- `AndroidLocationBridge.java` 的 `pause()` 清除 `foreground`，`refresh()` 停止该桥的硬件订阅。切换 Guest 应用本身不等于宿主面板暂停。
- 申请失败的 PID 不进入 `assertions`。仍需验证断言拒绝后客户端的订阅与通知行为，以及后台定位指示。

差异：

| 原生行为 | 当前实现 | 影响 |
| --- | --- | --- |
| 后台定位要求声明 `UIBackgroundModes=location` | RuntimeManager 授予断言前已检查 | 继续复用 PID 1 的判定，验证拒绝结果和定位交付是否一致 |
| 后台定位期间显示蓝条并接受可见性/使用中断言 | 无状态栏或可见性断言 | 用户看不到后台定位指示，且后台定位依赖的逻辑不完整 |
| 进程挂起后 locationd 移除客户端，恢复后重建连接 | RunningBoard 只把进程保持为可运行；宿主 `pause` 停止硬件，恢复时刷新并广播状态 | 宿主切后台时位置停止，但 Guest 可能仍认为订阅有效，重连语义与原生不同 |
| 按应用管理后台需求 | Guest 按 PID 汇总断言，同一 Android 桥共享 `foreground` 状态 | 验证不同应用同时订阅、最后一个客户端退出和宿主暂停 |
| 授权被撤销时立即终止交付并清理 | 状态变化经 source 广播，`updateDemand` 清空并停止 source | 基本一致，但宿主权限撤销依赖轮询/回调时机，需验证 |

## 权限与组件归属

| 职责 | 原生归属 | 当前归属 | 判断 |
| --- | --- | --- | --- |
| 定位授权数据库与状态计算 | locationd 的 CLClientManager 与 LocationAuthorizationFramework | AndroidLocationBridge 的 `authorization()` 与 LocationService 转发 | 应由 LocationService 维护会话状态，Android 侧提供宿主权限事实 |
| 权限提示 UI | CoreLocationAgent/SpringBoard 经 locationd 提示流程 | Android Activity 权限请求 | 受 Android 平台限制，可保持宿主提示，但需正确映射结果并避免注册前的竞态 |
| 运动权限 | tccd 的 `kTCCServiceMotion` 与 CoreMotion | `guest/runtime-services/permissions/service.m` | 归属正确，不应合并进 LocationService |
| 进程状态与后台存活 | RunningBoardServices | `guest/runtime-manager/running-board.c` | 归属正确；LocationService 只发定位断言 |
| 传感器与航向 | CoreMotion + locationd CLCompass | MotionService + LocationService | 现有划分基本正确 |
| 蓝条与可见性 | locationd 的 CLStatusBarAssertion/CLVisibilityAssertion | 未实现 | 属于 LocationService 与宿主 UI 的边界，需要系统级入口 |

## 待验证事项

1. 公开状态 0..4 与固件分派表的逐值对应；需要反汇编 `registrationResultToAuthorizationStatus` 和 `decodeInUseLevelAsInteger`。
2. `requestClientAuthorization` 的 AuthorizationRequest 编码以及 CoreLocationAgent 的交互消息名；需要动态跟踪一次授权请求。
3. COARSE 权限下原生应用收到的坐标精度如何下降（horizontalAccuracy 变化还是坐标模糊化）；需要真机或模拟授权验证。
4. 宿主权限撤销后 Guest 连接的状态码与事件时序；需在 Android 真机上撤销 FINE/COARSE 并抓取 LocationService 日志。
5. 应用进入后台时原生位置交付的实际策略（前台到后台的停顿、恢复后的重放）需要动态验证。

