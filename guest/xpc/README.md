# Guest XPC 静态库

`libruntime_xpc.a` 提供 Bootstrap 请求分发、名称与端口登记、check-in、lookup，以及原生 XPC 监听器生命周期。库不创建进程，不包含 DNS、Trust 或应用启动策略。

RuntimeManager 链接 Bootstrap 端，决定提供方激活和进程回收；RuntimeServices 链接监听器端，承载业务服务。两者不共享进程内存。苹果原生 libxpc 保留客户端通信与业务消息表示。

受监督的服务宿主退出时，RuntimeManager 用 `bootstrap_provider_exited` 释放失效端口，保留端口死亡后到达的查询。新宿主启动后由 `bootstrap_retry` 将新端口返回给等待的客户端。完整停机或移除服务使用 `bootstrap_reset`，以 BOOTSTRAP_UNKNOWN_SERVICE 结束等待。

```sh
guest/xpc/build.sh build/xpc/libruntime_xpc.a
```

构建使用 iPhoneOS SDK、clang 和 libtool，目标为 arm64e。Gradle 的 `buildGuestXpc` 输出 `app/build/xpc/iphoneos-arm64e/libruntime_xpc.a`，通过 `RUNTIME_XPC_LIBRARY` 传给两个链接方。独立组件构建未指定归档时，`prepare.sh` 临时构建并回收。公共头仅声明接口，实现在独立 C 编译单元中。

端点、具名服务、并发查找、重启和身份探针见 [runtime-xpc](../runtime-xpc/README.md)；声明解析与服务宿主验证见[测试说明](../../docs/testing.md)。
