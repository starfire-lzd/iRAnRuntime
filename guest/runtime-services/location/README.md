# LocationService 定位子服务

应用使用固件原生 CoreLocation.framework。RuntimeManager 管理 Bootstrap 端口和提供方进程，RuntimeServices 的 `builtins.m` 将两个 Mach 名称绑定到同一子服务。

- `com.apple.locationd.synchronous` 由 [synchronous.m](synchronous.m) 的 NSXPCListener 回答系统开关、授权状态和最近两分钟内的有效位置。各 IPA 共享 [AndroidRuntime 的位置权限](../../../docs/application.md#安装授权)。
- `com.apple.locationd.registration` 由 [service.m](service.m) 在独立串行队列处理注册、授权事件、定位和罗盘订阅。每个连接独立保存距离过滤、航向过滤和界面方向。原生框架负责单次请求及代理回调。24B156 固件的定位事件使用 156 字节 clientLocation 记录，航向记录为 88 字节，时间以 2001 年为基准。
- Android 的 RuntimeService 持有定位连接，面板切换只更新前台状态和权限请求入口。定位订阅受系统定位开关、应用权限和 AppOps 共同约束。
- [source.m](source.m) 汇总需求，通过一条 `/private/var/tmp/hl-location` 连接订阅 AndroidLocationBridge。新连接先接收 Android 的开关与授权快照，再提交允许的订阅。撤权时停止采集，丢弃后续样本。授权请求随硬件连接保留到面板可见，断连后清除。位置与罗盘分别处理，超过两分钟的位置丢弃。航向精度未知时保留 -1。
- [service.m](service.m) 汇总每个应用的有效订阅，经 [RuntimeBoard](../board/execution.c) 申请后台定位断言，撤销沿用原申请的代次和令牌。RuntimeManager 校验提供方、应用代次和 UIBackgroundModes 的 location 声明。最后一个有效后台订阅结束、授权撤销或提供方退出时释放。断言只影响 Guest 调度，Android 采集需要系统授权，以及可见面板或有效的后台定位前台服务。

服务的两个端口都就绪后发布 `com.apple.locationd.started`。服务重建时 PID 1 清理旧定位令牌，通过 [Bootstrap](../../xpc/README.md) 收回 registration 和 synchronous 的接收权。原生 CoreLocation 通过保留的发送权重新建立连接，重新登记并提交需求。新 LocationService 只按本次登记和当前 Android 授权申请令牌。

## 定位记录

参见[原生协议分析](../../../docs/analysis/locationd/README.md)、[固件字段布局](../../../docs/analysis/locationd/02-client-location.md)和[模拟器对照](../../../docs/analysis/locationd/09-simulator.md)。模拟器 24B8117 的记录为 176 字节，与固件 24B156 按字段名对照。

24B156 的 `clientLocation` 记录在字节偏移 4 和 100 分别保存 `coordinate` 和 `rawCoordinate`。公开的 CLLocation 初始化方法只填写常规坐标。LocationService 将同一份 Android WGS‑84 采样写入原始坐标字段，实时推送和同步查询共享这份记录。地图坐标转换留给上层。

## 罗盘校准

航向订阅期间，AndroidLocationBridge 同时读取旋转向量、磁场和可选的 `TYPE_MAGNETIC_FIELD_UNCALIBRATED`。同一磁力计事件包含三轴测量值和三轴硬铁偏置，单位为微特斯拉。与旋转向量相差不超过 250 毫秒时，LocationService 将各轴测量值减去对应偏置，写入原生 `CLHeading.x/y/z`。缺少有效配对时使用 Android 已校准的磁场。航向角和角度精度由旋转向量提供。MotionService 独立管理 CoreMotion 订阅。

`com.apple.locationd.registration` 收到 `kCLConnectionMessageCompassCalibrationData` 时，缺少 CPAS 的设备回复 `kCLConnectionMessageError`，归档字典只有数字 `CMErrorMessage=103`。

实时偏置使用独立查询 `RuntimeConnectionMessageMagnetometerCalibration`。有新鲜样本时，Runtime 扩展键 `RuntimeMagnetometerCalibration` 包含二进制属性列表，`sample` 按 XYZ 测量值、XYZ 偏置排列，`timestamp` 与 `headingTimestamp` 分别为磁场和航向的 Unix 秒。停止最后一个航向订阅、断连、失去授权或样本超过一秒时查询返回空字典。查询本身不启动传感器。

24B156 的 CoreMotion 使用 `CMCompassCalibrationData` 读取特定硬件的 CPAS 干扰补偿参数。Android 磁场事件没有提供这种出厂标定记录，因此该键保持缺省。原生应用通过 CLHeading 获取校准后的磁场。

## 验证范围

[原生定位探针](../../../tests/ikernel/native-location.m) 在应用桥未加载时检查授权、定位、罗盘、停止、再次订阅和单次请求。宿主测试覆盖硬件连接重建、状态同步和字段转换。Android 采集的原始 GNSS 数据保留在硬件消息中，原生 CLLocation 回调只使用当前固件的记录字段。

K70 原生探针以时间戳对齐 Android 独立订阅、实时回调和同步查询，核对常规与原始坐标的经纬度。普通 IPA 通过首页冷启动、拖动后定位和工作区重启验证蓝点与底图的实际落点。
