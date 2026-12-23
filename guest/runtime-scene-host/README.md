# RuntimeSceneHost 场景宿主

主屏单窗口路径使用 BackBoard 的原生 Core Animation 服务。应用需要已激活的 UIKit 场景和已提交的窗口 CAContext。宿主通过自己远程 CAContext 中的 CALayerHost 关联窗口上下文，由 QuartzCore 和 BackBoard 完成授权检查。

[Gradle 构建](../../docs/build.md)包含 `:app:buildSceneHost`。多场景及外接屏设计见[显示与工作区](../../docs/display.md)。

## 独立主屏探针

单独诊断时运行 `guest/runtime-scene-host/build.sh`，将已签名的产物放入隔离根目录的 `/usr/local/bin/runtime-scene-host`。使用 RuntimeManager 与原生 BackBoard 提供的 `com.apple.CARenderServer`，显示探针参数如下：

```text
--app-persona mobile --app /usr/local/bin/runtime-scene-host --probe
```

探针在 CADisplay.mainDisplay 上申请父上下文，记录实际显示 ID 后退出。窗口托管路径的服务声明如下：

```text
--provider-no-args dev.iosruntime.scene-host /usr/local/bin/runtime-scene-host --provider-persona 1000 501 501
```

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
