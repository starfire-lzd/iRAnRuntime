# 航向记录、罗盘校准与 CoreMotion 边界

## 证据基础

- 固件：iPhone14,7，iOS 27.2.1（24B156）。
- 镜像：`CoreLocation.framework/CoreLocation`（共享缓存基址 `0x1a7b82000`）、`CoreMotion.framework/CoreMotion`、`/usr/libexec/locationd`。
- 方法地址为未滑动虚拟地址。Objective-C 类/ivar/类型编码来自共享缓存与 locationd 元数据，字符串与日志来自镜像内容。

## 结论摘要

1. `CLHeading` 的内部记录是 88 字节，前 80 字节为 10 个 `double`，末尾 8 字节为两个 `int32`。当前项目 `CLClientHeadingRecord` 的总长度和常用字段偏移与原生一致。
2. 原生 `CLHeading` 不只用 7 个字段：`temperature`、`magnitude`、`inclination`、`calibration`、`headingMode` 都有独立存储和访问入口。项目把后五个字段位置命名为 `reserved` 与 `flags` 并恒填 0，这是尺寸对齐但语义未实现。
3. 磁航向、真航向、磁场三分量与屏幕方向在原生中分属不同处理层：磁场与设备姿态来自 CoreMotion/IOHID，locationd 的 `CLCompass` 计算并分发航向，`trueHeading` 依赖当前位置的地磁偏角，界面方向通过 `interfaceAngle` 施加到客户端订阅上。
4. CoreMotion 可同步查询 `kCLConnectionMessageCompassCalibrationData`。locationd 从设备读取标定数据，成功回复字典，失败回复 `kCLConnectionMessageError`。
5. 当前项目用 Android 旋转向量计算磁航向，再把 Android 的 `declination` 加到磁航向上得到真航向；原生由 locationd 的 `CLCompass` 与 `CLGeomagneticModelProvider` 按位置计算。两者数学目标一致，但项目没有输出 `CLHeading` 的全部字段，也没有发出原生罗盘校准提示。

## 88 字节 CLHeading 记录

### 结构定义

```c
#include <stdint.h>
#include <stddef.h>

typedef struct {
    double x;                    /* 0x00 */
    double y;                    /* 0x08 */
    double z;                    /* 0x10 */
    double magneticHeading;      /* 0x18 */
    double trueHeading;          /* 0x20 */
    double accuracy;             /* 0x28 */
    double timestamp;            /* 0x30 */
    double temperature;          /* 0x38 */
    double magnitude;            /* 0x40 */
    double inclination;          /* 0x48 */
    int32_t calibration;         /* 0x50 */
    int32_t headingMode;         /* 0x54 */
} CLHeadingRecord;

_Static_assert(sizeof(CLHeadingRecord) == 88, "heading size");
_Static_assert(offsetof(CLHeadingRecord, timestamp) == 0x30, "timestamp");
_Static_assert(offsetof(CLHeadingRecord, calibration) == 0x50, "calibration");
_Static_assert(offsetof(CLHeadingRecord, headingMode) == 0x54, "headingMode");
```

字段顺序、类型编码与 88 字节总长来自 `CoreLocation` 中 `CLHeadingInternal` 的 ivar `fHeading` 类型编码：

`{?="x"d"y"d"z"d"magneticHeading"d"trueHeading"d"accuracy"d"timestamp"d"temperature"d"magnitude"d"inclination"d"calibration"i"headingMode"i}`

`CLHeadingInternal` 在对象偏移 `+0x8` 处保存 `fHeading`；`CLHeadingInternal -initWithClientHeading:`（`0x1a7ba1378`）把传入的 88 字节记录复制到该位置，`CLHeading -initWithClientHeading:`（`0x1a7b90658`）构造同一记录。

### 字段表

| 起始偏移 | 结束偏移 | 长度 | 字段 | 类型 | 单位 | 语义 | 原生来源 | 项目对应 | 证据 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 0x00 | 0x07 | 8 | x | double | 微特斯拉 | 设备坐标系 X 轴磁场分量 | CoreMotion 校准后磁场 | Android 未校准磁场减硬铁偏置，或已校准磁场 | getter `0x1a7c4b9e4` 读 `[x8,#0x8]`（fHeading+0x00） |
| 0x08 | 0x0f | 8 | y | double | 同上 | Y 轴磁场分量 | 同上 | 同上 | getter `0x1a7c4b9f0` 读 `[x8,#0x10]` |
| 0x10 | 0x17 | 8 | z | double | 同上 | Z 轴磁场分量 | 同上 | 同上 | getter `0x1a7c4b9fc` 读 `[x8,#0x18]` |
| 0x18 | 0x1f | 8 | magneticHeading | double | 度 | 相对磁北的航向 | locationd CLCompass | 旋转向量方位角 + interfaceAngle | getter `0x1a7b9b4fc` 读 `[x8,#0x20]` |
| 0x20 | 0x27 | 8 | trueHeading | double | 度 | 相对真北的航向 | magneticHeading + 地磁偏角 | Android GeomagneticField 偏角 + interfaceAngle | getter `0x1a7b9b830` 读 `[x8,#0x28]` |
| 0x28 | 0x2f | 8 | accuracy | double | 度 | 航向不确定度 | 罗盘/姿态算法 | 旋转向量 accuracy 转度 | getter `0x1a7b909e4` 读 `[x8,#0x30]` |
| 0x30 | 0x37 | 8 | timestamp | double | 秒，2001-01-01 起 | 航向采样时间 | 设备运动时间戳 | Android 时间戳换算 | getter `0x1a7b9b508` 读 `[x8,#0x38]` |
| 0x38 | 0x3f | 8 | temperature | double | 未知 | 罗盘温度 | 传感器/校准器 | 恒 0 | 类型编码；无独立 getter 证据 |
| 0x40 | 0x47 | 8 | magnitude | double | 微特斯拉（高可信） | 磁场矢量和 | 由 x/y/z 计算 | 恒 0 | 类型编码；CoreMotion 日志含 magnitude |
| 0x48 | 0x4f | 8 | inclination | double | 度（高可信） | 磁倾角 | 地磁模型/罗盘 | 恒 0 | 类型编码；CoreMotion 日志含 inclination |
| 0x50 | 0x53 | 4 | calibration | int32 | 枚举 | 罗盘校准状态 | CoreMotion/locationd | 恒 0 | 类型编码，末尾 `i` |
| 0x54 | 0x57 | 4 | headingMode | int32 | 枚举 | 航向输出模式 | CoreMotion/locationd | 恒 0 | getter `0x1a7c4b9d8` `ldrsw x0,[x8,#0x5c]`（fHeading+0x54） |

已确认：结构偏移、类型和总长如上；前七个字段的 getter 偏移直接对应。

高可信推断：`temperature/magnitude/inclination` 属于罗盘校准/姿态算法；`calibration` 和 `headingMode` 由 CoreMotion/locationd 内部状态填充。

MapKit 的 `hasGeomagneticVector`（`0x1a7914bcc`）在 `0x1a7914be0/4bf0/4c10` 读取 x、y、z，任一分量非零即为真。Xcode 27.2 的 `CLHeading.h` 将分量单位定义为微特斯拉。该判据不表示校准已完成。尚未确认 calibration、headingMode 的枚举、temperature 的来源和单位、inclination 的物理含义。

### 归档与编码

- `CLHeading -encodeWithCoder:`（`0x1a7c4b6dc`）、`-initWithCoder:`（`0x1a7c4b528`）、`-copyWithZone:`（`0x1a7c4b868`）。
- 归档键包括 `kCLHeadingCodingKeyMagneticHeading`、`kCLHeadingCodingKeyTrueHeading`、`kCLHeadingCodingKeyHeadingMode`。
- 日志格式串：`magneticHeading %.2f trueHeading %.2f accuracy %.2f headingMode %d x %+.3f y %+.3f z %+.3f @ %@`，说明这些字段共同构成对外描述。

## 航向事件与校准提示

- `CLLocationManager -onClientEventHeading:`（`0x1a7b902e8`）处理 `kCLConnectionMessageHeading`。它取客户端内部状态，调用 helper（`0x1a7b90238`）取得 88 字节记录，再更新 delegate。helper 的 `x21+0x28` 复制源与 88 字节长度表明事件载荷就是上述结构。
- `CLLocationManager -onClientEventHeadingCalibration:`（`0x1a7bbc38c`）处理 `kCLConnectionMessageHeadingCalibration`。处理前检查连接状态和内部标志，再调用 helper（`0x1a80c0d60`）决定是否通知 delegate。
- 相关日志字段为 `CLClientShowHeadingCalibration`：`showHeadingCal`、`isHeadingCalibrated`、`isApplicationActive`、`isUpdatingHeading`。这说明校准提示不是随每次航向事件下发，而是受订阅状态、应用激活状态和校准状态共同约束。
- 项目 `guest/runtime-services/location/service.m` 没有构造或发送 `kCLConnectionMessageHeadingCalibration`、`kCLConnectionMessageHeadingUnavailable` 等消息；客户端只能收到航向数据，收不到原生校准交互。

## 磁航向、真航向与地磁模型

- locationd 中存在 `CLGeomagneticModelProvider`、`CLGeomagneticModelProviderDaemon`、`declinationCalc`，以及 `geomagnetic information calculated for <lat,lon,alt> ... declination ... inclination`、`declination calculation failed`、`geomagnetic model invalid near poles`、`new location authorization status for geomagnetic model` 等日志。这些信息由位置授权状态驱动。
- CoreMotion 日志也包含 `Received geomagnetic model, declination [deg]`，表明真航向的偏角计算是 CoreMotion/locationd 共享的地磁模型能力。
- `CLCompass7` 订阅 device motion service（字符串 `CLCompass7 requires deviceMotionService`，入口含 `onDeviceMotionServiceIohidEvent`）以及 `CLLocationProvider` 的位置通知；`CLCompass6` 消费磁力计数据 `onMagnetometerData`。这说明原生航向在 locationd 内合成：姿态与磁场来自 CoreMotion，偏角需要位置。
- 当前项目 `AndroidLocationBridge.java:340-346` 在每次定位回调里用 `GeomagneticField` 计算 `declination`；`AndroidLocationBridge.java:374-386` 用旋转向量得到 `north`、把 `declination` 加到航向、并附带 250 ms 内的未校准磁场与硬铁偏置。`service.m:124-150` 再减去偏置并打包 88 字节。
- 差异：项目只使用最后一次 Android 定位的偏角，没有按航向采样时刻或当前定位质量重新计算；没有地磁倾角和磁场强度输出；偏角在无定位时固定为 `-1`。原生由 locationd 模型根据位置和授权状态持续计算，且能识别极点附近模型无效。

### 屏幕方向

- `kCLConnectionMessageHeadingInterfaceAngleKey` 同时出现在 `CoreLocation` 与 `locationd`；CoreLocation 日志有 `Body updated: ... interfaceAngle = %.0f`；locationd 有 `CMBodyTransform ... interfaceAngle=...`。
- `CLLocationManager -setHeadingOrientation:`（`0x1a7bb6f00`）设置界面方向。项目 `service.m:216` 保存 `kCLConnectionMessageHeadingInterfaceAngleKey`，在 `service.m:133` 和 `service.m:142` 把角度加到 `magnetic` 与 `north` 上。
- 尚未确认：原生是对航向角直接加 `interfaceAngle`，还是通过 `CMBodyTransform` 旋转姿态四元数/磁场向量后重新投影；项目只对角度做了加法和取模。多数情况下二者等价，但屏幕旋转时磁场 x/y/z 分量和倾斜角是否跟随旋转需要动态验证。

## 罗盘校准消息

### 原生消息归属

- `kCLConnectionMessageCompassCalibrationData` 只出现在 `CoreMotion` 与 `locationd`，不在 `CoreLocation` 镜像。它不是 CoreLocation 公开头文件或通用客户端协议的消息。
- CoreMotion 在 `0x1a85cf818` 引用消息名，`0x1a85cf8a0` 调用 `sendMessage:withReplyClassesSync:`，`0x1a85cf8b4–8c4` 通过下标取回复字典的 `CMCompassCalibrationData`。在 `0x1a85cf90c` 读取数据首字节，`0x1a85cfa5c/64` 要求版本 5、长度 76。这个长度只描述字典中的二进制值。
- locationd 在 `0x10032a2a8–2d4` 注册处理器，表项 `0x1023fa5d0` 指向 `0x100c4e914`，经 `0x100c4ea30` 进入 `0x100c25f80`。成功时 `0x100c25fec–5ff8` 构建单键字典并调用 `sendReply`。取数为空时 `0x100c26000–6064` 回复 `kCLConnectionMessageError`，字典为 `{CMErrorMessage: 103}`。常量 `0x1024b9a88` 的绑定序号 71 指向 `NSConstantIntegerNumber`，值为 `0x67`。
- locationd 自身也可消费标定数据。`0x100eb1a48` 分支选择本地调用或同步消息，`0x100eb1b0c` 取同名键，`0x100eb1b34/40` 获取 CFData 长度和指针，`0x100eb1bdc/1be4` 检查版本 5 和 76 字节。该路径还读取 `EnableMagnetometerCoexistenceCompensation`。

### 设备来源和标定数据

`0x10091f400 → 0x10091eb84 → 0x10091eaf8` 经 IORegistry 查找 `compass` 服务，读取 `compass-calibration` 属性。处理函数复制数据，检查首字节及长度。对匹配的 76 字节数据，版本 5 清零区间 [2,7)，版本 6 清零 [2,10)（`0x10091f59c`、`0x10091f4a0`）。这两处是生产端清理逻辑。其他分支可直接返回副本，不能据此推断消费端支持版本 6。

版本 5 的解析路径为 `0x100eb1c14 → 0x100eeffac → 0x100eefc94 → 0x100eefcf8`。在 `0x100eefd18–2c` 复制前 61 字节，按相机执行器分支选择偏移 7、25 或 43。`0x101011ffc` 从所选位置读取六个小端有符号 16 位数，乘 0.01，前三项输出再除以 255。日志分别标为 VCM Delta 和 Rear camera offset。每组间距 18 字节，组内后 6 字节与末尾 [61,76) 的用途待核实。
- `CLWMCompassCalibration` 的方法签名中有 `r^{CompassCalibration=CcCCB[3f][3f][3f][3f]fffffffff}`，这是另一个（Workout 记录相关）路径上的 C 结构指针参数，按自然对齐约 92 字节；它不能直接当作 XPC 76 字节载荷的布局。两者关系尚未确认。

### 项目的实现

- `service.m` 对缺少 CPAS 的 `kCLConnectionMessageCompassCalibrationData` 回复 `kCLConnectionMessageError` 和数字 `CMErrorMessage=103`。收到 `RuntimeConnectionMessageMagnetometerCalibration` 后，把 `calibration` 字典归档成二进制 plist 并放在自定义键 `RuntimeMagnetometerCalibration`，经 `NSKeyedArchiver` 放入回复的 `kCLConnectionMessageInfoKey`。
- `calibration` 由 `service.m:126-130` 生成，只保存未校准磁场 6 个分量、磁场时间和航向时间。
- `README.md:18-20` 也说明这是 Runtime 扩展键，原生 `CMCompassCalibrationData` 是出厂 CPAS 数据而非实时硬铁偏置。
- Android 实时硬铁偏置仅供 `RuntimeMagnetometerCalibration` 扩展使用。没有设备标定数据时应验证原生错误回复。

## CoreMotion 与 locationd 的职责边界

| 职责 | 原生归属 | 证据 | 项目归属 |
| --- | --- | --- | --- |
| 加速度计、陀螺仪、磁力计原始采样 | IOHID → CoreMotion | CoreMotion 磁场/姿态日志、IOHID 依赖；项目 `motion/service.c:21-50` 把 sensor 1..3 写入 PanelMotionVector | MotionService（`guest/runtime-services/motion/`） |
| 设备姿态四元数 | CoreMotion | `CLDeviceMotionService`、`onDeviceMotionServiceIohidEvent`；项目 `motion/service.c:30-40` 输出 PanelDeviceMotion | MotionService |
| 罗盘校准算法/校准数据 | CoreMotion（CLCompassCalibrator、CLCompassCalibratorAKM、CLAttitudeDependentKFCalibrator、CLMagnetometerCoexistence） | 类名与 copy/sanitized 方法 | 部分在 Android 传感器栈，部分由 LocationService 近似 |
| 航向计算与分发 | locationd（CLCompass 系列），读取 CoreMotion 设备运动与位置 | CLCompass7 订阅 deviceMotion 与 CLLocationProvider | LocationService（`service.m:124-150`） |
| 真航向偏角 | locationd/CoreMotion 地磁模型 | CLGeomagneticModelProvider、declinationCalc | LocationService 依赖 Android GeomagneticField |
| 航向校准提示 | CLLocationManager 客户端会收到 `kCLConnectionMessageHeadingCalibration`，由 locationd/ClientManager 触发 | onClientEventHeadingCalibration、CLClientShowHeadingCalibration | LocationService 未实现 |
| 罗盘校准查询 | CoreMotion 与 locationd 之间的辅助消息 | kCLConnectionMessageCompassCalibrationData 仅存于两镜像 | LocationService 在 `com.apple.locationd.registration` 上自研回复 |

结论：MotionService 负责运动采样，LocationService 负责航向及 registration 上的查询和错误回复。

## 当前实现的逐项差异

| 项目 | 原生 | 当前实现 | 首次差异位置 | 影响 | 建议 |
| --- | --- | --- | --- | --- | --- |
| 88 字节布局 | 10 double + 2 int32 | 7 double + reserved[3] + flags[2] | `service.m:19-26` | 尺寸和常用字段偏移正确，但 temperature/magnitude/inclination/calibration/headingMode 恒 0 | 改为具名字段并填充可计算项 |
| magneticHeading / trueHeading | locationd 以 CoreMotion 姿态/磁场和位置偏角计算 | 旋转向量方位角 + Android 偏角 + interfaceAngle | `service.m:133,142`、`AndroidLocationBridge.java:379-382` | 偏角可能过期；屏幕旋转时仅角度偏移 | 按采样时刻绑定位置与偏角，核对界面旋转对三分量的影响 |
| x/y/z | 校准后磁场向量 | 未校准值减硬铁偏置，缺少时用已校准值 | `service.m:144-147` | 与 CoreMotion 校准器结果可能有偏差；缺 magnitude/inclination | 由 MotionService 提供校准后向量或保留校准状态 |
| accuracy 无效值 | 原生无效常量未直接确认 | 无 accuracy 时传 -1 | `AndroidLocationBridge.java:376-378` | 高风险客户端可能误判 | 通过动态探针确认原生无效值 |
| headingMode | 有独立 int32 字段与状态变化日志 | 恒 0 | `service.m:19-26` | 依赖 headingMode 的客户端行为不同 | 反汇编枚举后填充 |
| 校准提示 | `kCLConnectionMessageHeadingCalibration` 事件受客户端状态过滤 | 未发送 | `service.m:200-225` 消息分发 | 应用罗盘校准界面不出现 | 增加消息与触发条件 |
| 罗盘校准查询 | 成功返回 CMCompassCalibrationData，缺数据返回错误 103 | 错误 103 与独立偏置扩展 | `service.m` | 原生客户端消费行为待核对 | 验证 CoreMotion 对错误回复的处理 |
| 磁场时间配对 | CoreMotion 共享时间基准 | Android 传感器时间与旋转向量差 250 ms | `AndroidLocationBridge.java:384-386` | 配对过严时退回已校准向量 | 保持，但记录配对状态到 calibration |

## 尚未确认与动态验证方案

尚未确认：

- `CLHeading.calibration`、`headingMode` 的枚举值。
- 原生 `CLHeading.x/y/z` 是否始终使用校准后的磁场。
- `trueHeading` 无效值的具体常量。
- 版本 5 各组余下字段、尾部字段及其他版本的实际消费者。
- 罗盘校准提示的完整触发条件与超时行为。
- `interfaceAngle` 是附加到角度还是旋转向量。

动态验证方案（需真机/探针环境，不在本轮静态范围）：

1. 用公开 `CLHeading` 探针记录 `magneticHeading`、`trueHeading`、`headingAccuracy`、`x/y/z`、`headingMode` 在无磁力计、校准中、校准完成、屏幕旋转四种状态下的值，并和 CoreMotion 原始数据对照。
2. 在 locationd 注入带 `interfaceAngle` 与不同位置的请求，抓取 88 字节事件前后值，确认角度是加法还是向量旋转。
3. 对无标定数据的查询记录错误消息名和 `CMErrorMessage`，对成功回复读取 `CMCompassCalibrationData` 的首字节和长度。

## 当前实现源码索引

- `guest/runtime-services/location/service.m:19-26`：`CLClientHeadingRecord` 布局。
- `guest/runtime-services/location/service.m:124-150`：航向事件构造、过滤、校准缓存与发送。
- `guest/runtime-services/location/service.m:173-190`：罗盘校准消息回复。
- `guest/runtime-services/location/service.m:213-217`：`kCLConnectionMessageHeading` 订阅与过滤参数处理。
- `guest/runtime-services/location/README.md:16-20`：航向与校准备注。
- `guest/runtime-services/motion/README.md:3-7`：MotionService 与 LocationService 的边界。
- `guest/runtime-services/motion/service.c:21-50`：IOHID 运动/磁场报告。
- `app/src/main/java/dev/iosruntime/ikernel/AndroidLocationBridge.java:364-388`：旋转向量、磁场、偏角、时间戳与未校准样本。
