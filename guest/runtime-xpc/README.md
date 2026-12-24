# 原生跨进程 XPC 回显

在已准备 shell 固件根目录的 Android 设备上运行。验收脚本构建并签名 RuntimeManager、RuntimeServices 和 guest 探针，依次验证独立管理器自测、匿名端点回显、具名服务回显、按需服务断线重启、并发查找、provider 与应用主进程的 persona，以及 ResetAtClose。每一项都检查 guest 退出码和 PASS 输出。

```sh
ANDROID_SERIAL=<serial> tools/ikernel/test-runtime.sh
```

匿名模式下，父进程创建 listener，子进程通过 spawn 传入的 Mach 特殊端口发起一次 libxpc pipe 请求。父进程在字典回复中传回 XPC endpoint，子进程从 endpoint 建立连接并发出回显请求。

具名模式下，ikernel 在隔离 scratch 中将 `runtime-manager` 作为 guest PID 1 启动。管理器读取正式固件与补充声明；脚本为各测试写入服务声明，退出时恢复原文件。具名客户端通过 `runtime-manager --probe-exec` 运行，管理器提供 bootstrap check-in 和 lookup。父进程用服务名创建 listener，子进程继承 bootstrap 命名空间，并通过原生 libxpc 按名建立连接。

listener 和客户端均核对 libxpc 获取的远端 PID。客户端通过 `xpc_shmem_create` 交付一个共享页，listener 通过 `xpc_shmem_map` 读取页首的 `41`，再写入页尾的 `42`。客户端检查自己的原始映射里出现 `42`，并核对消息回复。

按需重启模式让同一个客户端连续查找两次。每次回显后客户端要求 provider 正常退出，等待原生 XPC 断线通知。第二次查找必须由另一进程完成回显。

并发模式通过同一启动信号释放两个独立客户端。两者各自按名查询并完成共享页回显。验收要求两者从同一个原生 peer PID 收到回复，日志中仅发生一次服务激活。

历史 K70（iOS 27.2.1 / 24B156）记录中八项全部通过。匿名回显由 PID 100 回复 PID 101，具名回显由 PID 2 回复 PID 3，按需 provider 先后以 PID 3 和 PID 4 回复。并发客户端 PID 3 和 PID 4 共用 provider PID 5。各次回显都验证了 16,384 字节的共享页。日志位于 `build/ikernel-validation/runtime-{manager,endpoint,named,restart,concurrent,persona,app-persona,reset-at-close}.log`。

单独构建可执行文件时传入完整的输出路径。

```sh
guest/runtime-xpc/build.sh "$PWD/build/guest/runtime-xpc"
```
