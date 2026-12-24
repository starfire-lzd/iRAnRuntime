# 坐标系、rawCoordinate 与地理区域纠偏

## 证据基础

- 固件：iPhone14,7，iOS 27.2.1（24B156）。
- 镜像：`CoreLocation.framework/CoreLocation`（共享缓存基址 `0x1a7b82000`）、`_LocationEssentials.framework/_LocationEssentials`、`/usr/libexec/locationd`、`MapKit.framework/MapKit`。
- 方法地址为共享缓存或独立 Mach-O 的未滑动虚拟地址；符号名来自 Objective-C 元数据、C++ 字符串和 locationd 的符号/日志。

## 结论摘要

1. CoreLocation 的常规 `CLLocation.coordinate` 是 WGS-84 经纬度；原生固件在 GNSS、ECEF/LLA 转换、高度转换和位置注入路径中明确以 WGS-84 为基准。
2. `rawCoordinate` 位于 `0x64`，占 16 字节。公开初始化器将其设为 `(0,0)`。流式输入分别判断原始经纬度是否存在，其他来源的赋值条件尚待核实。
3. 中国区域偏移不是 CoreLocation 通用坐标 getter 的行为。固件中与 GCJ-02/中国偏移有关的逻辑集中在 locationd 的特定来源与地图匹配、出行片段处理，以及 MapKit 的显示层；普通 WGS-84 定位记录不在 `coordinate` 上统一叠加偏移。
4. `referenceFrame` / `rawReferenceFrame` 是显式的参考系字段，但当前固件未找到可直接对应的枚举名到数值映射；只能确认字段存在、会被写入、并在部分路径参与丢弃判断，数值含义列为未确认。
5. 当前服务将同一份获准交付的坐标写入两个字段。该策略可维持现有地图落点，不能据此推定存在独立的处理前定位解。

## 常规坐标与高度基准

已确认：

- `CLLocation -coordinate`（`0x1b2048a44`）读取内部结构偏移 `0x04`（latitude）与 `0x0c`（longitude）。这是 156 字节记录中的 `coordinate` 字段，不经过任何坐标变换。
- `CLLocation -rawCoordinate`（`0x1b2048fe4`）读取偏移 `0x64` 与 `0x6c`，与常规坐标读取路径完全分离。
- locationd 日志与辅助函数明确以 WGS-84 描述经纬度：`Require WGS84 coordinates for injection`、`altWgs84`、`convertAltitudeMslToWgs84`、`convertAltitudeWgs84ToMsl`、`gnss::util::convertLlaToEcefArray`。这些函数处理的是 GNSS/气压高度与位置注入，不涉及 GCJ-02。
- `CLLocation` 同时暴露 `altitude`（偏移 `0x1c`）与 `ellipsoidalAltitude`（偏移 `0x90`）。locationd 有 `convertAltitudeMslToWgs84` / `convertAltitudeWgs84ToMsl` 与 `altWGS84` 日志，说明系统显式区分正高（MSL）与椭球高（WGS-84）。普通 `altitude` 常规为 MSL，`ellipsoidalAltitude` 为椭球高；具体每条记录的高度基准取决于来源，定位记录本身没有单独的高度基准字段。

高可信推断：

- 普通应用通过 `CLLocation.coordinate` 取得的经纬度即 WGS-84；地图显示层的偏移不得反向作为协议定义。MapKit 中存在 `gcj02` 字符串及 `Maps shifting location` 日志，位于显示/地图匹配层，证明偏移发生在地图应用层而非 CoreLocation 的通用 getter。

## rawCoordinate 的原生语义

### 字段与访问

| 项目 | 证据 |
| --- | --- |
| 结构位置 | `CLLocationInternal` 类型编码中 `rawCoordinate` 在 `type` 之后，偏移 `0x64`，两个 double，共 16 字节 |
| 读取 | `CLLocation -rawCoordinate` `0x1b2048fe4` 读取 `[internal+0x6c]` / `[internal+0x74]` |
| 写入入口 | `CLLocation -clientLocation` `0x1b2047554` 整体复制 156 字节；`initWithClientLocation:` `0x1b2048b28` 复制完整结构，因此原生 locationd 填入的 raw 字段可原样到达客户端 |
| 归档 | `CLLocation -encodeWithCoder:` `0x1b2049378` 单独编码 raw 字段；`_LocationEssentials` 中存在 `kCLLocationCodingKeyRawReferenceFrame`，说明原始坐标及其参考系是独立持久化维度 |
| 公开初始化器 | `_initWithCoordinate...` `0x1b204733c` 将偏移 `0x64` 的 rawCoordinate 置为 `(0,0)`，rawCourse 置为 `-1.0`（默认模板位于 `0x1b206702c`） |
| 原生日志 | `CLLocation -jsonObject` `0x1b2064440` 以 `rawLatitude` / `rawLongitude` 单独输出，与 `latitude` / `longitude` 并列 |

### 生产方式

已确认：

- `CLStreamedLocationInternal::mergeIntoDaemonLocation:`（`0x100bf89d8`）分别在 `0x100bf89f0`、`0x100bf8a08` 检查原始纬度和经度是否存在，在 `0x100bf8a00`、`0x100bf8a18` 写入 `0x64`、`0x6c`。缺失分量保留目标记录原值。该方法在 `0x100bf8a24` 返回，期间未写 rawCourse 或 rawReferenceFrame。
- 这说明原生协议中的 raw 坐标是"来源提供的可选原始值"，不是由 `coordinate` 自动派生。
- `CLLocation` 的公开初始化路径只用常规经纬度构造记录，不给 raw 字段赋值，因此这类对象发送到原生客户端时 raw 为 `(0,0)`。这是现有兼容性问题的结构性原因：读取公开 `coordinate` 的客户端正常，读取 `rawCoordinate` 或依赖 raw 私有字段的客户端会得到零值。

高可信推断：

- 对于由 locationd 融合/处理后的记录，`coordinate` 是融合或处理后的坐标，`rawCoordinate` 是进入处理前的原始坐标；二者在无变换的普通 GNSS 记录上可能数值相同，但协议不保证始终相同。
- 在已核对的 `mergeIntoDaemonLocation:` 路径，缺少相应输入时跳过该轴的写入。最终值取决于目标记录的初始内容及后续处理。

尚未确认：

- 各定位来源（GNSS、Wi-Fi、蜂窝、网络、融合、配件、模拟）分别是否填充 raw 字段，以及填充时机；需要逐来源反汇编确认。当前只在流式位置合并路径取得直接写入证据。
- referenceFrame / rawReferenceFrame 的具体枚举值，以及 raw 与 coordinate 参考系不一致时的处理策略。

## 中国区域纠偏相关逻辑

### 已确认存在的代码路径

| 位置 | 证据 | 归属 |
| --- | --- | --- |
| locationd | `CLPlatformInfo::isDeviceChinaSKU()`、`isChinaSKU: true` | 设备 SKU 判定 |
| locationd | `isLocationShiftEnabled`、`isLocationShiftRequiredForCoordinate:` | 偏移开关与坐标区域判定 |
| locationd | `CLGnssController::updateDeviceForChinaRegion()` | GNSS 控制器的区域更新 |
| locationd | `CLAccessoryUtils::isShiftingSupported`、`CLAccessoryChinaShiftedDataProcessor::handleShiftedAccessoryData` | 外部配件坐标处理 |
| locationd | `CLGpsOdometryRhythmicMapMatched::isChinaShiftRequired`、`CLMM applyChinaShift() returned false` | 地图匹配路径 |
| locationd / CoreLocation | `CLTripSegmentUtilities::applyChinaShiftIfRequired`、`CLTSP,china shift,locCount,shiftCount,failed` | 出行片段处理 |
| MapKit | `gcj02`、`Maps shifting location`、`[MK] ... Needs shifting` | 地图显示层 |

### 结论与边界

- 已确认：CoreLocation 的通用 `coordinate` / `rawCoordinate` getter 没有内联的 GCJ-02 变换；`CoreLocation` 镜像不存在 `gcj02` 字符串，而 `MapKit` 存在。不能把地图显示偏移当作定位协议的一部分。
- 已确认：locationd 中存在有条件的中国偏移代码，触发点包括设备 SKU/区域判定、地图匹配与出行片段、配件坐标。它们不是对所有位置的无条件统一变换。
- 高可信推断：这些路径用于把特定来源的偏移坐标还原/转换到 WGS-84，或在离开 locationd 前对某些派生结果做补偿；不能据此推导出"普通应用定位需要 GCJ-02"。
- 尚未确认：触发条件是否依赖系统地区、语言、SIM 卡、运营商、系统设置，以及精确定位/模糊定位对这些路径的具体影响。固件只直接证明 SKU 与坐标区域判定函数存在，没有足够证据把语言、SIM 卡列为已确认条件。
- 尚未确认：配件路径与地图匹配路径分别的输入/输出坐标系，以及 `referenceFrame` 数值与区域偏移之间的对应关系；需要针对 `CLAccessoryChinaShiftedDataProcessor`、`CLMM applyChinaShift` 与 `CLTSP` 的具体调用点做进一步反汇编。

## 精确定位与模糊定位

- 已确认 `CLClientLocationRecord` 结构中没有单独的"模糊"标志位；精度缩减由 locationd 侧对坐标/精度做处理后下发，而不是 CoreLocation 再做一次变换。
- 当前固件确认 locationd 存在 `getPrecisionPermissionForBundleID:`、`reduceAccuracy:withReply:` 等权限/精度接口（见 `03-xpc-protocol.md`）。它们会影响下发结果的精度，但没有证据表明它们改变 `rawCoordinate` 的坐标系语义。
- 尚未确认：模糊定位下 `rawCoordinate` 是否仍保留原始精确值，还是与 `coordinate` 一起被模糊化；需要动态对比精确/模糊权限下的同一记录。

## 与前向实现的对应建议

- Android 侧继续以 WGS-84 向 LocationService 提供经纬度，不引入 GCJ-02/BD-09。
- `coordinate` 保持为 Android 定位采样/融合后的 WGS-84 值。
- 当前兼容基线保留 `record.rawCoordinate = fix.coordinate`。真实应用和 `native-location` 的 raw-coordinate 断言依赖二者一致；在没有独立原始解来源时，不能直接移除复制并退回 `(0,0)`，否则会把现有可用的 raw 读取重新变成零值。该复制是兼容取舍，不表示原生语义等同于“始终复制”。
- 只有同一采样具有可靠的独立原始解且授权允许时，才分别交付两组坐标。`rawCourse` 与 `rawReferenceFrame` 的赋值条件分别验证。尚无证据要求它们与原始经纬度一起更新。精度受限时，原始字段也应遵守同一授权范围。
- 不实现中国地图应用专用偏移；若未来接入需要区域偏移的数据源，应在数据源适配器明确标注参考系，而不是修改通用 LocationService。

## 未决验证方案

1. 动态获取 locationd 下发的一批真实 156 字节记录，比较 `coordinate` 与 `rawCoordinate`，覆盖 GNSS、Wi-Fi、蜂窝、融合、配件与模拟来源。
2. 在精确/模糊权限切换下对比同一时间段的 `coordinate`、`rawCoordinate` 与精度字段。
3. 通过 `CLLocation -encodeWithCoder:` 归档再解档，确认 raw 字段及 `rawReferenceFrame` 的保真度。
4. 若需确认中国偏移触发条件，静态追踪 `isLocationShiftRequiredForCoordinate:` 的调用者，并动态对比不同 SKU/区域设置下同一位置来源的记录。
