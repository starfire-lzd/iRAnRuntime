# 自研服务宿主

`runtime-services` 由 RuntimeManager 创建并继承同一 Bootstrap 命名空间。
DNS、Trust 和 RuntimeBoard 共用宿主进程，分别通过 `guest/xpc/listener.c` 建立原生 libxpc 监听器和客户端连接。
业务消息直接到达各自监听端口，PID 1 仅管理服务发现、check-in 和提供方回收。

`builtins.m` 的服务表声明名称、启停函数和生命周期队列。模块各有独立队列及连接状态，
耗时查询不阻塞 Bootstrap 或其他模块。公共 XPC 库只管理监听器、连接、队列与端口生命周期，
不引用业务服务。

MobileGestalt 通过 Foundation 的 NSXPCListener 提供查询。设备订阅与进程监督共用 RuntimeManager 的 Mach 控制协议。订阅成功时返回当前接入状态，后续事件驱动配对提示及配件传输的启动和停止。服务宿主重建后重新订阅。

[配对提示模块](carplay-prompt/README.md)通过 `com.apple.SharingServices` 接收原生 SFClient 的卡片显示事务，与 Android 提示通道共用生命周期。

## 子服务目录

新增子服务按职责在 `guest/runtime-services/` 下建立子目录，集中放置服务入口、协议处理和业务状态。[LocationService 定位子服务](location/README.md) 使用 `location/`，负责罗盘校准查询。[MotionService 运动子服务](motion/README.md) 使用 `motion/`，通过 IOHID 交付传感器样本。宿主统一管理服务表和启停顺序，通用 XPC 与跨环境 IPC 库保持独立。

[TextInputService 文本输入子服务设计](text-input/README.md) 规划了原生 RTI 会话与 Android 输入法的对接方式和无注入验收条件。

## 构建与停止

`./gradlew :app:buildRuntimeServices` 编译并签名宿主，复用 XPC 和 IPC 静态库。
[组件定义](CMakeLists.txt)按源文件设置 ARC 和内置服务宏。

宿主启动 DNS、Trust、RunningBoard 和 MobileGestalt。`runtime_device_watch` 订阅设备状态，
`runtime_services_device` 在连接时启动 CarPlay Prompt 和 ACC 传输，在断开时仅回收这两个模块。
重复设备通知不重复初始化。`SIGTERM` 按服务表逆序异步停止模块，释放连接、查询、监听和订阅；
清理完成后正常退出，超过两秒以超时状态退出。`SIGUSR1` 仅停止并重新启动 DNS，
用于验证重新 check-in 和单服务生命周期，Trust 保持运行。

## 回归

`python3 tests/ikernel/test_runtime_builtins.py` 覆盖后台队列调度、逆序关闭、单服务重启、
连接与请求取消、两个服务的状态隔离，以及监听器连接引用回收。同队列关闭不执行同步等待。
设备端使用原生客户端验证独立 Mach 端口和真实提供方 PID。
