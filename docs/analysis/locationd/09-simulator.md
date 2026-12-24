# iOS 模拟器定位对照

iPhone 14 模拟器运行 iOS 27.2（24B8117），系统版本取自运行时 SystemVersion.plist。launchctl 显示 com.apple.locationd 在运行。测试应用使用 CLLocationManager 接收 simctl 注入的位置，读取回调对象的 clientLocation，并立即读取原管理器和新建管理器的 location。样本为客户端对象，未采集 XPC 原始报文。

## 两种布局

模拟器 CLLocationInternal 的 fLocation 起点为 8，下一字段 fMatchInfo 位于 184。clientLocation 实现从内部对象偏移 8 连续复制 11 个 16 字节块，返回区间为 [0,176)。NSMethodSignature 推算的 192 字节未反映实际紧凑布局。与 [24B156 固件](02-client-location.md) 相比，模拟器类型编码多出 padding1（int32）和 padding2、padding3（两个 double）。

| 字段 | 固件偏移 | 模拟器偏移 |
| --- | ---: | ---: |
| suitability | 0 | 4 |
| coordinate | 4 | 8 |
| verticalAccuracy | 36 | 40 |
| speed | 44 | 64 |
| timestamp | 76 | 96 |
| rawCoordinate | 100 | 120 |
| rawCourse | 116 | 136 |
| fromSimulationController | 152 | 172 |

模拟器小端解码格式为 `<ii12didi3diIiiidB3x`。正式固件仍使用 156 字节布局。

## 公开构造器与服务回调

定点使用 `simctl location <UDID> set`，依次注入 (37.3349, −122.00902) 和 (39.9042, 116.4074)。轨迹用 `start --speed=10 --interval=1 39.9042,116.4074 39.9042,116.4094`。公开构造器使用第二个定点，传入速度 4 m/s 和航向 120°。

| 样本 | rawCoordinate | course / rawCourse | type | confidence | lifespan |
| --- | --- | --- | ---: | ---: | ---: |
| 公开构造器，四组来源标记 | (0,0) | 120 / −1 | 0 | 0 | −1 |
| 两个定点，各 1 条 | 等于输入和 coordinate | −1 / −1 | 1 | 100 | −1 |
| 向东移动，7 条 | 逐条等于 coordinate | 90 / 90 | 1 | 100 | 2 |

三组的 suitability 均为 65535，floor 为 2147483647，integrity、referenceFrame、rawReferenceFrame、signalEnvironmentType 和 ellipsoidalAltitude 均为 0。服务回调的水平精度为 5 米，模拟标记为 1。公开构造器分别传入模拟和配件标记的四种组合，输出模拟标记跟随输入，配件标记始终为假。

9 次回调与原管理器缓存逐字节相同。新建管理器读取的定点仅时间戳不同，移动时还出现 lifespan 变化，从 2 秒变为约 1.987–1.989 秒。比较不同读取入口时要保留时间信息。

## 授权与限制

通过 simctl privacy 授予使用期间定位，观察到授权值 4、精度值 0。撤销后授权值 2，收到 kCLErrorDomain 错误 1。授予始终允许后授权值 3、精度值 0，重新收到定位。此处验证的是前台读取。另一个应用设置 NSLocationDefaultAccuracyReduced 后经 simctl 授权，仍返回精度值 0，未覆盖已授权的模糊定位。

模拟器报告 headingAvailable 为假。设备标定、真实 GNSS 和网络定位的来源枚举、后台连续性仍需真机验证。两个定点均未观察到坐标变换。模拟输入的 raw 行为支持项目当前复制坐标的做法，无法据此判定地图偏移的原因，也不能将 type=1、confidence=100 或 rawCourse 复制规则推广到所有定位源。

本机探针和数据位于 `build/locationd-analysis/sim/`。probe.m 记录字段编码和客户端记录，live.log 保存定点和轨迹，records.log 包含授权切换，low.log 保存默认降低精度组。
