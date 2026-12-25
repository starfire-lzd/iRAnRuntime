# Android 证书信任服务

RuntimeServices 中的 Trust 模块在 `com.apple.trustd` 接收原生 Security 的 XPC 请求，经文件系统 Unix Domain Socket `/private/var/tmp/runtime-trust.sock` 向 AndroidTrustService 传递公开证书链、主机名、显式信任锚和验证日期。Android 服务调用主源集中的 [ServerTrust](../../../app/src/main/java/dev/iosruntime/ikernel/ServerTrust.java)。

后端使用 Android 信任根，检查 PKIX 证书链和 HTTPS 主机名。客体将验证后的 DER 证书链返回原生 Security。支持基本 X.509 与 SSL 策略，其他操作或策略选项返回失败。

## 启动与注册

RuntimeManager 将 `com.apple.trustd` 与 `com.apple.dnssd.service` 映射到同一 `dev.iosruntime.services` 任务。首次激活启动独立 RuntimeServices，模块通过原生 XPC 向 PID 1 check-in。
`runtime_trust_start()` 和 `runtime_trust_stop()` 在信任服务专属生命周期队列执行；
监听器及客户端连接使用后台 XPC 队列，证书请求在工作队列进行，Bootstrap 保持接收请求。

每个客户端单独持有验证请求和 Android 通道。断开客户端或停止模块时取消其请求，
通过套接字关闭读写唤醒等待中的验证；其他客户端和 DNS 服务继续工作。
重新启动模块建立新的原生监听器。单独编译用 `./gradlew :app:buildRuntimeTrust`。正式包及 SecTrust 探针均使用 [RuntimeServices](../README.md)。

`python3 tests/ikernel/test_runtime_builtins.py` 验证请求字段转换、验证通道取消、客户端隔离、
宿主内模块调度及异步停止完成状态。

## 独立探针

启动 Android 面板并准备好设备测试根目录后，将示例路径换成对应目录：

```sh
ANDROID_SERIAL=DEVICE tests/ikernel/test-trust-service.sh /data/local/tmp/iosruntime-androidruntime-backboard.EXAMPLE
```

测试构建并部署 RuntimeServices，通过 `runtime-manager --probe-exec /usr/local/bin/trust-service /usr/local/share/trust-tests` 在独立临时空间运行原生 SecTrust。临时信任根只随本次验证请求传入。有效叶证书应通过，主机名错误、根不受信任、验证日期超过有效期或签名被改动均应被拒绝。测试不向 Android 信任库安装证书。
