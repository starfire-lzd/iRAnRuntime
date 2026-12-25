# RuntimeBoard 服务

`service.m` 提供 `runtime_board_start()`、`runtime_board_stop()`，由 RuntimeServices 承载 `com.apple.runningboard` 原生 XPC 协议。进程状态和启动请求继续交给 RuntimeManager；本模块维护客户端句柄、断言、endowment 和待完成的启动响应。

业务消息及启动超时使用 XPC listener 的独立串行队列。宿主串行调用启停接口。停止时取消连接及待完成请求、清理业务状态；再次启动创建新 listener 并重新 check-in。同一进程的其他连接仍在使用时，单个连接断开只取消该连接的待完成请求。

## 硬件权限与执行资格

安装器从主应用 Info.plist 读取用途声明。Android 授权由同一工作区共享。[权限服务](../permissions/service.m) 按 XPC 对端 PID 读取调用方用途声明。RuntimeBoard 按目标 PID 检查声明，RuntimeManager 检查目标代次和 UIBackgroundModes。

| BKS 原因 | 用途声明 | 后台模式 | 当前宿主条件 |
| --- | --- | --- | --- |
| 5 蓝牙 | NSBluetoothAlwaysUsageDescription 或 NSBluetoothPeripheralUsageDescription | bluetooth-central 或 bluetooth-peripheral | 已授权蓝牙连接且适配器已开启 |
| 19 运动 | NSMotionUsageDescription | workout-processing | 身体活动授权 |
| 23 录音 | NSMicrophoneUsageDescription | audio | 麦克风授权 |

AndroidLocationBridge 通过 hl-location 的状态消息发布 `bluetoothAvailable`、`motionAuthorized` 和 `microphoneAuthorized`。权限、AppOps、蓝牙开关变化及硬件通道断开时，RuntimeBoard 在监听队列撤销失效的令牌，并向原持有者发送断言失效通知。重新授权后由客户端重新申请。其他原因独立计时。配件断开由 PID 1 根据 RB_DEVICE 撤销原因 3。

原生 TCC 的麦克风和运动查询使用 `do_not_cache` 回复。授权变化时分别发布对应的 Darwin 通知，同一进程再次查询时读取最新硬件状态。麦克风调用同时返回原生授权值和布尔结果。audiomxd 代应用预检时，按随请求提供的审核令牌核对目标进程的用途说明。

以上资格受执行期限约束。录音资格不启动音频采集，蓝牙开关也不代表已有外设连接。

## 进程信息查询

`lookupProcessName:error:` 接受 PID 或原生 RBSProcessIdentifier，返回存活进程的可执行文件名。`infoPlistResultForInstance:forKeys:error:` 核对 RBSProcessInstance 后按键读取应用包中的 Info.plist，用 RBSProcessInfoPlistResult 返回请求的字段。音频会话服务由此取得 UIBackgroundModes。查询本身不产生运行断言。

## 与 RuntimeManager 通信

应用通过固件 RunningBoardServices.framework 连接 `com.apple.runningboard`。RuntimeBoard 在 RuntimeServices 内解码原生 XPC 对象，通过继承的 `bootstrap_port` 将进程管理操作交给 Guest PID 1。两端共享 [Mach 消息定义](../../runtime-manager/running-board.h)。

- 查询及断言操作通过 `rb_call` 发出。每次调用分配独立的回复端口，PID 1 从 Mach 审计信息识别实际调用方，以 `RB_RESPONSE` 回复。请求携带目标 PID 与进程代次。
- 启动通过单向 `RB_LAUNCH_APP` 发送 Bundle ID。同一目标只发一次，等待队列保留各自的 XPC 回复。新进程完成 RunningBoard 握手后返回句柄。
- RuntimeBoard 将影响执行资格的原生断言标识映射到持有者、目标代次和令牌。普通任务使用 `RB_GRANT`，音频播放使用 `RB_AUDIO_GRANT`，定位服务使用 `RB_LOCATION`。三者共用 [执行请求接口](execution.h) 和进程内唯一的令牌，撤销使用 `RB_REVOKE`。权限和端点属性留在 XPC 层，不单独延长进程运行时间。
- RuntimeManager 汇总场景、后台任务、音频和定位需求，执行挂起与恢复。目标退出、持有者退出或 RuntimeServices 更换时回收对应资格。

场景宿主可用单独的 `com.apple.UIKit.KeyboardManagement.xpc/Arbiter` 断言登记键盘仲裁关系。工作区的角色、可挂起原因和内存优先级保存在原生描述符中，均不产生额外 CPU 令牌。实际可见性来自 RuntimeSceneHost。RuntimeManager 将进程状态与资源需求合并后交给 ikernel。可见、后台有执行需求、后台过渡、挂起四种状态的基础内存优先级分别为 90、60、40、10。多个 CPU 上限取最小值，内存优先级取最大值。资源限制本身不会唤醒应用。

场景宿主的 `SystemShell-PreventIdleSleep` 通过 RuntimeControl 通知当前 Android 面板保持屏幕常亮。失去连接时清除状态。应用的 `LaunchPrefetch` 每代成功一次，通过 F_RDADVISE 对主可执行文件开头最多 1 MiB 提交预读建议。

## CPU 执行资格

[execution.c](execution.c) 在 RuntimeServices 进程内为原生 XPC 断言与后台定位订阅分配同一序列的令牌。服务队列各自保留申请结果。RuntimeManager 校验目标代次及后台能力，恢复成功后才确认申请。恢复失败移除新增记录，回复丢失时按原令牌撤销。相同令牌不能改变持有者或用途，也不会延长期限。已完成令牌按连续区间合并，迟到申请不能复活。

短任务使用单调时钟，默认期限 30 秒、预警提前 5 秒。RBSDurationAttribute 可指定不超过 30 秒的期限，预警为零时仅发送失效通知。Board 按目标、代次和令牌匹配事件，向原生客户端发送预警和失效消息。重连时通过握手重新核对断言描述符，限时请求返回超时，避免重新计时。音乐和定位授权独立保留到撤销或进程退出。运行原因见[记录与查询](../../../docs/runtime-board.md#如何核对后台执行原因)。

## 进程状态与退出通知

RuntimeManager 为 RuntimeSceneHost 和 RuntimeBoard 分别维护事件队列。前者只接收应用事件，后者还接收场景宿主和系统守护进程事件。多个 Mach 服务共用进程时只登记一个 PID 和代次。PID 1 从服务首次发送的 Bootstrap 消息取得审计令牌，RuntimeBoard 据此为没有主动连接 RunningBoardServices 的服务创建原生句柄。

RuntimeBoard 首次查询状态或订阅时先注册接收端，再通过 `RB_NEXT_SERVICE` 枚举存活服务，并合并已握手的进程。查询使用 `RB_BY_PID` 获取 PID 1 记录的角色和代次。状态订阅按 XPC 连接和配置标识保存，先发送匹配的当前状态，再推送变化。同一连接的多个配置匹配同一事件时只推送一次，由原生客户端分发。取消指定配置保留其他订阅，断开连接清理该连接的订阅。

主屏前台或任一副屏可见时，进程状态携带 `com.apple.frontboard.visibility`。最后一个场景隐藏时撤销可见性，播放断言仍可维持后台执行。收到实际退出事件后，服务把 wait 状态编码为 `RBSProcessExitContext`，向订阅该进程死亡的每个连接通知一次，随后释放对应记录。服务重启后，仍匹配的状态订阅会收到新代次的运行状态。死亡订阅只对应原进程。

`hostProcessForInstance:error:` 校验进程实例和存活状态。独立 IPA 和系统守护进程没有包含它们的应用，查询成功时返回空宿主。已失效实例返回 ESRCH。

## 端点目标解析

固件 `RBSTarget` 解码端点目标时调用 `RBLaunchdProperties` 的 `processIdentityForEndpoint:` 类方法。RuntimeBoard 提供该入口，通过 libxpc 的 `xpc_endpoint_copy_listener_port_4sim` 取得端点的发送权，使用 `rb_endpoint_query` 将发送权交给 PID 1。RuntimeManager 按已登记服务端口确认实际进程，并返回进程记录与审计令牌。

解析从已握手句柄与进程状态观察缓存中查找已有句柄，核对审计令牌的 PID 和进程版本后返回原生 `RBSProcessIdentity`。复制的发送权在查询后释放。查询失败、进程已更换或没有已登记身份时返回空身份；不使用申请者或当前前台应用替代目标。

RuntimeBoard 通过 PID 1 的 `RB_HOST` 记录确认当前场景宿主，为它创建以 `dev.iosruntime.scene-host` 为作业名的系统服务身份。FrontBoard 使用这个稳定身份启用已登记工作区的重连。普通应用继续按安装标识构造身份。

`BSNSXPCTransport` 使用单个 `com.apple.common/BasicAngelIPC` 属性维持到 RuntimeSceneHost 的连接。RuntimeBoard 查询当前存活的 `RB_HOST`，核对目标与宿主句柄及审计进程版本后登记断言。该断言只维护 IPC 关系，不产生应用后台运行资格。混合属性、其他目标和已退出宿主不予授权。

断言由申请连接所属进程持有。显式撤销或申请者最后一条连接关闭时释放；宿主退出时按已观测目标回收，即使握手缓存与观察缓存中的句柄不同也不遗留旧断言。

### 已知限制

未登记到 Bootstrap 服务表的匿名端点没有可确认的进程归属，当前不支持这类断言目标。

## 后台播放断言

24B156 的 `/usr/libexec/audiomxd` 使用 `acquireAssertionWithDescriptor:error:`，以应用为目标发送 `com.apple.mediaexperience` 域的 `MediaPlayback` 属性。RuntimeBoard 根据 XPC 审计令牌取得申请进程，核对其可执行路径，并按 RBSTarget 匹配存活的应用句柄。此跨进程授权只接受单独的播放属性。RuntimeManager 核对目标进程代次和应用的 `UIBackgroundModes` 中的 `audio` 声明。

播放资格跟随音频服务持有的断言。暂停时服务通过 `async_invalidateAssertionWithIdentifier:` 撤销，RuntimeManager 重新汇总所有场景和其余执行需求。应用先退出时，后到的异步撤销不再操作已回收的令牌。应用恢复播放时获得新令牌。

## 编译

RuntimeServices 编译 `service.m`，启用 `-fobjc-arc -fblocks`，目标为 `arm64e-apple-ios16.0`，链接 Foundation 和 `libruntime_xpc.a`。`interfaces.h` 声明固件 24B156 的 RunningBoardServices、BaseBoard 接口。宿主不编译本目录的 `main.m`。

独立构建保留服务调试入口和 `--client` 原生客户端探针：

```sh
bash guest/runtime-services/board/build.sh build/runtime-board/runtime-board-xpc
```

构建脚本在未设置 `RUNTIME_XPC_LIBRARY` 时调用公共 XPC 构建入口准备静态库。输出为签名后的 Guest Mach-O 程序，不修改设备。

## 宿主回归

```sh
python3 -m unittest tests.ikernel.test_runtime_board_launch
```

测试覆盖启动合并、请求关联、断言与进程清理、超时队列、连接独立释放，以及模块停止后 listener 重建和旧超时隔离。端点解析覆盖实际身份匹配、无身份拒绝、审计进程版本变化和发送权回收。`BasicAngelIPC` 覆盖宿主匹配、错误目标及混合属性拒绝、显式撤销、宿主退出和申请者释放，并核对不产生后台执行令牌。设备上的原生 Framework 互通由 `--client` 探针验证。
