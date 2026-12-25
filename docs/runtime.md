# Runtime 启动与进程管理

## 统一 APK 入口

Android 桌面从主源集的 RuntimeHomeActivity 进入 NativePanelActivity。首页选择已安装应用或无线桌面，运行时再次点击当前工作区可恢复面板；切换工作区前先停止。HostActivity 和 LiveSurfaceActivity 仅供 Debug 诊断。

NativePanelActivity 启动 RuntimeService。服务按随包清单准备资源，启动 GPU host、视频解码和 ikernel。ikernel 直接执行 `/usr/local/bin/runtime-manager`，由 PID 1 读取固件服务声明和应用目录。SceneHost 建立 RuntimeControl 连接后发送进程快照，首页按应用标识发起首次启动或后续切换。GPU 可执行文件为 `libruntimegpu.so`，命令端点为 `@androidruntime-gpu`。正式路径不读取专项脚本在 `/data/local/tmp` 部署的目录。

同一 APK 完成资源安装后，RuntimeAssets 按安装更新时间和版本号检查完成标记，根目录与清单存在时直接复用。首次启动、APK 更新、安装中断或标记缺失时按清单增量处理，中间进度每 150 毫秒最多通知一次，完成后写入标记。工作区停止后，长按首页「启动运行环境」可选择「修复并启动」，主动检查缺失和变化的资源。

冷启动指定应用时优先核对该应用的原生记录，随后并行启动应用和核对其他记录。运行中切换应用时，任务面板与场景激活并行。返回已经在前台的静态场景时，在 Surface 挂接后请求场景重新呈现。热切换只显示面板连接状态，资源准备进度归冷启动入口。

RuntimeService 持有定位桥，按有效订阅和 Android 授权启停定位前台服务类型。面板负责显示、触控、文字输入、音频以及按设备事件启停的 Wi-Fi 和蓝牙桥。首页和直接打开面板的自动化入口共用 RuntimeService。无线连接确认在手机面板处理。

返回首页通过 `REORDER_TO_FRONT` 调整界面顺序，保留面板、硬件桥、GPU 和 Guest 会话；再次进入恢复原面板。工作区结束时关闭面板、硬件桥和视频解码，回收 Guest 进程组和 GPU。启动失败向首页报告错误，日志保存在 `files/runtime/run/`。

## 按应用标识管理进程

RuntimeManager 按应用标识解析容器和可执行文件。工作区允许没有应用运行。退出单个应用只回收该应用的进程和场景，明确停止运行环境后才退出 PID 1。

首页经独立的 [RuntimeControl 应用控制通道](#runtimecontrol-应用控制)请求启动或结束应用。RuntimeSceneHost 复用 XPC 操作入口，通过请求编号关联响应。RuntimeManager 通过 RuntimeSceneHost 订阅的 Mach 端口推送进程变化，Android 根据完整快照更新首页和当前应用。

RuntimeBoard 按应用标识合并同一目标的启动请求，获得进程握手后返回句柄。场景服务按应用标识取得进程记录，再用 PID 和代次申请前台。退出时撤销对应断言和端点，重启产生新代次。

## 已知限制

Guest 和 GPU 由运行服务持有，面板持有硬件桥。系统销毁面板后的无线恢复仍需设备验收。

验收条件见[实施路线图](runtime-roadmap.md)。

## RuntimeControl 应用控制

RuntimeService 在手机工作区启动时创建 RuntimeControl。它在 Guest 根目录下监听 `/private/var/tmp/runtime-control.sock`，工作区退出时关闭。协议定义位于 `scripts/runtime-control.json`。面板暂停、销毁或重新连接不改变进程管理会话。


RuntimeSceneHost 通过 RB_WATCH_APPS 订阅 RuntimeManager。进程状态变化触发 RB_CHANGE，按代次用 RB_NEXT_APP 枚举存活进程。连接建立、状态变化和操作成功时发送完整快照。套接字读写与 UIKit 主队列分离，应用操作与 Guest XPC 入口共用同一处理函数。

启动和结束使用非零请求编号，载荷为 UTF-8 应用标识。结果携带相同编号和错误码。快照编号为零，包含 PID、代次、状态、标识长度与标识。Android 收齐成功结果和符合目标的快照才确认完成。断连时结束在途请求，重连后从首个全量快照恢复，不重放操作。持久化应用目录和运行日志不参与消息传递。

手机文档移除使用 `RC_CONTROL_REMOVE_TASK`（15），载荷为当前安装登记的 UTF-8 应用标识。场景宿主取消该应用尚在等待进程的手机启动请求，按主屏场景登记移除前台或后台窗口。成功结果即可完成请求，进程可以继续存在。双屏面板的“关闭主屏窗口”仍使用 `RC_CONTROL_CLOSE_PRIMARY`，只接受当前前台应用。

## 后台执行和退出

RuntimeSceneHost 管理窗口的激活与遮挡。主屏切换用 RB_ACQUIRE 转移前台资格，副屏窗口用 RB_VISIBLE 和 RB_HIDDEN 成对增减可见引用。RuntimeManager 在首次激活后按进程计算执行资格。主屏前台、副屏可见或持有有效后台任务的进程可执行。最后一项需求消失后保留一秒失活时间。挂起由 RuntimeManager 调用 pid_suspend，ikernel 在 Guest 用户代码的安全点暂停执行，允许系统调用释放共享资源。pid_resume 恢复原进程。挂起不替换 PID、代次和场景对象。

UIKit 使用原生后台任务接口。[RuntimeBoard](../guest/runtime-services/board/README.md) 将有执行语义的断言转给 RuntimeManager，普通任务最多持有 30 秒。音频后台执行资格由系统音频服务通过 RunningBoard 断言申请，停止播放时撤销。后台定位由 LocationService 按订阅持有 RB_LOCATION。仅声明后台能力不持有执行资格。

| 状态值 | 语义 |
| --- | --- |
| 1 | 运行中，可能持有其他显示器的窗口或后台任务 |
| 2 | 主屏前台 |
| 3 | 已回收，退出事件携带 wait 状态，后续快照不含此进程 |
| 4 | 已挂起 |
| 5 | 正在退出，句柄尚待回收 |

关闭副屏仅释放对应场景和可见引用。退出应用时先失活场景，RuntimeManager 恢复已挂起进程并发布 RB_TERMINATING。[RuntimeSceneHost](../guest/runtime-scene-host/README.md#应用退出) 核对 PID、代次和终止状态后向 FrontBoard 发送优雅退出请求，UIKit 执行应用终止回调。管理器在三秒后强制终止未退出的进程，按 waitpid 结果回收记录。首页停止运行环境时发送 CONTROL_SHUTDOWN，SceneHost 失活所有场景，管理器协调退出并回收服务。控制连接丢失或工作区未能退出时，Android 在 5.5 秒后执行进程组清理。

副屏请求和状态使用 SecondaryScene，携带宽高及应用标识，空标识表示断开。Android 根据请求结果和 Guest 回传的显示状态更新窗口，重连后重建显示状态。进程退出事件 ProcessExit 包含 PID、代次、应用标识和 wait 状态。
