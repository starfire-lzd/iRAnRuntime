# 双服务原生 XPC 探针

```sh
tests/ikernel/build-uikit-ipa.sh multi-services build/acceptance/RuntimeServices.ipa
```

构建依赖 Xcode iPhoneOS SDK、codesign、Python 3 和 OpenSSL。产物是普通 arm64 IPA，应用标识为 `dev.iosruntime.probe.services`，通过正式首页安装。构建不访问设备。临时 CA 和叶证书由 OpenSSL 生成，IPA 只包含公开 DER 证书，私钥随临时构建目录回收。

应用复用 multi 样本的窗口、触控和心跳。客户端 A、B 各持有独立队列和两条原生 libxpc 连接，同时执行并发请求：

- `com.apple.dnssd.service`：并发查询 `localhost`、`127.0.0.1`，核对确认响应、查询标识与地址结果；无效命令必须返回 `-65544`。
- `com.apple.trustd`：并发提交同一证书链和自定义根锚，正确域名必须返回 `result=4` 与证书链，错误域名必须返回 `result=5`。使用 operation 8、TLS policy、verifyDate 和 anchorsOnly 原生字段。
- 核对两个服务的实际对端 PID 相同且大于 1，归属独立服务宿主。
- 发送 DNS stop 并检查确认之后的事件；取消在途信任连接，检查取消回调。重建两个连接，再执行同一组并发请求。

窗口中的「SIGUSR1 重建服务」和「SIGKILL 重建服务」按钮会显示已验证的共同服务 PID；验证完成前按钮不可用。点击后，Guest 应用向该 PID 发送对应信号，3 秒后由客户端 A、B 自动重建连接并复测。`manual-signal` 日志记录目标 PID、信号及 errno，后续 `shared-provider` 记录新宿主 PID。信号不会发送给 PID 1 或应用自身。

每轮结束后等待 60 秒自动重试，可在服务宿主重建后保留应用进程和原 Bundle ID 复测。需要第二个应用进程时使用独立标识构建：

```sh
UIKIT_PROBE_BUNDLE_IDENTIFIER=dev.iosruntime.probe.services.second \
  tests/ikernel/build-uikit-ipa.sh multi-services build/acceptance/RuntimeServicesSecond.ipa
```

结果写入应用数据目录 `Documents/RuntimeServices.log`，同时输出到 Guest 标准错误。每项带应用标识、客户端、`check`、`result`、进程和阶段；最终为 `summary=PASS failures=0` 或 `summary=FAIL`。每轮请求超时 30 秒，取消确认超时 5 秒。原 multi 样本使用 `multi` 模式构建，不启动本探针。

## 已知限制

构建和签名只验证 IPA 产物。服务响应、同 PID、取消及重连结果须以安装后日志验收；探针不通过服务专用测试接口控制解析器或信任后端。

每轮在创建客户端连接之前记录单调时钟。`first-reply` 标记每项服务首次成功的有效请求回调，`elapsed_us` 包括建立连接与排队时间。DNS 的首个确认与最终解析结果分开判定，Trust 仅统计有效证书请求。首轮使用 phase 0，断开后重连使用 phase 1。
