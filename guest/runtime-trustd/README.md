# Android 证书信任服务

`runtime-trustd` 在 `com.apple.trustd` 接收原生 Security 的 XPC 请求，经本机 TCP 端口 37978 向 AndroidTrustService 传递公开证书链、主机名、显式信任锚和验证日期。Android 服务调用主源集中的 [ServerTrust](../../app/src/main/java/dev/iosruntime/ikernel/ServerTrust.java)。

后端使用 Android 信任根，检查 PKIX 证书链和 HTTPS 主机名。客体将验证后的 DER 证书链返回原生 Security。支持基本 X.509 与 SSL 策略，其他操作或策略选项返回失败。

## 启动与注册

Gradle 任务 `:app:buildRuntimeTrust` 生成 RuntimeTrust 资产。HostActivity 和 NativePanelActivity 使用 Android 端服务。RuntimeManager 通过以下声明启动客体服务：

```text
--provider-no-args com.apple.trustd /usr/local/bin/runtime-trustd
```

## 独立探针

启动 Android 面板并准备好设备测试根目录后，将示例路径换成对应目录：

```sh
ANDROID_SERIAL=DEVICE tests/ikernel/test-trust-service.sh /data/local/tmp/iosruntime-backboard.EXAMPLE
```

测试通过 RuntimeManager 在独立临时空间运行原生 SecTrust。临时信任根只随本次验证请求传入。有效叶证书应通过，主机名错误、根不受信任、验证日期超过有效期或签名被改动均应被拒绝。测试不向 Android 信任库安装证书。
