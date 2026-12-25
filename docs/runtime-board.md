# RuntimeBoard 如何管理应用的运行需求

**应用退到后台以后，还有什么事情必须继续做？** RuntimeBoard 负责弄清楚这些需求，RuntimeManager 根据需求和窗口状态决定进程继续运行、挂起还是退出。

iOS 把应用或系统服务提出的一项运行要求叫作**断言**。例如，播放音乐时，音频服务替音乐应用申请后台运行。音频服务是申请者，音乐应用是受益的目标。暂停播放后，音频服务撤销这项要求。

## 按下 Home 键后会发生什么

假设手机正在导航，车机也在显示路线。另一个应用正在播放音乐，第三个应用刚开始保存草稿。三者都有各自的进程。下表描述设计目标。

| 用户操作 | 还需要做什么 | 系统应该怎么做 |
| --- | --- | --- |
| 回到 Android 桌面 | 车机要更新地图，音乐要继续播放，草稿还没保存完 | 三个进程暂时都能运行，手机上的地图窗口停止前台渲染 |
| 草稿保存完成 | 编辑应用已没有其他任务 | 只挂起编辑应用，保留内存，再次打开时可从原位置继续 |
| 暂停音乐 | 音乐应用没有其他任务，导航仍在进行 | 挂起音乐应用，车机地图继续更新 |
| 断开车机 | 地图已无可见窗口，仍有获准的后台定位 | 释放车机画面和输入焦点，保留定位所需的执行时间 |
| 结束导航 | 地图已没有其他后台任务 | 停止定位订阅，经过空闲宽限后挂起地图应用 |

**同一个应用也可能同时有多项需求。** 假设导航应用正在保存路线、持续定位并播报路口提示。保存完成时只结束保存任务。播报结束时只释放这次音频需求。只要后台定位仍然有效，进程就能继续运行。

挂起时进程停止执行，内存仍可能保留。用户主动退出时，系统会结束进程并回收资源。退出后再次启动属于新的一次运行，旧请求不能影响它。

## 现在做到了哪一步

- **K70 已验证**。普通应用可以在后台完成短任务。音乐可在后台持续播放，暂停后挂起，再次打开时进程和播放位置保留。两个音乐应用能互相打断并恢复。详见[真机验收记录](todo.md#runningboard-原生断言与进程调度)。
- **断言与恢复**。RuntimeBoard 按描述符检查属性组合，RuntimeManager 按目标代次、持有者和令牌执行申请与撤销。服务更换后清理旧令牌，原生握手重新核对可恢复请求。已失去原计时依据的限时请求返回超时。
- **设备与资源**。定位桥由 RuntimeService 持有。场景宿主独立上报各屏可见性。CPU 上限、GPU 访问、内存优先级与有界保护由 ikernel 执行。场景常亮与系统休眠断言合并后随面板生命周期生效，启动预取每代最多成功一次。

### K70 联合验证

- UIKit 通过 BKS 原因 4 申请任务。BoardProbe 在 25.031 秒收到 expirationHandler，主动撤销令牌 3 后挂起。
- BoardProbe 原生 6 秒断言在 4.026 秒收到预警，6.057 秒收到失效通知，各一次。旧式原因 4、7、9、13 申请与撤销成功。缺少后台模式或对应设备时拒绝申请。
- PID 15、代次 11 的定位令牌 17 在 Android AppOps 限制定位后撤销，CoreLocation 授权从 4 变成 2，前台服务移除 location 类型。短任务 18 继续计时。恢复 AppOps 后授权回到 4，重新申请令牌 19。
- RuntimeMulti 的同一进程在主副屏独立响应触控。关闭主屏后副屏继续工作。关闭最后一屏后，后台任务先结束，进程随后挂起，重开时 PID 14 和代次 10 保持不变。

- BoardProbe 双线程连续计算，每段约 1.5 秒。基线消耗 2.984 秒 CPU，限制为单核 20% 后消耗 0.320 秒，撤销后消耗 2.981 秒。PID 15、代次 11 始终不变。
- 服务探针 PID 18 在持有短任务时终止 RuntimeServices。PID 1 以 provider-exit 清理令牌 22。新服务 PID 19 完成 RunningBoard 握手，同一应用的两组 DNS 与 Trust 请求均通过。应用可再次申请并释放断言。另一次重启时，音乐 PID 16、代次 12 的播放令牌 7 随服务退出回收，audiomxd 通过新宿主重新取得令牌 1。音乐心跳和播放进度继续，停止播放后释放令牌并挂起。

标准 Debug APK 通过文件选择器安装 BoardProbe，以同一工作区中的 RuntimeMusic、RuntimeMusicB 和 TextProbe 交替切换。

- BoardProbe 代次 10 的短任务令牌 3 到期前收到一次内部预警，30 秒后回收。此时定位令牌 9 仍有效。返回应用停止定位，再切到 TextProbe 后 BoardProbe 挂起。
- RuntimeMusicB 被 RuntimeMusic 中断后挂起，后者停止时前者以 PID 15、代次 11 恢复。定位结束后仍有音频令牌 12，结束播放应用后该令牌释放，汇总结果为空。
- TextProbe 的 First、Second 分别输入 1、2，最终各保留一个字符，选区位于第二个控件末尾。切换过程中工作区断言成功。

### K70 资源测量

BoardProbe 1.2 在两次标准 APK 覆盖安装后均由首页启动。日志显示两次原生 LaunchPrefetch 均返回 0。下表从 IPA 进入 main 计到 makeKeyAndVisible 返回，CPU 用时包含所有线程，内存取进程峰值。两次均启用预读。

| 进程与代次 | 窗口创建耗时 | CPU 用时 | 峰值常驻内存 |
| --- | ---: | ---: | ---: |
| 15 / 11 | 153.2 ms | 145.7 ms | 148357120 B |
| 14 / 10 | 163.4 ms | 144.3 ms | 136826880 B |

切换 UIApplication.idleTimerDisabled 后，Android 窗口记录从空变为 NativePanelActivity，按 Home 后清空。从最近任务恢复时重新持有，关闭常亮后清空。系统服务的防休眠断言和场景常亮请求独立撤销。

### 定位授权与连接恢复

Android 设置授予过定位权限后，定位桥保留已授权过的记录。工作区重建时重新读取系统权限，撤权后返回拒绝状态。只保留大致位置时解除 GNSS 状态和测量回调，保留系统允许的位置更新。

硬件通道重连时，LocationService 等待新授权快照后恢复订阅。RuntimeServices 重建时，PID 1 清理旧令牌并收回两个 locationd 端口的接收权。原生 libxpc 会直接向缓存的发送权发起重连，替换端口会使该请求返回 `MACH_SEND_INVALID_DEST`。新宿主领取原端口后，CoreLocation 重新登记并提交需求。按[后台执行资格与定位订阅](testing.md#后台执行资格与定位订阅)分别核对两条路径。

K70 在 Android 设置撤权时，系统以 `PERMISSION CHANGE` 结束 Host 10142。Guest 15（代次 11）累计 209 批回调，未观察到令牌 5 的显式撤销。恢复精确和大致位置权限后从首页重新打开，Host 13093、Guest 14（代次 10）获得令牌 3，返回 Android 桌面 61.57 秒收到 80 次回调。停止定位后令牌撤销，硬件订阅及前台服务的 location 类型消失。这条路径验证新工作区恢复。

K70 标准 Debug APK 上，BoardProbe 1.5 只调用一次 `startUpdatingLocation`。连续两次单独终止 RuntimeServices，应用 PID 15、代次 11、场景和 CLLocationManager 均保持不变。两轮新宿主都领取两个端口，收到原客户端的 `open`、`registered` 和后台定位需求。

| 服务 PID | 定位令牌 | 启动通知时回调数 | 通知后首次回调数 | 释放原因 |
| --- | --- | ---: | ---: | --- |
| 3 | 3 | — | 1 | 服务退出 |
| 16 | 1 | 18 | 19 | 服务退出 |
| 17 | 1 | 38 | 39 | 用户停止定位 |

新宿主可复用相同令牌编号，核对时要结合 `holder` 和 `start_ms`。第 56 次回调后停止定位，Android 的 4 条定位和 GNSS 请求全部释放，前台服务类型从 `0x40000008` 回到 `0x40000000`。

### K70 硬件授权与断言回收

标准 Debug APK 通过首页安装 BoardProbe 1.6。探针在同一进程（PID 14、代次 10）分三轮申请原生断言，每轮持有 20 秒。Android 已授予使用期间的麦克风、身体活动和蓝牙连接权限。无外接配件，原因 3 返回 ENOTCONN。

| 操作 | 有效令牌数 | 原生客户端结果 |
| --- | ---: | --- |
| 首轮申请 | 9 | 原因 4、5、7、8、9、12、13、19、23 申请成功 |
| 依次限制麦克风、身体活动、蓝牙连接的 UID AppOps | 8 → 7 → 6 | 原因 23、19、5 各收到一次失效通知 |
| 恢复权限，等待主动释放 | 6 → 0 | 已失效的断言不自动恢复 |
| 三项均受限时再次申请 | 6 | 5、19、23 均被拒绝，其他六项可申请并释放 |
| 恢复权限后再次申请并释放 | 9 → 0 | 三项均可重新申请 |

原生 TCC 对麦克风和运动的三轮查询均为允许、拒绝、允许。硬件受限时，短任务、后台界面、跨应用音频、远程视图、通话和扩展的执行期限保持独立。宿主回归另覆盖配件断开和硬件通道断开。

### K70 运动、录音与本机语音

标准 Debug APK 通过首页导入 BoardProbe，测试日志在本机 `build/rb-followup/step6/sessions/`。音频使用 K70 麦克风，保留计数，不保存音频。

| 会话 | 实测结果 | 证据 |
| --- | --- | --- |
| 原生运动采集 | 加速度、陀螺仪、磁力计、设备运动分别收到 39、39、38、37 次回调，停止后均为零，管理器和原因 19 断言释放 | motion.log |
| AVAudioSession Record | 48 kHz 单声道，278400 帧，263074 帧非零。原因 23 和 audiomxd 持有的音频断言均回收 | status8-end.log |
| 录音期间返回桌面 | 获得 283200 帧，267937 帧非零。前台服务类型从 0x40000080 回到 0x40000000 | micbg-live.fgs、micbg-end.log、micbg-end.fgs |
| 录音中限制 AppOps | Android 录制约 2.74 秒后停止，应用仍在运行，令牌 9 和麦克风前台类型回收。测试后恢复 foreground | beforeDeny、duringDeny、afterDeny 各阶段日志 |
| 本机语音回环 | PlayAndRecord 默认模式下，两端各收发 59 个媒体包，发送错误 0，控制消息和结束消息均双向到达，令牌 5、6 回收 | call8-end.log |

### K70 分享扩展和远程视图

首页安装 BoardProbe 1.14，宿主 PID 16、代次 12。原生 pkd 经 RuntimeBoard 启动 BoardShare.appex，PID 18、代次 14。扩展首次握手和宿主连接共用同一视图端口。UIKit 的 `ViewService-ExtensionSession` 归入远程视图执行资格，计入宿主代次，保留扩展作为断言目标。

两次请求中，扩展均读到一个输入项，宿主均展示 `SLRemoteComposeViewController`。第二次在远程视图上按 Home，再返回原任务。两次点击扩展内按钮后，宿主收到相同请求 ID 的完成回调，扩展记录 `expired=0`。13 个扩展令牌全部撤销，9 个远程视图令牌中 8 个撤销、1 个到期。结束宿主后，PID 1 回收扩展进程。

同目录证据为 `view22.png`、`receipt22.log`、`home22.log`、`resume22.png`、`done22.log` 和 `close22.log`。

### K70 单机复测

13:29:22 安装的标准 Debug APK（1.0，版本号 1）与 BoardProbe 1.14 完成同轮复测。按原因、目标 PID、代次、持有者和令牌对照 `closed23.log`，31 次申请均有对应撤销。宿主和扩展退出后无残留令牌。

| 项目 | 结果 | 证据 |
| --- | --- | --- |
| 分享 | PID 18 接收一项输入，PID 16 展示并收到匹配请求的完成回调 | view23.png、receipt23.log |
| 运动 | 加速度、陀螺仪、磁力计、设备运动回调 37、37、37、35 次，停止后均为零 | motion23-end.log |
| 录音 | 前台 278400 帧，后台 283200 帧，结束后麦克风服务类型移除 | mic23-end.log、bg23.fgs、bg23-end.log、bg23-end.fgs |
| 语音 | 默认模式本机回环采集 283200 帧，两端各发收 59 包，发送错误 0 | call23-end.log |
| 权限与执行资格 | 麦克风和运动 TCC 均允许，9 项申请成功并释放。未连接配件时原因 3 返回 ENOTCONN | grants23.log、released23.log |

### 主空间 K70 集成复验

主空间以同版 24B156 [固件输入](dependencies.md)构建 Debug 和 Release。K70 于 2026-12-25 13:46:54 覆盖安装 Debug 1.0（版本号 1），首页升级 BoardProbe 至 1.15。本机证据目录为 `build/board-step6-integration/`。使用该目录中的固件副本可复现构建。

```sh
./gradlew --offline -PruntimeFirmwareRoot="$PWD/build/board-step6-integration/firmware" :app:assembleDebug :app:assembleRelease
```

| 组合 | 验收结果 | 证据 |
| --- | --- | --- |
| 定位连续重连 | 服务 PID 3 → 17 → 18，应用 PID 16、代次 12 和同一 CLLocationManager 保持不变。只调用一次开始更新，通知后的回调计数从 50 增至 51、70 增至 71 | loc0.log、locA.log、locB.log |
| 定位与麦克风 | 并行时前台类型为 0x40000088，停止定位后为 0x40000080，录音结束后为 0x40000000。录音收到 278400 帧，其中 265069 帧非零 | both.fgs、mic-only.fgs、mic-end.fgs、mic-end.log |
| 远程分享 | PID 22 展示一个输入项，点击后宿主收到同请求完成通知，扩展端 expired=0。结束宿主后两进程退出 | view.png、receipt.log、closed.log |
| 运动与本机语音 | 四路运动停止后无回调，管理器与断言释放。语音回环两端各发收 59 包，无发送错误 | motion-end.log、call-end.log |
| 权限联动 | 依次限制麦克风、运动、蓝牙后，有效令牌 9 → 8 → 7 → 6。恢复权限并释放后归零，重新申请 9 项后再次全部释放 | tokens.txt、initial.ops、restored.ops、final.log |
| DNS 和 Trust | 客户端 A、B 在服务 PID 18 和 24 两轮均报告零失败 | services-restart.log |
| 输入焦点 | TextProbe PID 25、代次 21。服务从 24 重建至 26，原框继续输入得到 12。结束编辑后重建至 27，键盘保持收起 | first-1.png、input-restored.png、first-12.png、input-ended.png、ended.log |

### 已知限制

CPU 上限支持 100 毫秒窗口和默认违规策略。最低 CPU 保障尚未实现。[硬件权限与执行资格](../guest/runtime-services/board/README.md#硬件权限与执行资格)已接入麦克风授权与输入。当前数字输出不支持 VoiceChat 模式，默认模式的本机回环未覆盖蜂窝电话。分享回调的返回项为 nil，仅验证完成通知和执行资格回收。真实配件和蓝牙外设仍需验收。预读成功仅表示内核接受建议，不能据此判断首帧加速。

## 谁负责做决定

```text
应用与 iOS 系统服务提出要求       定位、配件等服务报告会话变化
            └─────────────┬──────────────┘
                          ▼
             RuntimeBoard · 解释和汇总需求
                          │
                          ▼
          RuntimeManager · 决定进程状态  ◀── RuntimeSceneHost
                          │                 报告各屏窗口和焦点
                          ▼
           ikernel、GPU、Display、Android Host
             执行调度、渲染和设备资源操作
```

| 模块 | 要回答的问题 | 以导航为例 |
| --- | --- | --- |
| RuntimeBoard | 谁为哪个进程申请了什么？何时失效？ | 核对后台定位需求，记录来源和有效期 |
| RuntimeSceneHost | 哪个窗口还看得见？哪个窗口接收输入？ | 手机回到桌面后，车机窗口仍然可见 |
| RuntimeManager | 综合窗口和后台需求，进程现在该做什么？ | 车机断开后，定位仍有效，进程继续运行 |
| ikernel 与各硬件模块 | 如何执行决定，资源是否真的释放？ | 停止车机画面提交，保留已获授权的位置更新 |

RuntimeBoard 继续放在 RuntimeServices 内。RuntimeManager 继续作为 Guest 的第一个进程（PID 1），独立监督应用和服务。沿用单 APK 和现有进程划分。

## 一份需求记录要写清什么

每次申请都要能回答三个问题。**需要什么资源？什么情况下生效？什么时候释放？**

以正在播放音乐的应用为例，系统保留一条独立记录。

| 记录内容 | 音乐播放示例 |
| --- | --- |
| 谁提出要求，谁受益 | 系统音频服务 audiomxd 为本次启动的音乐应用申请 |
| 需要什么 | 窗口不可见时仍可执行 CPU 任务，不要求手机屏幕常亮 |
| 生效条件 | 申请者身份、目标进程和应用声明的后台音频能力符合要求 |
| 何时结束 | 播放服务撤销申请，或持有者、目标进程退出 |
| 如何核对 | 用断言标识找到本次申请，用进程号和启动代次确认目标。记录实际生效和释放的原因 |

RuntimeBoard 保留每条原始记录，按进程汇总资源需求。RuntimeManager 根据汇总结果和各屏的实际可见性调度进程。每条能延长执行时间的需求都保留独立的编号、持有者和截止时间，方便 PID 1 在服务意外退出时清理。单独一个“允许后台运行”的开关无法说明还有谁在使用资源。

### 如何核对后台执行原因

使用[执行资格汇总脚本](testing.md#后台执行资格与定位订阅)，或按目标 `pid` 和 `generation` 筛选 RuntimeManager 日志中的 `RuntimeBoard cpu=` 事件。每个 `acquire` 对应一个 `token`，`holder` 标识申请进程，`reason` 区分短任务、播放和定位。`start_ms` 和 `deadline_ms` 使用单调时钟，截止时间为 0 表示等待主动释放或进程退出。默认短任务到期前 5 秒发出一次 `expiring`，到期时 PID 1 回收资格并通过 Board 订阅通知服务清理原始记录。

排除只改变资源策略的 `reason=resource`，按令牌去除已收到 `revoke`、`expired`、`session-end`、`holder-exit`、`target-exit` 或 `provider-exit` 的申请，剩余项就是有效的后台执行需求。前台和各屏可见性由场景宿主独立报告。

## 多个要求同时存在时怎么处理

| 资源 | 合并规则 |
| --- | --- |
| CPU 执行时间 | 受场景管理的应用只要在任一屏仍可见、处于前台，或有有效的后台执行需求，就保留执行资格。最后一项消失后沿用当前 1 秒空闲宽限，期间有新需求就取消挂起 |
| 任务期限 | 每项单独计时。短任务到期不影响播放，音乐继续播放也不会替短任务续期 |
| CPU 优先级与限额 | 多项最低保障取其中最高值，同时遵守系统上限。无法同时满足的强制要求应明确返回失败 |
| GPU 和显示 | 按窗口和显示器记录渲染需求。拔掉一块屏只释放该屏的资源。GPU 访问资格本身不提供无限期的后台执行时间 |
| 内存 | 同类额度取最高有效值，不按申请次数累加。内存紧张时结合进程角色、关联进程和回收优先级选择目标 |
| 电源 | 分开记录保持设备运行和保持某块屏幕点亮的需求。最后一个使用者释放后恢复系统策略 |
| 进程依赖 | 按来源追踪借给其他进程的能力。关闭一个窗口或一条连接只撤销它提供的部分，其他来源仍有效 |

定位和录音还需要实际硬件权限。用户撤销权限后，对应服务停止采集并撤销相关运行需求。其他有效任务继续执行。后台服务申请执行时间不能替用户授予权限。

## 申请失败、崩溃和退出怎么处理

- **一次申请包含多项要求**。先检查全部必要条件，再一起生效。任何必要条件不满足就撤回这次新增的效果，已生效的其他请求保持不变。交换属性顺序应得到相同结果。
- **任务到期**。用单调时钟记录起算、预警和到期时间，避免用户调整系统时间改变期限。重复收到同一项申请不能重复计数或延长时间。
- **连接断开**。连接独占的资源随连接释放。同一进程还有其他连接时，由进程持有的断言按最后一条连接关闭的规则回收。
- **应用崩溃或重启**。同时清理它持有的请求和别人为它申请的请求。即使系统复用了原进程号，也要通过启动代次区分新旧实例。
- **服务崩溃**。PID 1 回收失效服务的执行资格。RuntimeServices 重建后先取得存活进程快照，再恢复订阅。仍有需求的服务重新申请，过期记录不自动复活。
- **用户主动退出**。进入有时限的退出流程，停止接受会阻止退出的新请求。超时后由 RuntimeManager 强制回收。关闭单屏窗口只影响该场景。

## 实施顺序与验收

下表采用专项步骤编号，项目阶段沿用[总路线图](runtime-roadmap.md)。每一步都要从应用行为和系统记录两侧验证。

| 步骤 | 要交付的能力 | 如何判断做对了 |
| --- | --- | --- |
| 1 | 解决键盘通信目标和焦点归属 | K70 上无注入输入框建立原生编辑会话，文字和光标回到正确控件。切换输入框后旧请求不能串写 |
| 2 | 建立统一的进程资源需求记录 | 用同一种记录表达短任务、音乐和定位，能列出某个进程仍在运行的全部原因 |
| 3 | 统一申请、更新、到期和撤销 | 检查多属性申请失败、重复提交、到期预警、乱序撤销和服务重启，确认没有残留资格 |
| 4 | 迁移已有后台任务、播放和定位 | 两款音乐应用仍可抢占和恢复。短任务到期不打断播放。撤销定位权限后只结束对应需求 |
| 5 | 汇总不同屏幕的运行需求 | 同一应用双屏运行，关闭主屏窗口后副屏仍可操作。断开副屏后有效后台任务继续，最后一项结束后挂起 |
| 6 | 接入更多原生请求 | 逐项验证配件、蓝牙、远程视图、扩展、录音与通话。断开设备或结束会话后能回收资源 |
| 7 | 落实 CPU、GPU、内存和电源策略 | 在真实负载下记录进程执行、渲染、内存回收顺序和设备休眠变化，确认其他应用不受误伤 |
| 8 | 按需要完善节能与预热 | 对同一设备记录启动耗时和资源消耗，缺少实际请求或设备时保持待验证 |

## 开发参考

### 接口与兼容性

原生应用沿用 RunningBoardServices 的 XPC 接口。RuntimeBoard 通过 [Mach 消息](../guest/runtime-manager/running-board.h)与 PID 1 通信。新增原生属性优先映射到已有资源效果。定位、配件等自研服务逐步改用同一套内部申请和撤销操作，迁移一条路径就移除对应的重复计数来源。

RuntimeBoard 解释原生条件，RuntimeManager 核对进程代次并负责执行期限与实际调度。两端通过同一申请编号关联结果。PID 1 收到持有者退出或期限到达事件时可直接收回执行资格，再通知 RuntimeBoard 更新记录。各屏的可见性由 RuntimeSceneHost 提供，直接进入调度判断，避免再算成一项后台授权。

立即生效的请求等实际执行确认后才回复成功。允许等待的请求明确记录等待条件。纯标签和已支持的通信关系可不产生 CPU 授权。未知的必要属性返回 `ENOTSUP`，组合无效返回 `EINVAL`，无权申请返回 `EPERM`，目标不存在或代次过期返回 `ESRCH` 或 `ESTALE`。多个 IPA 共用 Android 宿主时，改变整个 APK 的优先级无法实现单个 Guest 进程的调度要求。

### 已有实现及差距

| 路径 | 已有行为 | 待补齐 |
| --- | --- | --- |
| UIKit 后台任务 | `com.apple.common` 的 `FinishTaskInterruptable`、`FinishTaskUninterruptable`、`FinishTaskCanSleep` 默认使用 30 秒执行期限，支持单独指定期限和预警 | 区分可中断性、休眠条件，补齐原生客户端预警与失效回调 |
| 音频播放 | `com.apple.mediaexperience/MediaPlayback` 由 audiomxd 为应用申请，核对目标的 audio 后台声明，撤销或回收前有效 | 保留跨进程授权限制，补齐与其他属性组合的规则 |
| 旧式断言 | `RBSLegacyAttribute` 在 flags 最低位有效时识别 1、2、3、4、5、7、8、9、12、13、19、21 和 23 | 其余原因见下表 |
| 定位 | LocationService 按进程汇总订阅，通过 `RB_LOCATION` 申请独立令牌，按原代次使用 `RB_REVOKE` 撤销 | 原生定位断言与真实订阅、授权撤销的联动 |
| 能力传播 | 可保存和发布部分 endowment，处理部分继承关系 | 来源失效、下级进程退出与多来源合并 |
| 端点与 IPC | K70 已验证登记端口身份查询和面向场景宿主的 `BasicAngelIPC` 断言 | 匿名端点身份归属、连接断开后的回收 |

### 原生断言与属性清单

清单依据固件 24B156 的 BKS 原因探针、RunningBoardServices 类型及[服务端处理分支](../guest/runtime-services/board/service.m)。表中的功能影响用于确定测试场景。仅在固件中发现类型，还不能确认某个 IPA 会使用它。

优先级只用于本清单。P0 对应步骤 1 至 3 的通信和申请正确性，P1 对应步骤 4 至 6 的日常使用能力，P2 对应步骤 6 至 7 的进阶场景和资源限制，P3 对应步骤 8 的按需优化。某类请求先接入运行资格，后续再验证资源额度和性能。

| P0 缺口 | 要验证的行为 |
| --- | --- |
| `RBSTarget` 端点、`com.apple.common/BasicAngelIPC` | PID 1 核对登记端口和所属进程，RuntimeBoard 核对审计身份与进程版本。拒绝错误目标和不允许的混合属性。匿名端点无法确认归属时不得猜测前台进程 |
| `RBSDomainAttribute`、`RBSAcquisitionCompletionAttribute` | 识别只需登记的元数据，核对组合效果、失败回滚、申请完成时机和迟到撤销 |
| 键盘与场景协作 | 分别验证进程通信、窗口焦点、事件投递与原生 RTI 编辑往返，见[文本输入设计](../guest/runtime-services/text-input/README.md) |

#### 旧式断言缺口

| 优先级 | BKS 原因编号与名称 | 影响范围 |
| --- | --- | --- |
| P1 | 2 `location`、21 `backgroundLocationProcessing` | 导航持续定位及后台位置处理，需区分长期订阅和单次处理 |
| P1 | 3 `external-accessory`、5 `bluetooth` | 配件会话、车载通信、蓝牙事件到达后的处理窗口 |
| P1 | 7 `backgroundUI`、9 `viewServices`、13 `extension` | 后台界面更新、远程视图和扩展在宿主切换时的执行与回收 |
| P2 | 8 `interAppAudioStreaming`、12 `voIP`、23 `audioRecording` | 跨进程音频、通话和后台录音，需随会话及权限变化及时终止 |
| P2 | 19 `workoutProcessing` | 运动会话期间的数据采集与处理 |
| P3 | 10 `newsstandDownload`、16 `WatchConnectivity`、18 `complicationUpdate`、20 `complicationPushUpdate` | 旧报刊下载、手表通信和表盘更新，待相应设备或应用场景可验收时实现 |

#### 资源授权、限制与生命周期属性缺口

下表省略原生类名的公共前缀 `RBS`。

| 优先级 | 属性或授权 | 影响范围和实施边界 |
| --- | --- | --- |
| P1 | `DurationAttribute`、`DefineRelativeStartTimeGrant`、`ConditionAttribute`、`InvalidateUnderConditionAttribute`、`ConstraintsAttribute` | 后台任务的起算、预警、到期、条件失效及互斥组合 |
| P1 | `CPUAccessGrant`、`SuspendableCPUGrant`、`RunningReasonAttribute`、`ForceRoleManageAttribute` | 进程何时可运行、何时可挂起及角色变化，先接入现有执行资格判断 |
| P1 | `GPUAccessGrant`、`CarPlayModeGrant` | 多屏渲染、车载场景独立运行与断开回收 |
| P1 | `SubordinateProcessAttribute`、`EndowmentGrant`、`HereditaryGrant`、`SavedEndowmentGrant` | 远程视图、扩展和 WebKit 关联进程的能力传播、宿主退出与多来源撤销 |
| P2 | `CPUMinimumUsageGrant`、`CPUMaximumUsageLimitation` | 资源争用下的 CPU 保障与上限，需验证 ikernel 实际调度行为 |
| P2 | `JetsamPriorityGrant`、`BaseMemoryGrant`、`PreserveBaseMemoryGrant`、`CoalitionLevelGrant` | 地图、音乐和网页并行时的内存分组、额度与回收顺序 |
| P2 | `LaunchGrant`、`PreventLaunchLimitation`、`ResistTerminationGrant`、`TerminationAssertion` | 启动限制、有界退出、关键任务保护及强制回收 |
| P2 | `PreventIdleSleepGrant` | 导航、通话和媒体活动期间的休眠策略，核对 Android 侧资源释放 |
| P3 | `PrewarmAttribute`、`PrefetchPageAttribute`、`PersistentAttribute`、`MimicTaskSuspensionAttribute` | 预热、页面预取、持久性与模拟挂起，按固件实际请求确定适用范围 |
| P3 | `DebugGrant`、`TagAttribute` | 调试与诊断归因，标签不得隐式延长进程寿命 |
| P3 | `AppNapGrant`、`AppNapEnableGrant`、`AppNapInactiveGrant`、`AppNapPreventBackgroundSocketsGrant`、`AppNapPreventDiskThrottleGrant`、`AppNapPreventLowPriorityCPUGrant`、`AppNapPreventSuppressedCPUGrant`、`AppNapPreventTimerThrottleGrant` | 网络、磁盘、CPU 和定时器节能策略，先确认当前 iOS 客户端有实际请求 |

### 验证入口

[进程注册表测试](../tests/ikernel/test_running_board_registry.py)和[服务测试](../tests/ikernel/test_runtime_board_launch.py)用于核对身份、请求和回收逻辑。期限与交错撤销使用可控时间验证。标准 APK 在 K70 上通过普通 IPA 验证用户行为，再单独记录外接设备结果。每次对照申请者、目标进程与代次、断言标识、实际资源效果和结束原因。仅收到 XPC 成功回复不能证明资源策略已生效。
