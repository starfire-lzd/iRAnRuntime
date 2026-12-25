# iPhone 罗盘标定采集

独立 UIKit 探针记录 CoreLocation 航向、CoreMotion 磁场和校准提示，供 AndroidRuntime 的航向和缺失 CPAS 对照使用。探针不随 APK 打包。

## 构建与使用

依赖 macOS、Xcode iPhoneOS SDK、Python 3 标准库和 codesign。默认输出及中间文件位于 `build/motion/`：

```sh
python3 tests/compass-reference/build.py
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests/compass-reference -v
```

默认生成 ad-hoc 签名 IPA，可用于 AndroidRuntime 导入及编译检查。真实 iPhone 需要开发者签名、匹配 Bundle ID 且包含目标设备的 provisioning profile：

```sh
python3 tests/compass-reference/build.py \
  --bundle-id YOUR_REGISTERED_BUNDLE_ID \
  --sign-identity 'Apple Development: YOUR_IDENTITY' \
  --provisioning-profile /path/to/profile.mobileprovision
```

通过获授权的应用安装入口安装 IPA，打开“罗盘标定采集”，点击“开始采集”并授予定位和运动权限。按现场系统提示转动设备；看到校准界面时点“记录已看到校准提示”，完成转动时点“记录已完成手动转动”。点击“停止采集”，再“分享采集记录”导出 Documents 中的 JSONL。也可通过系统文件共享读取记录。进入后台自动停止；每次开始建立新文件。

安装、启动、授权、前台传感器订阅与导出均由操作者执行；构建脚本不连接设备。采集记录仅写入应用容器。记录包含磁场、航向和时间戳，导出前由操作者决定接收方。探针不请求位置更新，不记录坐标。

## 记录字段

每行包含 `event` 和 `wallTime`（Unix 秒）。

| 事件 | 字段与含义 |
| --- | --- |
| `start` | iOS 版本、公开 heading/magnetometer 可用性和授权状态 |
| `authorization` | CoreLocation 原始授权状态枚举 |
| `heading` | CLHeading 的 `timestamp`（Unix 秒）、`magneticHeading`、`trueHeading`、`headingAccuracy`、`x/y/z`（微特斯拉） |
| `magnetometer` | CMMagnetometerData 的 `uptime`（开机后秒）、`x/y/z`（微特斯拉）；与墙钟时间分别保存 |
| `calibrationPromptRequested` | 系统调用 `locationManagerShouldDisplayHeadingCalibration:`，探针返回 `YES` |
| `operatorObservedCalibrationPrompt` | 操作者确认实际看到了校准提示 |
| `operatorCompletedRotation` | 操作者记录完成手动转动的时刻 |
| `locationError`、`magnetometerError` | 原始 NSError 的 domain 和 code |
| `stop` | 本次航向回调计数 |

仅当 `CLHeading._internal` 的 `fHeading` 类型编码与 [24B156 的 88 字节记录](../../docs/analysis/locationd/05-heading-motion.md#字段表) 一致时，`heading` 另存 `calibration` 和 `headingMode` 原始整数。布局不符时省略两键。

比较提示前后 `headingAccuracy`、磁场各轴与航向连续性；保留负精度和无效真北等原始值。`calibrationPromptRequested` 只证明代理回调发生，实际界面显示以人工标记及现场记录为准。

## 已知限制

公开 API 不提供 CPAS 出厂补偿记录，也不提供强制触发校准的入口。探针记录可观察字段与系统提示，不能证明私有 CPAS 查询的返回内容或缺失 CPAS 的原生错误行为；后者需要独立固件协议对照。`CLHeading.x/y/z` 是 CoreLocation 提供的磁场，CMMagnetometerData 是 CoreMotion 提供的磁力计数据，两者不作为 CPAS 或 Android 六轴偏置样本的替代。

本入口不启动位置更新，因此 `trueHeading` 可能保持无效值。采样是异步回调，两个时间域与不同流的到达时间不能直接视为同一采样。系统可能不请求显示校准界面。

已完成 iPhoneOS arm64 编译、ad-hoc 签名及宿主构建参数测试。没有可用 iPhone 或小米 15，尚未执行真实设备安装、采集和导出验收。
