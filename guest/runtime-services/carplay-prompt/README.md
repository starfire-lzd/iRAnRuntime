# 配对提示与卡片事务

RuntimeServices 的提示模块连接 Android 后台 RuntimeService 的 `carplay-prompt.sock`，通过 PromptLink 展示桌面悬浮卡片，并将每次用户选择交给原生 `setupPromptDirector`。卡片使用底部布局、圆角、固件中的字体和独立操作按钮；离开运行面板不关闭通道。无线入口通过系统设置申请“显示在其他应用上层”权限。

模块通过 NSXPCListener 发布 `com.apple.SharingServices`，接收原生 SFClient 的 `startProxCardTransactionWithOptions:completion:`。`options` 使用原生 `NSUInteger` 类型，回复为是否取得卡片显示事务。提示通道就绪且没有其他请求方持有事务时返回成功；同一连接可重复请求。XPC 连接失效、面板断开和服务停止都会释放事务。

服务名在 RuntimeManager 的 `providers.plist` 声明，由 `builtins.m` 路由到提示模块。请求只预留提示表面，不登记 CarPlay 配对许可。原生客户端随后通过 RemoteAlert 发起界面展示。

SceneHost 复用原生 `SBRemoteAlertHandleServer` 处理 BoardServices 请求和调用方鉴权。`RemoteAlertProviders` 按原生 service 和 view-controller 定义选择 `dev.iosruntime.remote-alert-presenter`。提供方同时等待 Android 的实际卡片显示应答和原生 director 的 presenter 就绪应答，才返回显示成功。用户关闭、连接失败和工作区停止会回收会话并通知原生调用方。

## 已知限制

当前 SharingServices 承载卡片事务；不支持的设备发现请求返回明确错误。成功取得事务不表示确认界面已经显示或车载会话已经建立。K70 与原版 MacPlay 已验证桌面卡片实际显示，“使用 CarPlay”操作由原生 carkitd 收到并推进到已配对、等待启动会话。完整无线会话与车载画面尚未通过验收。
