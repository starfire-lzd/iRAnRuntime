# ikernel 定位、输入与运动传感器

## 定位与罗盘

`libRuntimeLocation.dylib` 将 `guest/location.m` 的管理器接入 Android LocationManager 和传感器。客体使用原生 CLLocation、CLLocationSourceInformation 和 CLHeading 子类。

AndroidLocationBridge 在前台面板中运行。每个客体进程通过回环端口 37979 建立一条连接，传递权限状态、位置订阅、定位结果和罗盘采样。面板暂停时停止 Android 订阅，销毁时关闭连接。NativePanelActivity 和 HostActivity 请求前台精确或粗略定位权限。

定位结果保留坐标、时间戳、水平和垂直精度、速度、方位、速度及方位精度、模拟定位标志和来源信息。缓存位置最多保留两分钟。CLLocationManager 保存 desiredAccuracy 和 distanceFilter。订阅期间 GPS 更新间隔为 200 ms，其他提供者为 1000 ms。

每条定位记录在原有 11 个值外增加外接设备标志和来源编码，共 13 个值，仍接受 11 值记录。来源包括 GPS、网络、融合、被动、外接及未知。可选 JSON 字段 `meta` 携带提供者、可见及参与定位的卫星数、载噪比最大值与均值和星座位掩码，数据来自 GnssStatus.Callback。

`CLLocationSourceInformation.isProducedByAccessory` 由真实外接来源决定。提供者可通过 `isExternalAccessory` 传递标志。后台导航和卫星接收受宿主生命周期及实际设备能力限制，精度和卫星数量沿用 Android 报告。

## 构建与作用范围

Gradle 任务 `:app:buildRuntimeLocation` 生成动态库，并随 [APK 工作区](../../docs/amap-desktop.md) 分发。独立 BackBoard 探针单独准备资源。RuntimeManager 只对目标应用设置以下环境：

```sh
runtime-manager --app-env DYLD_INSERT_LIBRARIES=/usr/local/lib/libRuntimeLocation.dylib \
    --app /absolute/guest/executable
```

## Android 文本输入

连接使用 `IOSRUNTIME_PANEL_PORT` 指定的现有面板端口，触摸、显示控制、文本和焦点共用通道。桥接库在 UIKit 的 becomeFirstResponder 和 resignFirstResponder 调用成功后，在主运行循环报告焦点。首次连接立即同步当前焦点。实现 UIKeyInput 的控件获得焦点时打开 Android 输入法，离开时关闭。

小端协议使用 `IDTX` 发送已提交的 UTF-8 文本，使用 `IDIF` 发送焦点。ikernel 向有焦点的客体转发文本，向 Android 面板转发焦点。UIKeyInput 在客体主运行循环中插入中文候选、换行等已提交文本。空消息向前删除一个字符。组合输入、听写和键盘控制由 Android 处理。该固件上停用未使用的 UIKit 键盘栏更新，避免启动额外的听写服务。

当前支持 NativePanelActivity 和加载该库的应用。尚未实现选区同步、客体预编辑文本和键盘类型匹配。

## Android 返回操作

面板通过控制套接字发送 `IDBK`。UIKit 在主运行循环中依次尝试结束编辑、调用前台 AJX 页面的返回处理、退出导航栈顶、关闭模态页面或回到第一个标签页。`IDBR` 返回处理结果。客体未处理时由 Android 返回启动界面。文本和焦点更新使用主运行循环的公共模式，键盘显示期间保持面板和触控几何不变。

在运行中的登录页执行一次实际返回，期望处理结果为 1。应用根页面用 0 检查返回 Android 的行为。

```sh
ANDROID_SERIAL=DEVICE tests/ikernel/test-panel-back.sh 39784 1
```

## CoreMotion 与传感器

同一回环连接使用操作码 10、11 启停运动采样，12、13 启停高度计。CMMotionManager 通过 CMDeviceMotion、CMAttitude、CMAccelerometerData、CMGyroData 和 CMMagnetometerData 子类分发数据。Android 按游戏频率约 50 Hz 订阅加速度、陀螺仪、磁场、重力、线性加速度和旋转向量，合并为 23 值采样。

设备有气压计时，CMAltimeter 提供相对高度和气压。K70 无气压计，isRelativeAltitudeAvailable 返回 false。

## 设备验证

Android 面板保持前台，使用实际设备序列号和隔离测试根目录执行：

```sh
ANDROID_SERIAL=DEVICE tests/ikernel/test-location-service.sh \
    /data/local/tmp/iosruntime-backboard.EXAMPLE
```

探针检查新鲜的真实定位、坐标、精度、来源、主线程代理回调，以及可用的罗盘、运动和气压计数据。K70 一轮收到四次定位和一次朝向，网络或融合定位精度为 30 米。另一次运动探针报告 `motion=14`，高度计不可用，采样数为 0。定位日志示例为 `RuntimeLocation received fix accuracy=30.0 ... source=3 provider=fused sats=0/23 cn0=0.0/0.0 mask=13`。
