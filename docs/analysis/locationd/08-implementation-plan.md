# 分阶段实施方案与验收标准

## 范围与约束

- 只复用苹果原生 CoreLocation.framework、_LocationEssentials、libxpc 和现有 Mach 接口，不替换原生库。
- 保持 RuntimeServices 单进程子服务与单 `:app` 工程结构；不新增独立守护进程或 Android 模块。
- 通用修复放在 RuntimeServices LocationService、LocationService 与 AndroidLocationBridge 的协议边界、或宿主权限/生命周期映射层；不针对任何应用、包名或地图结果做适配。
- 任何新增消息先确认原生发起方与载荷；没有消费者的定位扩展不实现。
- 实施前先固定现有回归入口：`python3 tests/ikernel/test_location_metadata.py`（包含 `test_source.py`、`test_synchronous.py`）与设备探针 `native-location`（`docs/testing.md` 的原生 CoreLocation 设备验证节）。

## 阶段 0：协议基线与字段枚举确认

目标：把本报告中标为“未确认”的协议值和触发条件收敛到可编码的常量，避免实现时猜测。

工作：

1. 在 locationd 生产端继续追 `CLLocationType`、`CLClientLocationSuitabilityType`、`CLClientLocationIntegrity`、`CLClientLocationReferenceFrame`、`CLSignalEnvironmentType`、`CLClientLocationConfidence` 的枚举值与无效值。
2. 对 `CLLocationManager -onClientEventLocation:forceMapMatching:type:`（`0x1a7b8e020`）继续反汇编 0x14 horizontalAccuracy 判断和 0x4C timestamp 比较，确认客户端侧也会丢弃哪些记录。
3. 核对 `CLHeading` 的 `calibration`/`headingMode` 枚举、`x/y/z` 的设备轴方向以及 `temperature/magnitude/inclination` 的原生赋值来源。
4. 用动态探针（允许时）抓取原生 locationd 的实际 156 字节记录，覆盖 GNSS、Wi-Fi、蜂窝、Fused、ExternalAccessory、Mock；把结果与静态结论对照。
5. 验证 CoreMotion 同步查询在缺设备标定时对 `CMErrorMessage=103` 的处理。

验收：

- 每个枚举有一张“名称、数值、来源方法/字符串、是否为无效值”表，证据写入对应专题文档。
- 动态抓包只作为验证，不替代固件静态证据；静态与动态不一致时记录差异。
- `02-client-location.md`、`04-coordinate.md`、`05-heading-motion.md` 的“尚未确认”项有明确更新。

优先级依据：这一步决定后续常量和字段语义，不能边实现边猜；未确认的字段在实现中保持原生默认值。

## 阶段 1：P0 定位记录正确性

目标：让 locationd→CoreLocation 的 156 字节记录在字段、有效性和时序上符合原生语义，关闭真实应用定位异常。

### 1.1 记录构造与字段映射集中化

- 复用 `sourceEvent` 的单一记录构造路径。通过入站筛选后，用同一份数据更新同步缓存并分发位置事件。
- 用已确认的 C 结构体（`02-client-location.md`）和 `offsetof`/`sizeof` 断言表达字段，确保 packed 布局与 24B156 一致。
- 明确写入：coordinate、horizontalAccuracy、altitude、verticalAccuracy、speed、speedAccuracy、course、courseAccuracy、timestamp、rawCoordinate；其余字段在阶段 0 确认后按来源赋值，未确认保持默认值。
- 保留 `record.rawCoordinate = fix.coordinate`，用现有探针覆盖同步与异步路径。G01 的独立原始解、航向和参考系按来源分别验证。

首次修改建议位置：`guest/runtime-services/location/service.m:96-118`。

验收：

- `python3 tests/ikernel/test_location_metadata.py` 通过；为字段偏移增加编译期断言。
- 对 GPS、Network、Fused、ExternalAccessory、Mock 输入各生成一条记录，逐字段对照阶段 0 表格。
- `native-location` 仍通过 coordinate 与 rawCoordinate 双轴比对。

### 1.2 有效性、去重与时序

- 入站筛选覆盖负水平精度、无效坐标、非有限或过期时间戳。无效输入不覆盖有效缓存。错误事件的类型和触发条件单独核对。
- 当前项目先拒绝同一采集周期内的倒序样本和完全重复样本。相同时间戳但精度或来源不同的记录单独比较。原生融合窗口与来源优先级尚未确认。
- 距离过滤放在客户端维度，保持现有 `peer.previous` 语义；不因距离过滤改变同步缓存。
- 时间比较统一使用 CFAbsoluteTime，避免 Android 毫秒/系统时间与传感器时间混用。

首次修改建议位置：`guest/runtime-services/location/service.m:110-125`、`app/src/main/java/dev/iosruntime/ikernel/AndroidLocationBridge.java:338-346`。

验收：

- 覆盖倒序、完全重复、同时间戳不同精度、较新的低精度样本及采集重启，检查同步缓存与入选记录是否一致。
- 设备探针注入模拟源验证无回跳、无重复时间戳。

## 阶段 2：P1 来源、协议、授权、生命周期与航向

### 2.0 原始解与私有字段（G01、G04）

- 核对模拟和配件标记从 `fix[10]`、`fix[11]` 到客户端 `sourceInformation` 的往返结果。`type == 3` 是配件读取条件，需独立验证生产端映射。
- 按来源核实 `rawCourse` 和 `rawReferenceFrame` 的写入条件。区分已确认的未知值、没有数据来源的字段和实际赋值错误。未确认的枚举保留初始化器结果。
- 核对 `getAltitude()`、`hasAltitude()` 和垂直精度，分别验证 `altitude` 与 `ellipsoidalAltitude` 的参考面。覆盖无高度和有效零高度两种输入。

验收：

- `test_native_fix_metadata` 覆盖 simulated/accessory 的 sourceInformation，并增加 type、suitability、ellipsoidalAltitude 断言。
- 记录快照与 156 字节表逐项比对；未支持字段不出现在错误位置。

### 协议与生命周期验收范围

目标：补齐影响应用行为的事件、同步查询、授权映射、后台定位和罗盘校准。

### 2.1 XPC 事件完整性

- 在 registration 服务中实现 `kCLConnectionMessageError`、`kCLConnectionMessageLocationUnavailable`、`kCLConnectionMessageInterrupted`，覆盖定位关闭、权限撤销、source 断开、无有效定位等情况。
- 实现 `kCLConnectionMessageRegistration` 之后的初始化顺序：先下发授权状态，再接受订阅；授权变化时按连接重新发送。
- 明确未实现消息的错误回复，不静默忽略。

建议位置：`service.m:169-222`。

验收：`test_source.py` 注入权限撤销、source 断开、非法精度，断言对应事件顺序；设备探针在关闭宿主定位时收到 `didFailWithError`。

### 2.2 授权状态映射

- 扩展 Android→LocationService 的状态契约：区分 FINE、仅 COARSE、拒绝、系统限制、定位总开关关闭；保留现有字段兼容旧客户端。
- 在 LocationService 记录 per-connection 授权快照，授权撤销时清理订阅并停止对对应连接的交付。
- 不新增 `com.apple.tccd` 的定位服务；定位授权继续由 LocationService 与宿主权限事实决定。

建议位置：`AndroidLocationBridge.java:158-175,219-262`、`service.m:57-89`、`source.m:93-98`。

验收：宿主授予/拒绝/撤销/仅 COARSE/关闭定位五种场景下，Guest 收到正确的状态变化，订阅在撤销后停止，`native-location` 授权回调通过。

### 2.3 后台定位与生命周期

- 区分 Guest 应用切换和宿主面板暂停。按授权、宿主采集能力和有效订阅决定是否维持定位。
- 复用 PID 1 的 `runtime_background_location(pid)` 校验，LocationService 处理授予和拒绝结果，避免重复读取应用清单。
- 把 RunningBoard 定位断言从“保持进程可运行”扩展为与宿主后台订阅状态一致；宿主不支持后台时释放断言并通知客户端。
- 为宿主提供定位指示状态接口（蓝条），不在 LocationService 内实现 UI。

建议位置：`AndroidLocationBridge.java:263-264,499-510`、`service.m:218-219`、`running-board.c:544-552`。

验收时分别切换 Guest 应用和暂停宿主面板。检查有、无后台声明时的断言结果、采样与回调，验证最后一个需求结束后清理断言和指示。

### 2.4 航向与罗盘校准

- 为 88 字节字段命名。三轴单位为微特斯拉，先核实设备轴方向、参考系、倾角定义与校准状态，再决定如何填充。没有可靠数据的字段保留缺省值。
- 将地磁偏角绑定到定位采样时间与位置，避免使用过期 `declination`；确认屏幕方向对三分量的影响后统一处理。
- 核实订阅状态、应用激活和校准状态的组合条件，再实现 `kCLConnectionMessageHeadingCalibration` 提示事件。
- 区分字典内的设备标定数据和 `RuntimeMagnetometerCalibration` 扩展。无设备数据时验证 `kCLConnectionMessageError` 与错误码 103。
- 保持 MotionService 管 IOHID 传感器/姿态、LocationService 管航向分发的边界。

建议位置：`service.m:19-26,124-150,173-190`、`AndroidLocationBridge.java:340-388`。

分别验收原生校准查询与自定义键读取。覆盖无出厂标定、无磁力计、校准中、完成和屏幕旋转，记录实际响应类型、航向字段及回调。

### 2.5 同步服务覆盖

- 补齐 `setLocationServicesEnabled:replyBlock:`、`getPrecisionPermissionForBundleID:orBundlePath:replyBlock:`、`getIncidentalUseModeForBundleID:orBundlePath:replyBlock:`、`getGroundAltitudeForBundleID:orBundlePath:replyBlock:`、`timeZoneForLocation:replyBlock:`、`getClientManagerInternalStateWithReplyBlock:` 等当前架构可提供的方法。
- 所有按 bundle 查询的方法使用 per-connection/宿主权限映射，不再忽略参数。
- 缺失或无权方法返回明确 NSError，不崩溃、不静默。

建议位置：`synchronous.m:11-60`。

验收：`test_synchronous.py` 扩展 selector 和返回值断言；两个 bundle 不同授权返回不同结果；`test_location_metadata.py` 通过。

## 阶段 3：P2 扩展能力

目标：在确有消费者后扩展协议，避免一次性实现 locationd 全量内部服务。

顺序：

1. `LocationsPrivate`/`CoarseMetaData`：先确认请求字段与消费者；按原生 608 字节布局只在能力被请求时发送。
2. 显著位置变化、访问地点、区域监控、Beacon：这些需要 Android 侧围栏/活动识别与独立系统服务，按实际应用请求排序；无法通用实现的先返回不支持。
3. 历史/批量、车辆航向、GNSS 状态查询：评估外部需求；GNSS 元数据目前无消费者（G16），先从位置消息移出或改为按需诊断接口。
4. locationd 的其他 Mach 服务（simulation、spi、diagnostic、routine 等）：作为独立服务评估，不合并进 LocationService。

验收：

- 每个实现项有原生请求/响应样本、客户端订阅/取消/重连测试；没有消费者的项明确不实现并保留错误路径。
- 不引入任何应用专用偏移、包名判断或地图结果适配。

## 验证矩阵

| 阶段 | 宿主单测 | 设备探针 | 手工应用 |
| --- | --- | --- | --- |
| 0 | 无代码修改 | 抓原生 156 字节/88 字节样本 | 记录系统版本与应用场景 |
| 1 | `python3 tests/ikernel/test_location_metadata.py`；补充时序/去重用例 | `native-location` 全项 | 地图/导航应用落点、轨迹连续性 |
| 2 | 同上，加事件、授权、同步 selector 用例 | `native-location` 授权/后台/航向校准 | 后台定位、权限切换、指南针界面 |
| 3 | 按实现项增加 | 对应服务订阅 | 仅按真实应用请求验证 |

## 风险与停止条件

- 未确认的枚举和字段不能凭空赋值；如果阶段 0 无法收敛，相关字段保持默认值，并作为已知限制记录，不阻塞 P0 的时序/有效性修复。
- 后台定位改造受 Android 宿主前台服务与厂商电量策略影响；以设备实测判定，不以静态推断声称后台持续可用。
- 任何阶段发现原生协议与当前假设冲突，先更新对应分析文档和测试，再改代码；不为让探针通过而做应用判断。
