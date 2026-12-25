# CoreLocation 原生协议分析

本目录是对 24B156 固件中 `locationd`、`CoreLocation.framework` 及相关私有框架的静态分析，目标是还原原生定位服务向应用交付数据的协议、结构和行为，并与 AndroidRuntime 现有 LocationService 逐项对照。

分析对象为 iPhone14,7、iOS 27.2.1（24B156）的原始 IPSW 提取物和同版本 dyld shared cache。证据来自 Objective-C 元数据、类型编码、字符串、未滑动虚拟地址处的反汇编和 launchd.plist。动态对照采用 iPhone 14 模拟器 iOS 27.2（24B8117）。模拟器记录长 176 字节，固件记录长 156 字节，两者按字段名比较。

## 文档索引

[LocationService 实现说明](../../../guest/runtime-services/location/README.md) · [设备验证](../../testing.md#原生-corelocation-设备验证) · [真机对照待办](../../todo.md#corelocation-真机协议对照)

| 文档 | 内容 |
| --- | --- |
| [01-architecture.md](01-architecture.md) | locationd、CoreLocation、_LocationEssentials、LocationSupport、CoreMotion、MapKit 等组件的职责、依赖和数据流 |
| [02-client-location.md](02-client-location.md) | 156 字节 clientLocation 记录的逐字节布局、C 结构、字段语义、构造/读取路径和当前实现对照 |
| [03-xpc-protocol.md](03-xpc-protocol.md) | Mach 服务、XPC 信封、registration/synchronous 消息、订阅键、事件和当前支持情况 |
| [04-coordinate.md](04-coordinate.md) | WGS-84、rawCoordinate 语义、referenceFrame、精/模糊定位和中国区域偏移的归属 |
| [05-heading-motion.md](05-heading-motion.md) | 88 字节 CLHeading 记录、磁/真航向、屏幕方向、罗盘校准消息和 CoreMotion 边界 |
| [06-authorization-lifecycle.md](06-authorization-lifecycle.md) | 授权上下文、TCC/RunningBoard/SpringBoard 交互、后台定位、断言和项目授权映射 |
| [07-implementation-gaps.md](07-implementation-gaps.md) | G01–G16 差异清单，按 P0/P1/P2 分级，含原生证据、首次差异位置、影响和回归方式 |
| [08-implementation-plan.md](08-implementation-plan.md) | 四阶段实施方案、验收标准和验证矩阵 |
| [09-simulator.md](09-simulator.md) | 两地定点、移动轨迹、缓存、授权与记录布局对照 |
| [10-device.md](10-device.md) | 真机采集矩阵、授权切换、缓存字段比较和后台撤权联验 |

辅助工具和提取产物在 `build/locationd-analysis/`：

- `dsc.py`：解析 dyld shared cache 的镜像、导出、类、方法和段，并提取可反汇编的 Mach-O。
- `objcdump.py`：解析当前缓存的 ObjC 类、方法列表、ivar 和类型编码（包含共享缓存 relative method list）。
- `firmware/`：同版本提取的 locationd、locationaccessstored、locationpushd、runningboardd。
- `images/`：从共享缓存提取的 CoreLocation、_LocationEssentials、LocationSupport、CoreMotion、MapKit、LocationAuthorization* 等镜像和反汇编结果。

## 关键发现

### 156 字节定位记录

1. `CLLocationInternal` 的 `fLocation` 是 156 字节、4 字节对齐的 `CLDaemonLocation`，字段顺序与类型编码完整吻合：`suitability`(0x00, int32)、`coordinate`(0x04, 两个 double)、`horizontalAccuracy`(0x14)、`altitude`(0x1C)、`verticalAccuracy`(0x24)、`speed`(0x2C)、`speedAccuracy`(0x34)、`course`(0x3C)、`courseAccuracy`(0x44)、`timestamp`(0x4C)、`confidence`(0x54, int32)、`lifespan`(0x58)、`type`(0x60, int32)、`rawCoordinate`(0x64, 两个 double)、`rawCourse`(0x74)、`floor`(0x7C, int32)、`integrity`(0x80, uint32)、`referenceFrame`(0x84, int32)、`rawReferenceFrame`(0x88, int32)、`signalEnvironmentType`(0x8C, int32)、`ellipsoidalAltitude`(0x90)、`fromSimulationController`(0x98, bool)，0x99–0x9B 为保留/未知。
2. 公开 `CLLocation` 构造器把这些字段初始化为：`suitability=0xFFFF`、`confidence=0`、`lifespan=-1.0`、`type=0`、`rawCoordinate=(0,0)`、`rawCourse=-1.0`、`floor=0x7FFFFFFF`、`integrity=0`、`referenceFrame=rawReferenceFrame=signalEnvironmentType=0`、`ellipsoidalAltitude=0`，模拟标记取 sourceInformation，其余清零。项目用该公开构造器生成记录，因此只显式对齐了常规坐标和时间/精度/速度/航向，其他字段保持这些默认值。
3. `CLLocation -clientLocation`（`0x1b2047554`）把 `CLLocationInternal` 内的 156 字节整块复制；`CLLocation -coordinate`（`0x1b2048a44`）、`-rawCoordinate`（`0x1b2048fe4`）、`-rawCourse`（`0x1b204ad0c`）分别读独立偏移。`-jsonObject` 的键与偏移一一对应，可交叉校验字段位置。
4. `CLStreamedLocationInternal` 的流式合并路径分别按条件写入 `rawCoordinate` 两个分量。公开初始化器将其置为 `(0,0)`。其他来源的赋值条件和消费端处理仍待核对。
5. 项目将 `coordinate` 复制到 `rawCoordinate`，保留当前地图定位及探针基线。没有证据要求同时改写 `rawCourse` 和 `rawReferenceFrame`。

### 协议与行为

1. launchd.plist 中 `com.apple.locationd` 声明了 registration、synchronous、simulation、spi、diagnostic、gathering、harvester、routine、smoother、eedhelper、pairedsync 等 Mach 服务，以及两项事件发布和 APNs/通知委托。项目只绑定 registration 与 synchronous，这与当前应用路径对应，但不覆盖其他原生服务。
2. registration 下的 `kCLConnectionMessageLocation` 携带 `LocationCount` 与 `Locations`（count 条 156 字节记录）；项目只发这两个键，未发 `LocationsPrivate`、`CoarseMetaData`、diagnostics，也未实现 Error、LocationUnavailable、Interrupted 等事件。CoreLocation 的 `CLLocationManager` 事件处理收到的是对象数组，经 `clientLocation` 取 156 字节记录。
3. synchronous 服务是 NSXPC 接口。locationd 的 `CLInternalService` 声明了定位、开关、授权、精确定位、incidental use、地面高度、时区、授权设置、内部状态等一整套方法；项目 `synchronous.m` 只实现 `getLocationForBundleID:...replyBlock:`、`getLocationServicesEnabledWithReplyBlock:`、`getAuthorizationStatusForBundleID:...replyBlock:` 三个，且按 bundle 查询时忽略身份，返回全局状态。
4. Android FINE 和 COARSE 都映射为 WhenInUse（4）。授权范围和精度需要分别核对。PID 1 已检查后台模式声明，Guest 进程可运行与 Android 宿主能否继续采集是两个条件。
5. 航向校准提示与罗盘标定查询各有独立消息。CoreMotion 同步查询，locationd 从 `compass` 的 `compass-calibration` 属性取数。成功回复字典，缺数据回复 `CMErrorMessage=103`。
6. 中国区域偏移不发生在 CoreLocation 通用 `coordinate` getter。GCJ-02/中国偏移相关代码在 locationd 的特定来源/地图匹配/出行片段路径和 MapKit 显示层；普通 WGS-84 记录不统一叠加。项目不应引入 GCJ-02，也不应针对中国地图应用增加逻辑。
7. 88 字节 `CLHeading` 记录是 10 个 double（x、y、z、magneticHeading、trueHeading、accuracy、timestamp、temperature、magnitude、inclination）加两个 int32（calibration、headingMode）。项目结构体尺寸和常用偏移一致，但后五个字段恒为 0；磁航向真航向、屏幕方向和信息向量边界见 05 文档。

## 13 个验收问题速览

1. **156 字节逐字节归属**：0x00–0x9B 的每一段见 [02-client-location.md](02-client-location.md) 的逐字节表；0x99–0x9B 无字段类型编码，标为保留/未知。
2. **已与原生对齐的字段**：结构总长与对齐、`coordinate`、`horizontalAccuracy`、`altitude`、`verticalAccuracy`、`speed`、`speedAccuracy`、`course`、`courseAccuracy`、`timestamp`、`rawCoordinate` 的 16 字节位置和现有兼容复制；服务名、XPC 信封、三组订阅键、两个消息的字节长度、CFAbsoluteTime 时间基准。
3. **已确认的处理缺口**：负水平精度、时间倒退及重复采样未在更新缓存前统一筛选。私有字段采用公开初始化器默认值是否有误，需要结合来源和消费条件判定。
4. **尚无法确认**：各枚举数值（type 其余取值、suitability、integrity、confidence、referenceFrame/rawReferenceFrame、signalEnvironmentType）；各 provider 的 raw 生产条件；模糊定位是否模糊 raw；航向 calibration/headingMode 数值；76 字节校准数据剩余字段；航向校准提示的完整触发谓词；`interfaceAngle` 是加角还是旋转向量；动态环境下的真实时序行为。
5. **原始坐标**：原生 getter 和归档路径独立读取 `rawCoordinate`。流式合并时缺少输入会跳过相应字段，不能据此确定所有来源的最终值。
6. **常规坐标与原始坐标是否应始终相同**：不应。无变换的普通 GNSS 记录可能相同，但协议不保证；处理/融合/纠偏或来源不同的记录可以不同。项目当前在无独立原始解时复制 coordinate 是兼容取舍，不是原生语义。
7. **原生辅助定位信息**：locationd 向应用提供位置、航向及校准提示、区域/访问/显著变化/批量等事件，以及位置同步查询、授权/开关/精度状态、地面高度、时区等同步能力；大量内部数据（原始卫星、部分 GNSS 观测、融合中间量、private 结构）不直接面向普通公开客户端，或只在特定 entitlement/服务下可见。
8. **Android 当前采集信息的取舍**：定位、航向、授时/时间戳、模拟标记、精度/速度/航向/垂直精度可直接服务 156 字节记录；`sourceCode`（GPS/Network/Fused）应映射 type/source，外部配件标记对应 type=3；GNSS 卫星、测量值、时钟等当前没有消费者，不应继续作为必须协议数据扩面（G16）；运动传感器留在 MotionService。
9. **XPC 差异**：优先核对错误、不可用、中断、逐应用授权和同步查询。定位扩展键与校准消息需确认发送条件和消费者。
10. **罗盘校准**：LocationService 处理 registration 查询，MotionService 提供采样。CoreMotion 已查路径要求 `CMCompassCalibrationData` 值为版本 5、76 字节的设备标定数据。实时硬铁偏置不能代替该值。
11. **可直接由现有 Android 硬件能力解决的**：定位记录构造与有效性/去重、时间戳转换、航向三轴和航向精度（有传感器时）、模拟/配件来源标记、GNSS/网络/Fused 的基本精度信息、权限与前后台状态采集。
12. **需要新增或完善系统服务的**：per-bundle 授权上下文与 TCC/身份映射、后台定位和 RunningBoard/可见性生命周期、宿主定位指示状态、完整同步服务方法、按应用订阅的扩展协议（显著变化、区域、访问地点、Beacon、历史/批量），以及没有 Android 对应能力的传感器（如气压高度）或 CoreMotion 校准数据源。
13. **实施顺序**：阶段 0 固定基线，阶段 1 优先解决 G02、G03 的有效性与时序问题。阶段 2 按证据完善 G01、G04 和授权、后台、航向等 P1 项。阶段 3 按实际需求扩展。详见[实施与验收](08-implementation-plan.md)。

## 分析覆盖范围与限制

- 覆盖：156 字节记录与 88 字节航向记录的完整元数据/读取路径、locationd 的 provider 与 controller 结构、registration/synchronous 消息、授权/后台相关类与字符串、中国偏移的代码路径、项目 location/motion/board/running-board 实现和现有测试契约。
- 未覆盖或需动态验证：原生固定版本之外的其他固件；当前固件中未命名的私有字段语义；真实 IPC 线上抓包；真机上的定位行为、后台持续性和地图落点；各应用实际读取哪些私有字段。
- 结论分级：文档中用“已确认/高可信推断/尚未确认”区分证据强度。未确认部分不编造字段或数值，也不把静态分析当作真机验证。
