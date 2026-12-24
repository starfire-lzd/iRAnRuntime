# 当前实现与原生实现的差异清单

## 证据与判定口径

- 固件：iPhone14,7，iOS 27.2.1（24B156）。原生证据详见 `01-architecture.md` 至 `06-authorization-lifecycle.md`。
- 当前实现以 `guest/runtime-services/location/`、`guest/runtime-services/motion/`、`guest/runtime-manager/running-board.c`、`app/src/main/java/dev/iosruntime/ikernel/AndroidLocationBridge.java` 为准。
- “首次差异位置”指数据或控制流离开原生语义的第一处代码，不一定是根因所在层。
- 优先级：P0 影响定位正确性或导致真实应用定位异常；P1 影响精度语义、同步一致性、授权/生命周期、罗盘校准；P2 为扩展协议与缺少消费者能力。

## 差异总表

| ID | 优先级 | 差异摘要 | 首次差异位置 |
| --- | --- | --- | --- |
| G01 | P1 | 原始坐标已有兼容值，原始航向和参考系的生产条件待核 | `service.m:96–118` |
| G02 | P0 | 负水平精度记录可能进入同步缓存和异步事件 | `service.m:110–125`、`AndroidLocationBridge.java` 的 `fix()` |
| G03 | P0 | 缺少旧样本与重复记录筛选，原生跨来源排序规则待核 | `service.m:110–125` |
| G04 | P1 | 来源、两种高度基准及私有字段缺省语义待验证 | `service.m:96–118` |
| G05 | P1 | 授权状态只映射 0/2/4，COARSE 等同于 WhenInUse，缺少 Always/Restricted/精确/临时授权 | `AndroidLocationBridge.java:158-166` |
| G06 | P1 | 后台定位在宿主切后台后停止硬件采集，RunningBoard 断言不能恢复交付 | `AndroidLocationBridge.java:499-502`、`service.m:67-89` |
| G07 | P1 | 缺少位置错误、不可用、中断通知 | `service.m:169-222` |
| G08 | P1 | 同步查询只实现 3 个方法并忽略 bundle 身份 | `synchronous.m:11-60` |
| G09 | P1 | 航向记录后 5 个字段恒 0，缺少校准提示与地磁模型绑定 | `service.m:19-26`、`service.m:124-150` |
| G10 | P1 | 罗盘标定查询缺原生数据及错误回复 | `service.m:173–190` |
| G11 | P1 | 客户端身份与 per-bundle 授权缺失 | `service.m:155-224` |
| G12 | P1 | 后台模式已有校验，断言拒绝后的客户端行为及定位指示待补 | `running-board.c`、`service.m` 的 `updateDemand` |
| G13 | P2 | 扩展定位消息未实现（区域、Beacon、访问地点、历史、批量、车辆航向等） | `service.m:209-220` |
| G14 | P2 | LocationsPrivate、CoarseMetaData、诊断键未发送 | `service.m:119` |
| G15 | P2 | locationd 其他 Mach 服务与命名空间未提供 | `service.m:230-236` |
| G16 | P2 | Android 采集的 GNSS 卫星/测量/时钟数据没有消费者 | `AndroidLocationBridge.java:303-328` |

## P0 差异

### G02 无效定位仍作为有效事件下发

- 原生行为：负水平精度表示位置无效。客户端的字段检查不能单独证明 locationd 在所有场景下都会发送特定错误。
- 原生证据：`CoreLocation 0x1a7b8e020` 检查 `0x14` 处的水平精度，见[位置消息](03-xpc-protocol.md)。
- 当前实现：`AndroidLocationBridge.java:294` 在 `hasAccuracy()` 为假时写 -1；`service.m:110-125` 只检查 fix 时间和距离过滤，不检查 horizontalAccuracy。于是 `record.horizontalAccuracy == -1` 的记录仍以 `kCLConnectionMessageLocation` 发出。
- 首次差异位置：`guest/runtime-services/location/service.m:112-124`。
- 影响：CLLocationManager 可能在客户端侧丢弃该记录，而同步查询仍把这份记录当作最近有效位置返回；应用看到的状态、delegate 回调和同步结果不一致。
- 建议：在更新缓存和分发前统一检查。负精度不覆盖最近有效记录。错误通知的类型和触发条件由 G07 另行核对。
- 回归验证：在有效记录后输入负精度样本，核对同步缓存不回退且没有新增有效回调。

### G03 旧位置、重复时间戳与多定位源过滤

- 原生证据边界：发现位置输出缓冲区和时间比较路径。未还原跨来源优先级、比较窗口和同时间戳取舍规则。
- 原生证据：`CLBLocationControllerAdapter`/`CLLocationControllerAdapter` 的 `getLatestLocation`、`CLLocationControllerOutputBuffer`；`03-xpc-protocol.md` 中 CoreLocation 时间戳比较；`01-architecture.md` 的输入汇聚链路。
- 当前实现：`AndroidLocationBridge.java:503-510` 同时以 200 ms（GPS）和 1000 ms（其他 provider）请求更新，所有 provider 的位置都经同一 `onLocationChanged` 回调；`service.m:119-125` 只按客户端距离过滤，没有时间戳单调性、同时间戳去重、精度优选。
- 首次差异位置：`app/src/main/java/dev/iosruntime/ikernel/AndroidLocationBridge.java:338-346` 与 `guest/runtime-services/location/service.m:119-125`。
- 影响：网络定位的粗略点可能晚于高精度 GNSS 到达并覆盖客户端最新位置；同一时间戳可能被多个 provider 重复交付；轨迹会出现回跳。当前同步缓存取“最后写入”也会被低精度点覆盖。
- 建议：缓存与回调共用入站选择结果，拒绝过期、倒序和完全重复的样本。同时间戳但内容不同的样本需单独比较，保留客户端距离过滤。
- 回归验证：覆盖倒序、完全重复、同时间戳不同精度，以及较新的低精度样本。核对同步缓存与入选结果，分别记录各订阅端实际回调。

## P1 差异

### G01 rawCoordinate 与 rawCourse/rawReferenceFrame 的一致性

- 原生行为：`0x100bf8a00` 与 `0x100bf8a18` 分别按条件写入 `0x64` 和 `0x6C`。这证明流式路径可选写入原始经纬度，不能推导所有来源的原始航向或参考系赋值规则。
- 原生证据：`02-client-location.md` 的逐字段表；`04-coordinate.md` 的 raw 语义分析；CoreLocation 的 `clientLocation`（`0x1b2047554`）整块复制 156 字节，`rawCoordinate` getter（`0x1b2048fe4`）直接读取 0x64。
- 当前实现：`service.m:96–116` 从公开初始化器取得记录并覆盖 `rawCoordinate`，保留 `rawCourse=-1` 和 `rawReferenceFrame=0`。后两项在不同输入来源下的有效值待确认。
- 首次差异位置：`guest/runtime-services/location/service.m:114-116`。
- 影响：现有客户端可以读取原始坐标，但无法据此判断是否有独立的处理前定位解。默认航向和参考系是否影响消费端尚待验证。
- 建议：保留 `record.rawCoordinate = fix.coordinate`。按来源分别核实 `rawCourse` 与 `rawReferenceFrame`，没有独立数据时沿用缺省值。两个坐标字段遵守相同的精度授权。
- 回归验证：比对原始字段缺省、单轴存在、完整原始解三类输入。检查记录偏移和同步、异步读取结果。

### G04 私有字段保持公开初始化默认值

- 原生行为：`type`（0x60）、`suitability`（0x00）、`lifespan`（0x58）、`floor`（0x7C）、`integrity`（0x80）、`confidence`（0x54）、`ellipsoidalAltitude`（0x90）、`signalEnvironmentType`（0x8C）、`fromSimulationController`（0x98）由 locationd 生产端赋值；type==3 被 `sourceInformation` 识别为外部配件，suitability 有 0xFFFF 特殊值。
- 原生证据：`02-client-location.md` 的偏移表和 locationd 类型编码；`CLLocation -sourceInformation`（`0x1b2048f50`）、`-jsonObject`（`0x1b2064440`）；locationd 的 `CLConnectionMessageLocation` 与日志字段。
- 当前实现：`service.m:96-118` 构造后只覆盖 rawCoordinate；type=0、suitability=0xFFFF、lifespan=-1.0、floor=0x7FFFFFFF、integrity=0、confidence=0、referenceFrame=0、signalEnvironmentType=0、ellipsoidalAltitude=0。Android fix 的 `sourceCode`（fix[12]）未使用，外部配件来源不写 type=3。
- 首次差异位置：`guest/runtime-services/location/service.m:96-118`。
- 影响：需核对模拟及配件标记在重新解码后是否保留。缺省值可能表示未知，例如 `floor=0x7FFFFFFF`。缺省本身不足以认定错误。
- 建议：对照 `getAltitude()`、`hasAltitude()` 与原生两种高度的基准及无效值。仅在来源、编码和消费语义均确认后映射私有字段。
- 回归验证：覆盖 GPS、Network、Fused、ExternalAccessory、Mock 五种输入，断言 0x60、0x98 以及 sourceInformation 返回值；对默认字段做快照断言。

### G05 授权状态与精度映射

- 原生行为：授权上下文区分 NotDetermined/Denied/WhenInUse/Always/Restricted，精确定位有独立权限；临时授权和 Always 升级有单独路径。
- 原生证据：`06-authorization-lifecycle.md` 的 `CLClientManagerAuthorizationContext` 字段、`kCLClientAuthorizationStatusAuthorizedWhenInUse`、`getPrecisionPermissionForBundleID:...`、`setTemporaryAuthorizationGranted`、`isEligibleForAlwaysAuthorizationRequest`。
- 当前实现：`AndroidLocationBridge.java:158-166` 只返回 0/2/4；FINE 或 COARSE 任一授予即 4；`state()` 只额外提供 `precise` 布尔，不改变授权状态；从不返回 1（Restricted）或 3（Always）。
- 首次差异位置：`app/src/main/java/dev/iosruntime/ikernel/AndroidLocationBridge.java:160-165`。
- 影响：请求 Always 的应用一直看到 WhenInUse；只授予 COARSE 时应用仍认为已获得 WhenInUse，但实际精度降级；无法区分系统限制与用户拒绝。
- 建议：扩展 UDS 状态字段并明确映射：FINE=4，仅 COARSE=4 且 `precise=false`（或按验证结果映射），系统限制=1，拒绝=2；新增 Always 请求与临时授权语义时保留旧客户端兼容。Android 平台无法表达 Always 时，至少在契约中声明限制，不要伪装。
- 回归验证：在宿主侧分别授予 FINE、仅 COARSE、拒绝、系统关闭、Location 总开关关闭，抓取 Guest 收到的状态序列与公开 `authorizationStatus`。

### G06 后台定位行为

- 原生行为：后台定位需应用声明 `UIBackgroundModes=location`、客户端设置 `allowsBackgroundLocationUpdates`，受 RunningBoard 进程状态、in-use/visibility/status bar 断言控制；任务挂起时移除客户端。
- 原生证据：`06-authorization-lifecycle.md` 的 `Application must support the location background mode`、`CLVisibilityAssertion`、`CLStatusBarAssertion`、`RBSProcessMonitor`、`task suspended: removing client`。
- 当前实现：AndroidLocationBridge 的 `pause()` 与 `refresh()` 控制宿主采集。`RB_LOCATION` 通过 PID 1 的模式检查后可维持 Guest 执行。
- 首次差异位置：`app/src/main/java/dev/iosruntime/ikernel/AndroidLocationBridge.java:499-502`。
- 影响：宿主面板暂停时，Guest 即使仍可执行也可能没有新位置。仅切换 Guest 应用时需单独验证。
- 建议：独立管理宿主采集条件和 Guest 断言，复用 PID 1 的后台模式判定。宿主无法采集时更新交付状态并回收无效需求。
- 回归验证：分别覆盖 Guest 切换、宿主暂停与恢复、授权撤销。对比断言结果、硬件采样时间戳和实际回调。

### G07 缺少错误与不可用通知

- 原生行为：locationd 会发送 `kCLConnectionMessageError`、`kCLConnectionMessageLocationUnavailable`、`kCLConnectionMessageInterrupted` 等事件；CLLocationManager 有 `onClientEventError:`、`onClientEventLocationUnavailable:`、`onClientEventInterrupted:`。
- 原生证据：`CoreLocation 0x1a7b9fa18`、`0x1a7bbc244`、`0x1a7b9f738`；`03-xpc-protocol.md` 的消息表。
- 当前实现：`service.m:169-222` 只处理注册、授权、位置/航向订阅和后台标志；没有构造上述事件，也没有定位失败/硬件关闭/权限撤销的错误路径。
- 首次差异位置：`guest/runtime-services/location/service.m:169-222`。
- 影响：定位服务关闭、宿主权限被撤销、定位硬件断开或超时时，应用只能等待超时或看到旧位置，不会触发 `didFailWithError` 或位置不可用逻辑。
- 建议：定义通用错误事件（至少 location unknown、denied、disabled、unavailable），在 source 状态变化、订阅无数据超时、权限撤销时发出；不要把“没有位置”只表示为一个空数组。
- 回归验证：宿主关闭定位开关、撤销权限、断开模拟定位源，验证客户端分别收到对应错误并停止订阅；恢复后重新开始交付。

### G08 同步查询覆盖与身份

- 原生行为：`CLInternalService` 暴露 `setLocationServicesEnabled`、`setAuthorizationStatus`、`getGroundAltitudeForBundleID`、`timeZoneForLocation`、`getPrecisionPermissionForBundleID`、`getIncidentalUseModeForBundleID`、`getAuthorizationStatusForAppWithAuditToken`、区域和状态查询等；查询按 bundle 身份返回不同授权。
- 原生证据：`03-xpc-protocol.md` 的同步方法表；locationd 中 `CLInternalService 0x100108b68` 等方法。
- 当前实现：`synchronous.m:11-18` 只声明 3 个方法；`synchronous.m:51-59` 忽略 `bundleID`/`bundlePath`，返回全局 authorization；`getLocationForBundleID` 忽略两个 BOOL 参数。
- 首次差异位置：`guest/runtime-services/location/synchronous.m:11-18`。
- 影响：内部调用方（地图、设置、其他系统框架）调用缺失方法时收到 NSXPC 不支持错误；不同 bundle 的授权查询结果相同，无法实现 per-app 授权；动态精度缩减和外部配件策略参数无效。
- 建议：补齐与当前架构可实现的查询（开关设置、精度查询、时区、内部状态）；其余按需实现并明确返回错误。所有查询接入 bundle 身份映射。
- 回归验证：用 NSXPC 探针调用每个方法，断言 selector 存在、返回类型与错误路径；两个 bundle 不同授权时返回不同结果。

### G09 航向字段与校准提示

- 原生行为：88 字节记录的最后 16 字节为 `temperature/magnitude/inclination/calibration/headingMode`；`CLHeading` 保留这些字段，并在合适条件下发送 `kCLConnectionMessageHeadingCalibration` 提示。
- 原生证据：`05-heading-motion.md` 的 CLHeading 类型编码、getter 偏移和 `onClientEventHeadingCalibration:`；`CLClientShowHeadingCalibration` 日志。
- 当前实现：`service.m:19-26` 用 `reserved[3]+flags[2]` 占位且恒 0；`service.m:124-150` 只填 x/y/z、magnetic/north/accuracy/timestamp；没有发送 HeadingCalibration。
- 首次差异位置：`guest/runtime-services/location/service.m:19-26`。
- 影响：依赖 `headingMode` 或磁倾角/温度的应用行为不同；需要系统校准提示的指南针/地图界面不会出现原生提示。
- 建议：验证设备坐标系、磁场强度和倾角的物理定义，再决定能否由现有输入计算。校准提示及枚举映射需先确认原生触发条件和状态含义。
- 回归验证：记录原生真机在无磁力计/校准中/完成/旋转屏幕下的 88 字节值；项目侧发送相同场景并比较字段。

### G10 罗盘校准消息格式

- 固件事实：CoreMotion 同步请求。成功回复字典中的 `CMCompassCalibrationData` 在已查消费路径按版本 5、76 字节读取。缺数据回复 `kCLConnectionMessageError`，`CMErrorMessage=103`。
- 原生证据：[查询与设备来源](05-heading-motion.md#原生消息归属)，服务处理器 `0x100c4e914`，CoreMotion 查询 `0x1a85cf8a0`。
- 当前实现：`service.m:173-190` 在 registration 服务上响应，返回 `NSKeyedArchiver` 的字典，值为自定义键 `RuntimeMagnetometerCalibration` 的 plist；无版本字节、无 76 字节二进制载荷。
- 首次差异位置：`guest/runtime-services/location/service.m:173-190`。
- 影响：自定义键的读取测试只能证明项目扩展可用。原生客户端能否消费仍待确认。
- 建议：无设备标定时实现原生错误回复，保留实时传感器偏置的独立语义。
- 回归验证：用原生客户端分别验证有、无设备标定数据的行为。对已确认的内层缓冲区检查版本与长度。

### G11 客户端身份与 per-bundle 授权

- 原生行为：locationd 按 XPC 审计令牌/进程和 Bundle ID/Bundle 路径建立 `CLDaemonClient`，授权、后台状态和注册结果按客户端区分。
- 原生证据：`03-xpc-protocol.md` 客户端身份节；`06-authorization-lifecycle.md` 的 entitlement/TCC 检查与 `CLClientManager::requestClientAuthorization`。
- 当前实现：`service.m:155-224` 只记录 PID 和注册标志，所有连接共享 `runtime_location_source_state()` 的全局授权；同步查询忽略 bundle 参数。
- 首次差异位置：`guest/runtime-services/location/service.m:191-200`。
- 影响：多应用同时运行时，一个应用的授权/订阅会影响所有应用；无法拒绝越权 bundle；审计与调试困难。
- 建议：在既有单宿主授权事实之上增加 per-connection 会话记录（PID、bundle、授权快照、订阅和断言），至少保证订阅与授权撤销按连接隔离；Bundle 解析使用现有 XPC 审计能力，不新增 TCC location 服务。
- 回归验证：两个模拟 bundle 连接共享宿主授权但分别订阅/断开，断言互不干扰；撤销授权后所有连接收到状态变化并停止交付。

### G12 后台模式、可见性与蓝条

- 原生行为：后台定位检查 `UIBackgroundModes`，维护 `CLVisibilityAssertion` 与 `CLStatusBarAssertion`（BlueBar），并通过 `setClientBackgroundIndicator` 通知系统。
- 原生证据：`06-authorization-lifecycle.md` 的对应字符串和断言类。
- 当前实现：`board/execution.c` 向 PID 1 申请定位断言。`running-board.c` 调用 `main.c` 的 `runtime_background_location`，未声明 `location` 时拒绝授予。
- 首次差异位置：`service.m` 的 `updateDemand` 根据订阅汇总采集需求，未将断言拒绝结果完整传递给客户端及宿主指示。
- 影响：断言拒绝、实际交付及用户可见指示需要分别验收。
- 建议：复用 RuntimeManager 的模式检查。LocationService 处理授予与拒绝的结果，宿主根据有效后台需求管理定位指示。
- 回归验证：有、无后台模式两类应用同时订阅，检查各自断言、回调和共享采集状态。最后一个有效后台需求结束时清除指示。

## P2 差异

### G13 扩展定位消息

- 原生行为：CoreLocation 客户端可订阅区域监控、Beacon 测距、访问地点、显著位置变化、历史/批量定位、车辆航向、GNSS 状态等消息。
- 原生证据：`CoreLocation` 与 `locationd` 的 `kCLConnectionMessage*` 字符串清单（见 `03-xpc-protocol.md`）。
- 当前实现：`service.m:209-220` 只识别 Location、Heading、AllowsBackgroundLocationUpdates 订阅；其它消息被忽略。
- 首次差异位置：`guest/runtime-services/location/service.m:209-220`。
- 影响：依赖这些消息的应用在初始化订阅时无响应或超时。
- 建议：先统计真实目标应用的订阅；按影响排序实现显著位置变化、访问地点和区域监控的通用能力。没有消费者的消息不实现。
- 回归验证：为每个实现的订阅构造客户端，验证订阅、回调、取消与重连；未实现消息显式返回错误而非静默忽略。

### G14 LocationsPrivate、CoarseMetaData 与诊断键

- 原生行为：`Locations` 是 count×156 的数组；`LocationsPrivate` 可选为 count×608 的私有记录；`CoarseMetaData` 用于模糊定位扩展；诊断键携带内部状态。
- 原生证据：`_LocationEssentials 0x1b20498dc` 的解析逻辑；`02-client-location.md` 和 `03-xpc-protocol.md`。
- 当前实现：`service.m:119` 只发 `LocationCount` 与 `Locations`。
- 首次差异位置：`guest/runtime-services/location/service.m:119`。
- 影响：请求私有能力的客户端拿不到地图匹配、融合、气压、原始精度等扩展字段；当前普通应用通常不请求，影响有限。
- 建议：只有确认有消费者且能正确生产时再发送；优先补齐 `CoarseMetaData` 的模糊定位语义，私有结构未确认前不要填充假数据。
- 回归验证：对每个键做独立开关，客户端请求私有数据时验证长度和 count 对应关系；未请求时不发送。

### G15 其他 Mach 服务与命名空间

- 原生行为：launchd 为 locationd 声明 registration/synchronous/simulation/spi/diagnostic/gathering/harvester/routine/smoother/eedhelper 等服务，并有 Monitor、DeviceImpact、GNSSMotion、Health、IMUCal 等命名空间消息。
- 原生证据：`03-xpc-protocol.md` 的服务声明和命名空间清单；`launchd.plist`。
- 当前实现：`service.m:230-236` 只启动 registration 与 synchronous 监听。
- 首次差异位置：`guest/runtime-services/location/service.m:230-236`。
- 影响：依赖诊断、模拟、融合内部服务的系统组件或测试工具连接失败。
- 建议：保持只实现 registration/synchronous 的边界；模拟定位等测试能力作为独立服务在需要时加入，避免把 locationd 全量服务塞进 LocationService。
- 回归验证：确认未实现服务不被错误注册；已实现服务用客户端连接测试。

### G16 GNSS 元数据无消费者

- 原生行为：GNSS 卫星状态、测量值、时钟和信号环境属于 locationd 内部 GNSS 管线，或通过独立系统服务/消息交付；普通 CoreLocation 客户端只收到位置、精度、速度、航向和私有扩展，不直接接收卫星原始数据。
- 原生证据：`01-architecture.md` 的 provider 链路；locationd 的 `CLGnssProviderAdapter`、`CLSignalEnvironmentProviderAdapter` 和 GNSS 命名空间消息。
- 当前实现：`AndroidLocationBridge.java:303-328` 在每条 fix 的 `meta` 中附带 `gnssVisible/gnssUsed/gnssMaxCn0/gnssMeanCn0/gnssMask/gnssSatellites/gnssMeasurements/gnssClock`，并维护 GNSS 回调和测量回调；`guest/runtime-services/location/source.m` 只取 `fix`，不消费 `meta`。
- 首次差异位置：`app/src/main/java/dev/iosruntime/ikernel/AndroidLocationBridge.java:303-328`。
- 影响：增加 UDS 消息体积和 Android 回调成本；这些数据目前不进入 156 字节记录，也不触发任何原生消息。
- 建议：确认无消费者后停止在位置消息里传大段 GNSS 原始数据，或将其作为独立诊断接口按需提供；除非未来实现 `CLSignalEnvironmentProvider` 或 GNSS 查询，否则不要扩展协议。
- 回归验证：对比打开/关闭 GNSS 元数据采集时的 CPU、消息大小和位置延迟；确认位置字段不变。

## 已对齐的能力

- 服务名与 XPC 信封：`com.apple.locationd.registration`、`com.apple.locationd.synchronous`，`kCLConnectionMessageNameKey`/`IsReplyingKey`/`InfoKey` 归档格式。
- `kCLConnectionMessageLocation` 的 `LocationCount` 与 `Locations` 编码，156 字节 clientLocation 记录；`kCLConnectionMessageHeading` 的 88 字节记录长度。
- 订阅键：`SubscribeKey`、`DistanceFilterKey`、`HeadingFilterKey`、`HeadingInterfaceAngleKey`、`AllowsBackgroundLocationUpdatesKey`。
- 同步查询三个方法名与块签名；`getLocationServicesEnabledWithReplyBlock:` 的返回。
- 时间基准：CFAbsoluteTime（2001-01-01 起秒）已转换；航向时间戳也按此换算。
- 传感器与定位职责划分：MotionService 负责 IOHID 运动/磁场，LocationService 负责定位、航向分发和 registration 服务。

## 结论

P0 问题集中在定位记录的有效性、raw 字段一致性和多源时序，均可在 LocationService 与 AndroidLocationBridge 的接口边界修复，不需要改动原生 CoreLocation 或引入应用专用适配。P1 的重点是授权上下文、后台生命周期和原生事件完整性。P2 能力在没有真实消费者前应保持不实现，避免扩大协议面。

