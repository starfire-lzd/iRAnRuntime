# DNS 与服务发现

独立 RuntimeServices 进程承载 `com.apple.dnssd.service`，保留原生 libxpc 请求和结果通知。
模块同时提供 `127.0.0.1:53` 的 UDP 查询及 `/var/run/mDNSResponder` 的 DNS-SD 接口，
通过 Android 当前网络的解析器和发现表提供 IPv4 地址及 Bonjour 服务。

## 生命周期

`runtime_dns_start()` 和 `runtime_dns_stop()` 在 DNS 专属生命周期队列调用。
原生 XPC 监听器和客户端连接显式使用后台队列；阻塞解析在工作队列执行。
RuntimeManager 按补充声明启动 `dev.iosruntime.services` 后，RuntimeServices 初始化 DNS 与 Trust，供原生客户端使用。

每个 XPC 客户端分别记录查询编号。`stop` 取消指定查询，客户端断开取消其全部结果投递，
其他连接继续工作。DNS-SD 连接按客户端上下文管理浏览订阅和撤销。

停止模块先取消监听和连接、关闭套接字，再撤销配置存储中的 DNS 服务、路由与 NECP 监听、
定时器及浏览订阅，等待在途工作结束。重新启动建立新的监听和订阅；信任服务不受影响。

## 回归

`python3 tests/ikernel/test_runtime_builtins.py` 使用宿主原生 libxpc 对象验证异步查询、取消、
独立客户端、两个服务的调度隔离和停止顺序。设备端协议验证使用原生调用方及正式 PID 1 入口。构建与服务宿主见 [RuntimeServices](../README.md)。
