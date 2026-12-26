# RuntimeSceneHost 场景宿主

主屏窗口托管使用 BackBoard 的原生 Core Animation 服务。应用需要已激活的 UIKit 场景和已提交的窗口 CAContext。宿主通过自己远程 CAContext 中的 CALayerHost 关联窗口上下文，由 QuartzCore 和 BackBoard 完成授权检查。

每个场景使用图层容器合成所有非键盘窗口，每个窗口上下文对应一个 CALayerHost。窗口按原生 FBSceneLayer 的 level 排序，同层级保留原生顺序。新增窗口不替换底层窗口，移除窗口后恢复下方内容；键盘及键盘代理层由输入服务管理。

[Gradle 构建](../../docs/build.md)包含 `:app:buildSceneHost`。多场景及外接屏设计见[显示与工作区](../../docs/display.md)。

## 场景连接与导航栈

后台场景通过 FrontBoard settings 设置 foreground 和 occluded，保留 FBScene 的活动连接。UIKit 收到进入后台事件后，原有 UIScene、UIWindow 和导航控制器仍由应用持有。恢复时复用连接。每个场景分别保留正文层的 renderID，UIKit 重建 contextID 时按 renderID 重新挂接同一窗口。过渡期间只剩键盘层时保留原标识，避免恢复后把输入附加层当作正文。仅在明确移除场景或进程退出时断开和销毁场景。单条 XPC 连接失效不释放该进程的窗口。

## 键盘场景与输入目标

FrontBoard 的 workspace-service 在 `RegisterWorkspaces` 中预注册 `com.apple.InputUI.keyboard`。原生 UIKit 持有键盘工作区并负责场景配对，场景宿主在主队列启动仲裁器。重连状态使用独立的 `RuntimeSceneHost` 共享内存标识。RuntimeBoard 为场景宿主提供稳定的作业身份。

[TextInputService](../runtime-services/text-input/README.md) 通过 `input-target` 查询进程 PID、代次和场景标识对应的活动显示器。查询不切换前台，不允许已退出或正在终止的应用取得焦点。主屏标识使用当前前台进程，副屏标识来自已连接的副屏场景。

TextInputService 用 `input-focus` 和 `input-blur` 按屏登记和清除正在编辑的场景。新服务启用原生监听器后发送 `input-ready`。场景宿主只对仍在原屏前台的活动场景更新一次 FrontBoard 前台状态。等待退出前台的设置生效后，再核对当前场景并恢复。UIKit 由此为原响应者建立新会话。该过程保留 FBScene 和进程，应用可收到前后台回调。

## 独立主屏探针

单独诊断时运行 `./gradlew :app:buildSceneHost`，将已签名的产物放入隔离根目录的 `/usr/local/bin/runtime-scene-host`。使用 RuntimeManager 与原生 BackBoard 提供的 `com.apple.CARenderServer`，显示探针参数如下：

```text
/usr/local/bin/runtime-manager --probe-exec /usr/local/bin/runtime-scene-host --probe
```

探针在 CADisplay.mainDisplay 上申请父上下文，记录实际显示 ID 后退出。正式窗口托管由 `/usr/local/share/runtime/providers.plist` 中的 `dev.iosruntime.scene-host` 声明提供程序、Mach 名称及 persona。独立探针同时部署 RuntimeServices；普通应用通过 `runtime-manager --probe-app BUNDLE` 启动。

应用在 UIKit 初始化前发送 XPC 操作 `foreground-request` 和 `bundle-id`。此探针只预留一个前台进程，依据主屏几何信息返回 `scene-id`、`display-id`、`width`、`height` 和 `foreground`。原生工作区接受场景前返回 `accepted=false` 和 `error=ENOTSUP`。

激活后同一应用发送 `window-context`，其中 `context-id`、`display-id`、`commit-id` 均为 64 位无符号整数。宿主返回上下文 ID、`accepted` 和 errno 错误码。成功回复表示 QuartzCore 确认宿主事务。端到端验收要求原生面板出现测试色序列。日志位于 `/private/var/tmp/runtime-scene-host.log`。

## 工作区诊断

- `--native-workspace` 启动具名服务并初始化原生 FBWorkspaceDomain 监听器，记录并持有返回对象。还需单独检查 UIKit 是否收到端点以及场景是否连接。
- `--initialize-workspace` 使用 FBSWorkspaceInitialize，在关闭默认系统桌面端点时监测 FBProcessManager 交付的工作区端点。
- `--initialize-workspace BUNDLE_ID` 在主线程创建指定应用的工作区并安装场景代理，向请求方返回实际端点。

## K70 隔离实验记录

以下目录位于 `build/runtime-render/`，对应不同探针配置。

| 运行目录 | 观测 |
| --- | --- |
| `backboard.RQ15Vb` | 原生 CA 查找成功，主屏为 1170×2532、ID 1，CAContext 返回显示 ID 0。严格探针返回 EXDEV，面板显示启动覆盖层 |
| `backboard.E52XTG` | UIKit 初始化前取得前台位置和几何信息，应用代理收到回调，未取得桌面工作区端点 |
| `backboard.DkP8vk` | 未配置 RunningBoard，guest.log 第 7066 行记录查找返回 1102，FBWorkspaceEventDispatcher 拒绝 PID 为 −1 的句柄 |
| `backboard.sv6qXl`、`backboard.bMTYUH` | 无服务别名时分发器拒绝无效句柄。使用原生 RunningBoard 后进程监控成功，原生监听器初始化返回 nil，两组均未交付端点 |

具名服务对照到达原生场景请求处理，返回 FBSWorkspaceErrorDomain Code 3，已安装的代理未收到请求。详见[独立场景宿主实验](../runtime-render/README.md#独立场景宿主原生面板实验)。

## 应用退出

单应用退出和工作区停止共用 RuntimeManager 的应用状态订阅。场景失活后，RuntimeManager 恢复已挂起的进程，进入 RB_TERMINATING 并开始三秒倒计时。RuntimeSceneHost 在主线程核对 PID、代次与当前状态，通过 FBProcessManager 取得对应进程，以 FBSProcessTerminationRequest 的优雅退出选项通知原生 FrontBoard。UIKit 在应用内执行退出回调。

请求发出后仍保留进程记录。RuntimeManager 对超时进程发送 SIGKILL，以 waitpid 的实际结果发布 RB_EXITED。RuntimeSceneHost 按代次释放场景，RuntimeControl 向 Android 报告退出状态。关闭单个副屏只移除该屏场景。

## 多屏运行资格与回收验收

主屏前台资格由 `RB_ACQUIRE` / `RB_RELEASE` 管理。副屏和外接工作区各自持有一条 `RB_VISIBLE` 引用，关闭、创建失败或设备断开时分别以 `RB_HIDDEN` 归还。待建场景先取得执行资格，待上下文可用后替换旧场景；替换过程保留旧屏运行资格。同一进程的各场景使用独立工作区和场景标识，移除单屏不销毁其他工作区。RuntimeControl 的进程退出事件与原生 FrontBoard 进程移除事件共用按 PID 和代次回收全部场景的路径。

K70 使用标准 APK 从首页导入两个普通 IPA，在动态列表启动应用 A，再从首页副屏入口选择 A。记录两屏场景标识及同一个 PID、代次；分别触控两屏，确认输入进入各自场景。在主屏切到 B，A 的副屏应继续响应，A 的 PID 和代次保持不变。关闭副屏后，A 若没有有效后台任务，应在空闲宽限后挂起；保留有效后台任务时应继续执行，最后一项结束后再挂起。

重新打开 A 副屏并调整尺寸，确认原场景标识不变。关闭、重开副屏应产生新工作区和场景标识，主屏 B 不受影响。单应用退出 A 应回收 A 的活动及待建场景，重新启动使用新代次。外接设备断开时只释放所属工作区，重连后建立新场景，手机窗口及后台任务继续。以上均需同时核对真实画面、输入和进程状态；宿主测试只验证生命周期调用顺序及回收入口。

双屏面板底部的“关闭主屏窗口”通过 RuntimeControl 请求关闭当前主屏场景，保留副屏及进程。此入口仅在手机副屏存在时提供，不改变系统返回行为。关闭后焦点移至副屏。关闭最后一个窗口后 Android 面板返回首页。从首页再次启动应用可重建主屏场景。请求携带目标应用标识，若前台已切换则拒绝关闭。验收时让同一应用双屏显示，关闭主屏窗口后继续操作副屏，核对 PID、代次不变，再从首页恢复主屏；随后关闭副屏并核对后台任务和挂起时机。

## 可见场景与屏幕常亮

RuntimeSceneHost 观察 FBScene 的客户端设置变化，在主屏切换、副屏变更和场景退出时重新读取可见窗口的 idleTimerDisabled。任一可见窗口要求常亮，或 RuntimeBoard 仍持有防休眠请求时，RuntimeControl 向 Android 面板推送启用状态。面板仅在恢复到前台时应用这个状态，离开前台时释放。重连后按当前快照恢复。
