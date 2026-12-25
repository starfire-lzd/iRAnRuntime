# ACC 蓝牙字节传输

模块通过 `ACCTransportClient` 注册 Bluetooth Classic iAP2 端点，在 `/dev/idroid-bt` 与原生 CoreAccessories 之间转发字节。iAP2 建链、标识和认证由 CoreAccessories 与 accessoryd 负责。

`service.h` 提供 `int runtime_acc_start(void)` 与 `void runtime_acc_stop(void)`。RuntimeServices 在 ACC 专属生命周期队列串行调用这两个入口。重复启动或停止保持当前状态；启动失败返回 errno 并释放已创建的资源。

正式设备访问者为 `/usr/local/bin/runtime-services`。ikernel 允许该宿主以读写方式打开 `/dev/idroid-bt`，由设备打开操作建立 `hl-bluetooth` 监听端点；独立诊断程序和原生 bluetoothd 保留同一设备入口。普通应用不能直接打开此设备。

此模块承接传入的 RFCOMM 连接。Android 在接收真实 RFCOMM 并连接私有 UDS 后，先向 UDS 写入 `scripts/hostlink-bluetooth.json` 定义的 12 字节 `BluetoothPeer`：独立的 `HL_BLUETOOTH_MAGIC` 与低 48 位为远端蓝牙 MAC 的 `address`。该首部只在 Host 与 Guest 之间传输，不发送到蓝牙线上。ikernel 逐字节转发私有流。

读线程累计完整首部后，以远端 MAC 的规范格式注册原生 ACC 连接和端点，再原样转交同一批次剩余的 iAP2 字节。分片首部不会进入原生 iAP2；每次重连均须提供新首部。此时实际接收端已连接，端点的初始输出可以直接送达。EOF、读错误或停止都会先撤销该连接的输出资格，再销毁原生端点和连接、关闭设备。后续连接使用新的端点及代次，旧异步回调不会写入新连接。停止通过唤醒管道中断等待中的读写，并等待线程清理完成。

合并构建时将 `main.m` 编译为 Objective-C，使用 `-DRUNTIME_BUILTIN_SERVICE -fobjc-arc -fblocks`、iPhoneOS arm64（最低 iOS 16）及 Foundation、pthread。未定义该宏时保留独立程序入口；`build.sh OUTPUT` 构建并签名 arm64 独立诊断程序，最低部署版本为 iOS 17。

`python3 guest/runtime-services/acc-transport/test_lifecycle.py` 在 macOS 上用模拟 ACC 客户端和真实 socketpair 验证字节转发、断开重连、阻塞读线程停止及多轮重启。设备接入和实际 iAP2 协商需通过车机验证。

`python3 tests/ikernel/test_acc_stream_lifecycle.py` 验证首部分片、真实远端 MAC、首批 iAP2 数据原样交付、逐连接创建 UUID、EOF 销毁，以及旧代次回调与新连接的隔离。

`python3 tests/ikernel/test_bluetooth_peer.py` 执行 Android 字节复制逻辑，验证私有首部先于原始流写入 UDS，且不会混入 RFCOMM 输出。
