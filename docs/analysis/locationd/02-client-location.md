# clientLocation 156 字节定位记录逐字段布局

## 证据基础

- 固件版本：iPhone14,7，iOS 27.2.1（构建号 24B156）。
- 分析对象：
  - `/System/Library/Frameworks/CoreLocation.framework/CoreLocation`，dyld shared cache 基址 `0x1a7b82000`。
  - `/System/Library/Frameworks/_LocationEssentials.framework/_LocationEssentials`，类 `CLLocation`、`CLLocationInternal` 所在镜像。
  - `/usr/libexec/locationd`，同版本提取的 arm64e Mach-O。
- 以下结构布局直接来自 Objective-C 元数据中的类型编码与 ivar 偏移，并用 CLLocation getter、初始化方法、`-clientLocation`、`-jsonObject` 的反汇编交叉验证。
- 地址均沿用共享缓存或该独立 Mach-O 的未滑动虚拟地址；未做 KASLR 滑动。

## 结构体定义（sizeof = 156，4 字节对齐）

原始类型编码：

```text
{?="suitability"i"coordinate"{?="latitude"d"longitude"d}"horizontalAccuracy"d"altitude"d"verticalAccuracy"d"speed"d"speedAccuracy"d"course"d"courseAccuracy"d"timestamp"d"confidence"i"lifespan"d"type"i"rawCoordinate"{?="latitude"d"longitude"d}"rawCourse"d"floor"i"integrity"I"referenceFrame"i"rawReferenceFrame"i"signalEnvironmentType"i"ellipsoidalAltitude"d"fromSimulationController"B}
```

```c
#include <stdint.h>
#include <stddef.h>

typedef struct {
    double latitude;
    double longitude;
} CLLocationCoordinate2D;

typedef struct __attribute__((packed, aligned(4))) {
    int32_t  suitability;              /* offset 0x00 */
    CLLocationCoordinate2D coordinate; /* offset 0x04, 16 bytes */
    double   horizontalAccuracy;       /* offset 0x14 */
    double   altitude;                 /* offset 0x1C */
    double   verticalAccuracy;         /* offset 0x24 */
    double   speed;                    /* offset 0x2C */
    double   speedAccuracy;            /* offset 0x34 */
    double   course;                   /* offset 0x3C */
    double   courseAccuracy;           /* offset 0x44 */
    double   timestamp;                /* offset 0x4C */
    int32_t  confidence;               /* offset 0x54 */
    double   lifespan;                 /* offset 0x58 */
    int32_t  type;                     /* offset 0x60 */
    CLLocationCoordinate2D rawCoordinate; /* offset 0x64, 16 bytes */
    double   rawCourse;                /* offset 0x74 */
    int32_t  floor;                    /* offset 0x7C */
    uint32_t integrity;                /* offset 0x80 */
    int32_t  referenceFrame;           /* offset 0x84 */
    int32_t  rawReferenceFrame;        /* offset 0x88 */
    int32_t  signalEnvironmentType;    /* offset 0x8C */
    double   ellipsoidalAltitude;      /* offset 0x90 */
    uint8_t  fromSimulationController; /* offset 0x98 */
    uint8_t  _reserved[3];             /* offset 0x99-0x9B */
} CLClientLocationRaw;

_Static_assert(_Alignof(CLClientLocationRaw) == 4, "alignment");
_Static_assert(sizeof(CLClientLocationRaw) == 156, "size");
_Static_assert(offsetof(CLClientLocationRaw, suitability) == 0x00, "suitability");
_Static_assert(offsetof(CLClientLocationRaw, coordinate) == 0x04, "coordinate");
_Static_assert(offsetof(CLClientLocationRaw, horizontalAccuracy) == 0x14, "horizontalAccuracy");
_Static_assert(offsetof(CLClientLocationRaw, altitude) == 0x1C, "altitude");
_Static_assert(offsetof(CLClientLocationRaw, verticalAccuracy) == 0x24, "verticalAccuracy");
_Static_assert(offsetof(CLClientLocationRaw, speed) == 0x2C, "speed");
_Static_assert(offsetof(CLClientLocationRaw, speedAccuracy) == 0x34, "speedAccuracy");
_Static_assert(offsetof(CLClientLocationRaw, course) == 0x3C, "course");
_Static_assert(offsetof(CLClientLocationRaw, courseAccuracy) == 0x44, "courseAccuracy");
_Static_assert(offsetof(CLClientLocationRaw, timestamp) == 0x4C, "timestamp");
_Static_assert(offsetof(CLClientLocationRaw, confidence) == 0x54, "confidence");
_Static_assert(offsetof(CLClientLocationRaw, lifespan) == 0x58, "lifespan");
_Static_assert(offsetof(CLClientLocationRaw, type) == 0x60, "type");
_Static_assert(offsetof(CLClientLocationRaw, rawCoordinate) == 0x64, "rawCoordinate");
_Static_assert(offsetof(CLClientLocationRaw, rawCourse) == 0x74, "rawCourse");
_Static_assert(offsetof(CLClientLocationRaw, floor) == 0x7C, "floor");
_Static_assert(offsetof(CLClientLocationRaw, integrity) == 0x80, "integrity");
_Static_assert(offsetof(CLClientLocationRaw, referenceFrame) == 0x84, "referenceFrame");
_Static_assert(offsetof(CLClientLocationRaw, rawReferenceFrame) == 0x88, "rawReferenceFrame");
_Static_assert(offsetof(CLClientLocationRaw, signalEnvironmentType) == 0x8C, "signalEnvironmentType");
_Static_assert(offsetof(CLClientLocationRaw, ellipsoidalAltitude) == 0x90, "ellipsoidalAltitude");
_Static_assert(offsetof(CLClientLocationRaw, fromSimulationController) == 0x98, "fromSimulationController");
```

## 逐字节布局表

| 起始 | 结束 | 长度 | 原生字段名 | 推定类型 | 单位 | 语义 | 原生数据来源 | Android 对应来源 | 当前实现 | 差异 | 证据 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 0x00 | 0x03 | 4 | suitability | int32 | 枚举 | 定位结果适用性等级 | locationd 定位融合/来源策略 | 无 | 公开初始化器填 0xFFFF | 未映射 | CLLocationInternal 类型编码；`-jsonObject` 读 +0x00 |
| 0x04 | 0x0B | 8 | coordinate.latitude | double | 十进制度 | 处理后纬度 | locationd 融合/纠偏后的坐标 | fix[0] | 公开初始化器 | 需核对坐标系与纠偏 | `CLLocation coordinate` 读 internal+0x0C |
| 0x0C | 0x13 | 8 | coordinate.longitude | double | 十进制度 | 处理后经度 | 同上 | fix[1] | 公开初始化器 | 同上 | 同上 |
| 0x14 | 0x1B | 8 | horizontalAccuracy | double | 米 | 水平精度半径 | locationd 融合输出 | fix[3] | 公开初始化器 | 无独立有效性标志；负值语义待核对 | `horizontalAccuracy` 读 internal+0x1C |
| 0x1C | 0x23 | 8 | altitude | double | 米 | 海拔 | locationd/气压/GNSS | fix[2] | 公开初始化器 | `getAltitude()` 的高度基准和缺测语义待核对 | `altitude` 读 internal+0x24 |
| 0x24 | 0x2B | 8 | verticalAccuracy | double | 米 | 垂直精度 | 同 altitude | fix[4] | 公开初始化器 | 无效值待核对 | `verticalAccuracy` 读 internal+0x2C |
| 0x2C | 0x33 | 8 | speed | double | m/s | 速度 | locationd | fix[7] | 公开初始化器 | 无效值语义待核对 | `speed` 读 internal+0x34 |
| 0x34 | 0x3B | 8 | speedAccuracy | double | m/s | 速度精度 | locationd | fix[8] | 公开初始化器 | 无 | `speedAccuracy` 读 internal+0x3C |
| 0x3C | 0x43 | 8 | course | double | 度 | 航向/行进方向 | locationd | fix[5] | 公开初始化器 | 无效值语义待核对 | `course` 读 internal+0x44 |
| 0x44 | 0x4B | 8 | courseAccuracy | double | 度 | 航向精度 | locationd | fix[6] | 公开初始化器 | 无 | `courseAccuracy` 读 internal+0x4C |
| 0x4C | 0x53 | 8 | timestamp | double | 秒，2001-01-01 UTC 基准（CFAbsoluteTime） | 定位时间 | locationd 定位事件时间 | fix[9] Unix 秒，经 NSDate 转换 | 公开初始化器 | 需核对时基与时钟源 | `timestamp` 读 internal+0x54；项目现有 2001 基准确认 |
| 0x54 | 0x57 | 4 | confidence | int32 | 枚举/整数 | 置信度 | locationd | 无 | 0 | 未映射 | `jsonObject` 读 +0x54；类型编码 |
| 0x58 | 0x5F | 8 | lifespan | double | 秒 | 定位记录有效寿命；公开初始化器为 -1.0 | locationd | 无 | -1.0 | 未映射 | `_initWithCoordinate...` 写 -1.0；`jsonObject` 读 +0x58 |
| 0x60 | 0x63 | 4 | type | int32 | 枚举 | 定位来源/类型（类型 3 被识别为外部配件） | locationd/外部配件 | fix[10]/fix[11] 仅在初始化时影响模拟/配件标志 | 公开初始化器固定 0 | 未映射 sourceCode；外部配件 type 未设置 | CLLocation `sourceInformation`/`jsonObject` 检查 type==3 |
| 0x64 | 0x6B | 8 | rawCoordinate.latitude | double | 十进制度 | 融合/纠偏前原始纬度 | locationd 原始定位 | fix[0]（当前人工写回） | 赋 fix.coordinate | 当前将处理后坐标同时写入 raw | `rawCoordinate` 读 internal+0x6C |
| 0x6C | 0x73 | 8 | rawCoordinate.longitude | double | 十进制度 | 原始经度 | locationd | fix[1] | 赋 fix.coordinate | 与常规坐标使用同一采样 | `rawCoordinate` 读 internal+0x74 |
| 0x74 | 0x7B | 8 | rawCourse | double | 度 | 原始航向；公开初始化器为 -1.0 | locationd | 无 | -1.0 | 未填充 | 公开初始化器常量 -1.0；类型编码 |
| 0x7C | 0x7F | 4 | floor | int32 | 楼层 | 楼层号；0x7FFFFFFF 表示未知 | locationd | 无 | 公开初始化器 0x7FFFFFFF | 未填充 | `floor` getter 对 0x7FFFFFFF 返回 nil |
| 0x80 | 0x83 | 4 | integrity | uint32 | 枚举 | 完整性等级（日志出现 Low/Medium/High） | locationd | 无 | 0 | 未映射 | CLLocation `integrity` 读 internal+0x88 |
| 0x84 | 0x87 | 4 | referenceFrame | int32 | 枚举 | 处理后坐标参考系 | locationd | 无 | 0 | 未设置 | `referenceFrame` 读 internal+0x8C；`setReferenceFrame` 写同一位置 |
| 0x88 | 0x8B | 4 | rawReferenceFrame | int32 | 枚举 | 原始坐标参考系 | locationd | 无 | 0 | 未设置 | `jsonObject` 读 +0x88 |
| 0x8C | 0x8F | 4 | signalEnvironmentType | int32 | 枚举 | 信号环境类型（室内/室外等，待确认映射） | locationd | 无 | 0 | 未设置 | `signalEnvironmentType` 读 internal+0x94 |
| 0x90 | 0x97 | 8 | ellipsoidalAltitude | double | 米 | 椭球高度（WGS-84 椭球面） | locationd/GNSS | `getAltitude()` 是候选来源 | 默认 0.0 | 核对高度基准和 `hasAltitude()` 后再映射 | `ellipsoidalAltitude` 读 internal+0x98 |
| 0x98 | 0x98 | 1 | fromSimulationController | uint8/bool | 布尔 | 是否来自模拟控制器 | locationd | fix[10] isMock | 公开 sourceInfo 模拟布尔 | 已有映射 | 类型编码 B；`sourceInformation` 读 internal+0xA0 |
| 0x99 | 0x9B | 3 | _reserved | uint8[3] | - | 对齐/保留，公开初始化器清零 | 未发现写入点 | 无 | 清零（由初始化器） | 待核对 locationd 是否写入 | 类型编码以 B 收尾，总长 156，编译器尾部填充 |

## 已确认的读写路径

### 读取侧（CoreLocation / _LocationEssentials）

- `CLLocation` 通过 `_internal` 持有 `CLLocationInternal`；`CLLocationInternal` 的 `fLocation` ivar 位于对象 +8，长度 156。
- `- (CLClientLocation)clientLocation`（`_LocationEssentials` `0x1b2047554`）将 `fLocation` 的 156 字节整体复制到返回值。
- 各 getter 均按上表偏移读取，证明字段顺序与宽度：
  - `coordinate`：latitude `+0x04`，longitude `+0x0C`。
  - `rawCoordinate`：latitude `+0x64`，longitude `+0x6C`。
  - `timestamp`：`+0x4C`。
  - `horizontalAccuracy`：`+0x14`。
  - `speed` `+0x2C`、`speedAccuracy` `+0x34`、`course` `+0x3C`、`courseAccuracy` `+0x44`。
  - `rawCourse` `+0x74`。
  - `floor` `+0x7C`；等于 `0x7FFFFFFF` 时返回 nil。
  - `integrity` `+0x80`、`referenceFrame` `+0x84`、`signalEnvironmentType` `+0x8C`、`ellipsoidalAltitude` `+0x90`。
  - `type` `+0x60`。
  - `sourceInformation` 读取 `+0x98`（模拟标记）和 `type == 3`（外部配件标记）。
- `- (id)jsonObject`（`0x1b2064440`）导出 suitability、latitude、longitude、horizontalAccuracy、altitude、verticalAccuracy、speed、course、courseAccuracy、timestamp、confidence、lifespan、type、rawLatitude、rawLongitude、referenceFrame、rawReferenceFrame、signalEnvironment、ellipsoidalAltitude、isSoftwareSimulated、isFromExternalAccessory。它不导出 speedAccuracy、rawCourse、floor、integrity。

### 构造侧

固件在 `0x1b20473e0–3e4` 写 lifespan，在 `0x1b2048ba4–bac` 写 fTrustedTimestamp。两处立即数 `-0x4010000000000000` 的 64 位位型为 `0xbff0000000000000`，按 double 解释为 −1.0。模拟器公开构造器的 lifespan 见[动态对照](09-simulator.md)。

- `CLLocationInternal -initWithClientLocation:`（`0x1b2048b28`）：
  - 将 156 字节整体复制到 internal+8；
  - 其余扩展 ivar 清零；
  - `fTrustedTimestamp`（internal+0xB8）设为 `-1.0`；
  - `fRawHorizontalAccuracy`（+0xD8）= 源 `+0x14`；`fRawAltitude`（+0xE0）= 源 `+0x1C`；`fRawVerticalAccuracy`（+0xE8）= 源 `+0x24`；`fRawCourseAccuracy`（+0xF0）= 源 `+0x44`；
  - `fGnssOdometerInfo`（+0x110）= 0。
- 公开 `initWithCoordinate:altitude:horizontalAccuracy:verticalAccuracy:course:courseAccuracy:speed:speedAccuracy:timestamp:sourceInfo:` 走 `0x1b204733c` 的私有初始化器，默认值为：
  - suitability `0xFFFF`、confidence 0、lifespan `-1.0`、type 0；
  - rawCoordinate (0,0)、rawCourse `-1.0`；
  - floor `0x7FFFFFFF`、integrity 0、referenceFrame 0、rawReferenceFrame 0；
  - signalEnvironmentType 0、ellipsoidalAltitude 0；
  - fromSimulationController 取 `sourceInfo.isSimulatedBySoftware`；
  - 保留字节清零。
- 公开入口 `0x1b2064310–4320` 将 type、referenceFrame 设为 0，传递 sourceInfo。`0x1b20473b0` 读取 isSimulatedBySoftware，`0x1b2047414` 写入模拟标记。反向读取 `0x1b2048f70–7c` 用 type 等于 3 判断外部配件，公开入口无法通过 sourceInfo 单独设置此值。
- `altitude` 和 `ellipsoidalAltitude` 分别读取内部对象偏移 0x24 和 0x98（`0x1b2048f24/8f30`）。`isAltitudeWgs84Available`（`0x1b206481c`）还要求垂直精度非负、内部对象偏移 0xB0 的引用非空且 undulationModel 不等于 −1。`altitudeWgs84`（`0x1b2064860–488c`）可用时返回 altitude 加 undulation，否则返回 altitude。不能用这个方法验证记录中的 ellipsoidalAltitude。
- 私有初始化器 `initWithCoordinate:rawCoordinate:course:rawCourse:courseAccuracy:speed:speedAccuracy:altitude:timestamp:horizontalAccuracy:verticalAccuracy:type:referenceFrame:` 存在，可一次填写原始/处理后坐标、原始航向、type、referenceFrame。项目当前未使用。

### 异步投递侧

- `CLLocationManager -onClientEventLocation:forceMapMatching:type:`（CoreLocation `0x1a7b8e020`）接收 `NSArray`，取 `lastObject` 并调用 `clientLocation` 获取 156 字节记录，再构造 `CLLocation`。
- `CLLocationUpdater` 的 Locations 解码路径（`_LocationEssentials 0x1b20498dc`）读取 `LocationCount`、`Locations`、`LocationsPrivate`、`CoarseMetaData`：
  - `Locations` 长度必须等于 count × 156；
  - `LocationsPrivate` 长度必须等于 count × 608（0x260）；
  - 项目当前只发送 156 字节的 `Locations`，没有 `LocationsPrivate`。

## 枚举和无效值（当前确认程度）

| 项 | 当前状态 | 依据 |
| --- | --- | --- |
| suitability 默认 0xFFFF | 已确认 | 公开私有初始化器写 0xFFFF；locationd 有 `Received unhandled client location suitability: %d` 日志，但具体枚举值未还原 |
| type 3 = 外部配件 | 已确认 | `sourceInformation`/`jsonObject` 用 type==3 |
| type 其他取值 | 未确认 | 固件中存在 `CLLocationType` 与日志，但映射尚未从代码中确认 |
| integrity 分级 | 高可信推断 | 日志出现 Low/Medium/High 与 invalid/medium，具体数值未确认 |
| referenceFrame / rawReferenceFrame | 未确认 | 存在 `CLClientLocationReferenceFrame` 类型和 `Location dropped due to referenceFrame` 日志；数值映射待查 |
| signalEnvironmentType | 未确认 | 存在 `CLSignalEnvironmentProvider` 和 protobuf 转换，数值表待查 |
| confidence | 未确认 | 有 `%d` 日志和 protobuf 字段，无枚举映射证据 |
| 无效值约定 | 部分确认 | 公开初始化器用 rawCoordinate=(0,0)、rawCourse=-1.0、floor=0x7FFFFFFF；其余字段的禁止值需继续核对 locationd 生产端 |
| 时间基准 | 已确认 | CLLocation 公开 timestamp 为 CFAbsoluteTime（2001-01-01 UTC 秒）；项目已按此转换 |

## 当前实现对照摘要

项目 `guest/runtime-services/location/service.m`：

- 正式实现使用 `packed` 的 `prefix[100] + rawCoordinate + suffix[40]`。参考结构中 `packed` 限制成员间填充，`aligned(4)` 指定整体对齐。偏移均相对于记录起点。
- 公开初始化器先构造位置、精度、速度、航向、时间和来源信息。未显式赋值的私有字段沿用初始化器结果。楼层未知等缺省值可以是有效表达。
- 随后手工写 `record.rawCoordinate = fix.coordinate`，把 WGS-84 采样同时写入原始坐标；这只覆盖 rawCoordinate 两个 double，没有覆盖 rawCourse、rawReferenceFrame。
- `fix[12]` 的来源编号未直接映射到 `type`。`fix[10]`、`fix[11]` 已传给 `CLLocationSourceInformation`。配件标记需核对序列化记录和客户端重建结果。
- XPC 消息只发 `@{"LocationCount": @1, "Locations": recordData}`，没有 `LocationsPrivate`、`CoarseMetaData` 或 diagnostics 键。

## 待动态验证项

1. 公开初始化器默认 type=0、suitability=0xFFFF、rawCoordinate=(0,0) 在真实应用中的表现，以及系统是否会在上层使用 rawCoordinate 做地图匹配。
2. CLLocationManager 在接收到 status/type 组合后的过滤和重新赋值行为，需要结合 locationd 与 CoreLocation 反汇编继续确认。
3. 各枚举的数值映射（type、suitability、integrity、referenceFrame、signalEnvironmentType、confidence）需继续在 locationd 生产端和 protobuf 转换中取证。
