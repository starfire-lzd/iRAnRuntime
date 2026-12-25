# ACC 蓝牙字节传输

模块通过 `ACCTransportClient` 注册 Bluetooth Classic iAP2 端点，在 `/dev/idroid-bt` 与原生 CoreAccessories 之间转发字节。iAP2 建链、标识和认证由 CoreAccessories 与 accessoryd 负责。

`service.h` 提供 `int runtime_acc_start(void)` 与 `void runtime_acc_stop(void)`。RuntimeServices 在 ACC 专属生命周期队列串行调用这两个入口。重复启动或停止保持当前状态；启动失败返回 errno 并释放已创建的资源。

读线程在链路关闭后重新打开设备。停止通过唤醒管道中断等待中的读写，等待线程退出后销毁端点和连接，关闭设备与管道。端点输出回调按模块代次检查，旧回调不会写入重新启动后的链路。

合并构建时将 `main.m` 编译为 Objective-C，使用 `-DRUNTIME_BUILTIN_SERVICE -fobjc-arc -fblocks`、iPhoneOS arm64（最低 iOS 16）及 Foundation、pthread。未定义该宏时保留独立程序入口；`build.sh OUTPUT` 构建并签名 arm64 独立诊断程序，最低部署版本为 iOS 17。

`python3 guest/runtime-services/acc-transport/test_lifecycle.py` 在 macOS 上用模拟 ACC 客户端和真实 socketpair 验证字节转发、断开重连、阻塞读线程停止及多轮重启。设备接入和实际 iAP2 协商需通过车机验证。
