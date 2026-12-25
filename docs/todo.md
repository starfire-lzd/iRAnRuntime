# 开发待办

## 近期实施顺序

阶段与验收以[实施路线图](runtime-roadmap.md)为准。P0 应用管理与动态注册已通过 K70 验收，Guest CMake 迁移已合入主线。专项包通过但代码尚未合入的项目，分别记录设备结果与主线待办。

| 顺序 | 工作 | 完成依据 |
| --- | --- | --- |
| 1 | P1 / P1.1 定位重连与后台资格 | [主线 K70 集成复验](runtime-board.md#主空间-k70-集成复验)已通过定位连续重连与硬件授权回收。后续核对录音暂停和续录、真实配件与蓝牙外设 |
| 2 | P1 资源调度 | 验证内存压力下的回收顺序，补齐最低 CPU 保障。按真实请求验证节能与预热收益 |
| 3 | P2 多屏与任务恢复 | 两路原生帧独立交付与回收。验证跨屏输入、返回、热插拔、单场景关闭、进程重建和划掉任务 |
| 4 | 视频与 P3 无线 CarPlay | 打通远程 H.264 编解码，验证真实应用播放及接收端出图、触控、音频和断开重连 |

可并行推进双密码框联动对照、WebKit 扩展注册与网页编辑、气压计能力复测、音频外放听感和断开设备后的双变体构建。iPhone 到位后补齐定位精度、后台撤权与罗盘协议对照。

## Host 应用管理与 Guest 动态注册

关联[统一应用安装与目录](runtime-roadmap.md#p0-统一应用安装与目录)和[应用目录职责](application.md#应用目录职责)。

- [x] 移除正式 APK 的运行时 Go 依赖。在 Android Host 进程内完成 IPA 解析、Mach-O 检查、解包和容器元数据生成，移除 `libruntime_ipa.so` 及其构建、打包和子进程调用。构建期固件工具继续使用 Go。
- [x] 在 Host 侧抽出独立的 `AppManager`，统一管理安装、升级、卸载、应用目录及程序和数据容器。Host 持有唯一的安装记录。首页和外部文件入口共用同一套接口。
- [x] 复用 `RuntimeControl` 双向 IPC。工作区运行期间按 Bundle ID 动态注册、更新和注销应用，关联请求与执行结果。Guest 启动或重连时按 Host 目录恢复注册状态，无需轮询文件。
- [x] Guest 只提供运行所需的能力，包括同步 LaunchServices 注册信息、启动进程和管理场景。安装事务、容器分配和数据清理由 Host 负责。

### 验收

- [x] Guest 未启动时可以安装、升级和卸载应用。启动后，Guest 的原生查询结果与 Host 目录一致。
- [x] K70 上保持应用 A 运行，安装并启动应用 B。退出 B 后升级并验证数据保留，再卸载 B。全程无需停止工作区，A 保持可用。
- [x] 断开并重连控制通道后，已安装应用可查询、可启动，已卸载应用不会重新出现。

K70 已验证在线安装、升级、卸载和控制通道重连。UIKitProbe 在同一个工作区保持 PID 14、代次 11。CatalogProbe 两版使用不同的程序目录和同一数据容器，2.0 读到 1.0 的首次启动记录。卸载后原生查询确认记录消失。离线变更经冷启动同步通过。

### 返回已有任务时的首帧

- [x] K70 上结束前台 TextProbe 后，返回已恢复的 UIKitProbe 静态根页。面板挂接后重新提交场景，录屏确认无需触控即可显示。
- [x] K70 上验证 UIKitProbe → TextProbe、反向切换、再次切换及结束 TextProbe 后返回。四段录屏共 743 帧，未检出上一应用页面。
- [x] K70 上 UIKitProbe 进入 Push 后切换至 TextProbe，直接切回或结束 TextProbe 后返回，原 UIScene、UIWindow、导航控制器和深度 2 均保留。

- [ ] 独立原生场景输出。K70 的 BackBoard 会话已确认每个应用有独立窗口上下文，按图层渲染到 IOSurface 尚未取得有效像素。继续验证虚拟显示与独立帧缓冲，要求双场景可分别出图、交付与回收。详见[显示设计](display.md#独立场景输出的验证边界)。

## CoreLocation 地图定位偏移

关联 [LocationService](../guest/runtime-services/location/README.md) 和[原生定位设备验证](testing.md#原生-corelocation-设备验证)。

- [x] LocationService 在 24B156 的定位记录中填入原始坐标。实时回调和同步查询共用同一记录，原生探针按时间戳对齐硬件采样，核对两组经纬度。单次定位、停止与重订阅通过。
- [x] K70 通过首页冷启动高德地图 17.06.0，拖动后点击定位，蓝点和底图回到设备所在区域。完整停止工作区后重启，反方向拖动并重新定位通过。

## CoreLocation 真机协议对照

使用[真机采集与字段对照](analysis/locationd/10-device.md)中的 LocationTrace 和宿主分析工具。Android 设置撤权会结束宿主进程，单独重建 RuntimeServices 时应用应继续运行，两种恢复路径分别验收。

- [x] [iPhone 14 模拟器对照](analysis/locationd/09-simulator.md)覆盖两地定点、移动轨迹、缓存和授权切换。24B8117 模拟器记录为 176 字节，24B156 固件记录为 156 字节，跨版本按字段名比较。
- [ ] 在 iPhone 真机上分别采集 GNSS 和网络定位的静止、移动样本，按时间戳对照回调与缓存。核实 `rawCoordinate`、`rawCourse`、两组参考系、`type`、`confidence` 和 `lifespan` 的来源与取值，再确定 LocationService 的映射。
- [ ] 在同一地点切换精确与模糊定位，确认授权有效且 `accuracyAuthorization` 已改变，核对公开坐标、原始坐标和水平精度，验证模糊定位不会通过原始字段泄露精确位置。
- [x] K70 已验证 Android 设置撤权与重新授权。撤权后宿主退出，重新授权并从首页打开样本后恢复后台定位。停止更新并结束样本后，定位令牌和硬件订阅均已释放。
- [ ] 补齐 iPhone 真机后台连续定位样本，与 K70 对照使用期间授权、始终允许、切入后台、撤销授权和返回前台时的回调、硬件订阅与运行断言。

## 原生运动传感器与罗盘校准

关联 [MotionService](../guest/runtime-services/motion/README.md) 和 [LocationService 罗盘校准](../guest/runtime-services/location/README.md#罗盘校准)。

- [x] K70 真实磁力计的三轴偏置已通过 LocationService 校准原生 CLHeading。两轮航向订阅均读到非零偏置并逐轴比对通过，停止后扩展查询返回空字典。CoreMotion 独立运动订阅通过。
- [ ] 原生 CoreMotion 的 `CMCompassCalibrationData` 需要设备对应的 CPAS 干扰补偿记录。K70 的 Android 传感器接口没有提供这类出厂标定数据，保持缺省。
- [ ] 使用[罗盘采集应用](../tests/compass-reference/README.md)记录提示与航向字段，按[罗盘校准协议](analysis/locationd/05-heading-motion.md)在 iPhone 真机核对标定查询回复、校准提示触发条件及 `CLHeading` 的 `calibration`、`headingMode`。在 K70 缺少 CPAS 时验证原生 CoreMotion 对 `kCLConnectionMessageError` 和 `CMErrorMessage=103` 的处理。
- [x] 气压计按 Android TYPE_PRESSURE 发布 IOHID 服务。小米 15 的 Bosch BMP5 通过原生 CMAltimeter 两轮气压与相对高度回调，停止时采样间隔归零，重订阅首样本相对高度归零。
- [ ] K70 复测 CMAltimeter.isRelativeAltitudeAvailable。24B156 加载器已按 Android 能力清除缺失的气压计位，宿主覆盖有无硬件。原记录为 barometer=0、hid=0、native=1，验收要求三项均为 0。小米 15 和 iPhone 当前缺机。
- [x] 安装器识别 NSMotionUsageDescription，RuntimeServices 接收 kTCCServiceMotion。K70 拒绝、授予、撤销后重启探针，原生 CMAltimeter.authorizationStatus 依次返回 2、3、2，TCCAccessRequest 依次返回 0、1、0。
- [x] 同版 IOHIDLib.plugin 工厂声明与设备姿态 QueueSize 已接入。K70 两轮 FastPath 直接读取真实姿态成功，映射已释放，四类传感器停止后均无新增回调。

## RunningBoard 原生断言与进程调度

按 [RuntimeBoard 实施顺序与验收](runtime-board.md#实施顺序与验收)推进。以下编号对应专项步骤。

- [x] 1. K70 标准 APK 已验证键盘通信、场景焦点与 RTI 事件投递。无注入 TextProbe 的 First、Second 顺序输入 1、2，两个字段分别保留一个字符，焦点与选区跟随当前控件。
- [x] 2. 短任务、播放与定位共用执行记录。通过[运行原因查询](runtime-board.md#如何核对后台执行原因)按目标代次、持有者、令牌和期限核对仍有效的资格。
- [x] 3. 已验证多属性失败回滚、重复提交、乱序撤销和原生 RBS 预警与失效回调。K70 服务重建后旧令牌清除，应用原 PID 重连，DNS 和 Trust 双客户端请求通过。UIKit 第 25 秒收到到期回调并主动释放，音乐应用在服务重建后同代恢复播放断言。
- [x] 4. 定位服务重建与后台资格恢复。
  - [x] K70 已验证音乐抢占与同代恢复、跨面板定位、AppOps 单独撤销及恢复定位。Android 设置撤权与恢复见[真机协议对照](#corelocation-真机协议对照)。
  - [x] 专项标准 APK 的 [BoardProbe](testing.md#后台执行资格与定位订阅) 连续重建 RuntimeServices 两次，宿主 PID 3 → 16 → 17。原应用 PID 15、代次 11 和同一 CLLocationManager 保持不变，回调计数分别从 18 增至 19、38 增至 39。停止后定位令牌撤销，硬件请求从 4 降至 0。
  - [x] [主空间 K70 集成复验](runtime-board.md#主空间-k70-集成复验)通过。定位服务连续重建两次，原管理器自动恢复，停止后释放定位资格。DNS、Trust 双客户端与输入焦点恢复通过。
- [x] 5. K70 的 RuntimeMulti 主副屏独立响应触控。先关主屏仍可操作副屏，关闭最后一屏后短任务结束再挂起，重开保持原进程和代次。
- [ ] 6. 后台执行资格与真实会话验收
  - [x] [K70 硬件授权与断言回收](runtime-board.md#k70-硬件授权与断言回收)已验证 4、5、7、8、9、12、13、19、23 的申请与释放，麦克风、运动、蓝牙权限独立撤销与重新申请。无配件时拒绝原因 3，配件断开独立撤销已通过宿主测试。
  - [x] [K70 运动、录音与本机语音](runtime-board.md#k70-运动录音与本机语音)已验证运动采集、真实麦克风输入、后台录音、录音中限制 AppOps 和默认模式本机双向语音回环。
  - [x] [K70 分享扩展和远程视图](runtime-board.md#k70-分享扩展和远程视图)已验证独立进程启动、宿主切换、点击完成、断言回收和宿主退出清理。
  - [ ] 录音暂停与续录时核对实际采集状态、麦克风服务类型和录音断言。
  - [ ] 真实配件和蓝牙外设的连接、断开及执行资格回收。
- [ ] 7. 已接入资源策略。宿主测试覆盖双线程 CPU 上限、内存压力下按优先级选择候选、批次预算、退出保护、常亮状态同步和断连清理。K70 双线程 CPU 用量从 198.9% 降至 21.3%，撤销后恢复至 198.7%。已验证窗口常亮、Home 释放、最近任务恢复和主动关闭。待在真机内存压力下核对回收顺序和前台保护。补齐最低 CPU 保障，验证与上限同时生效及撤销后的调度。
- [ ] 8. K70 已观察到原生 LaunchPrefetch 请求，按代次向 ikernel 提交预读。宿主已验证失败重试、同代成功去重和旧代请求拒绝。[同机两次窗口创建与资源数据](runtime-board.md#k70-资源测量)已记录，按原生请求验证 App Nap 和应用预热，在同机对比首帧耗时、CPU 与内存开销。

### 已有能力与专项记录

- [x] RuntimeBoard 已将 UIKit 后台任务和音频播放断言交给 [RuntimeManager](../guest/runtime-manager/running-board.c) 统一调度。K70 验证普通应用的后台任务完成、撤销、挂起和同代恢复。宿主测试覆盖持有者退出、服务重建和进程代次变化。

- [x] 普通 IPA 的[原生音频数字输出](hostlink.md#音频输出)已在 K70 打通。VirtualAudio 先通过 Null_Device 初始化，再选择 RuntimeAudio 数字端口。普通首页启动的[音乐测试应用](testing.md#普通音乐应用与音频输出)可播放、循环、暂停、续播和切歌。AudioTrack 播放头已越过非静音 PCM，AudioFlinger 路由到扬声器。测试时系统媒体静音，外放听感待确认。
- [ ] 内建扬声器端口语义。[保护 DSP 与数字端口](hostlink.md#内建扬声器与数字端口)已核对，保留 phdm。待在 K70 用普通 IPA 核对 AVAudioSession 输出类型和 UID，验证依赖 BuiltInSpeaker 的应用。pspk 所需的 HAL 保护链尚未实现。
- [ ] K70 [外放验收](testing.md#普通音乐应用与音频输出)。核对播放、暂停、续播、停止和音轨释放，由用户确认实际听感。
- [x] 原生 audiomxd 通过 [MediaPlayback 断言](../guest/runtime-services/board/README.md#后台播放断言) 为目标应用申请执行资格。K70 验证普通 IPA 切到后台后持续播放超过 30 秒，暂停切后台后挂起，恢复时 PID、代次和位置不变，播放中结束应用可回收断言和音轨。
- [x] RunningBoard 已支持[应用状态订阅、死亡通知和独立进程宿主查询](../guest/runtime-services/board/README.md#进程状态与退出通知)。K70 验证多连接订阅、取消、退出分发和两个音乐 IPA 双向抢占。抢占方释放会话后，被中断方在后台以原 PID 和代次自动恢复。
- [x] RuntimeSceneHost 自身的死亡订阅在 K70 启动时返回成功。[守护进程探针](testing.md#守护进程状态与死亡通知)验证原生客户端收到 cfprefsd 的运行状态、终止状态和死亡通知，按需重启后同一监视器收到新进程的运行状态。

## 原生文本输入与 Android 输入法

关联 [TextInputService 文本输入子服务设计](../guest/runtime-services/text-input/README.md)。

- [x] RuntimeServices 登记 RTI 监听器，K70 通过普通 IPA 导入 TextProbe，确认无注入时 UITextField 聚焦、切换及失焦通知。
- [x] 接通键盘仲裁与 RuntimeSceneHost 工作区，核对端点型 RBSTarget 解析和首个 inputDelegate 绑定。K70 已确认原生 RTI 会话建立、切换和结束。
- [x] 用无注入 UIKit 样本确认 RemoteTextInput（RTI）的服务端点与会话建立条件。在 RuntimeServices 内验证向指定控件提交文本，核对实际内容、编辑通知和选区。
- [x] 单 APK 内为安装实例建立独立桌面快捷方式和最近任务。K70 已验证三个入口、同一图标重复启动、跨任务切换与原进程触控恢复。
- [ ] 跟进页面过渡期间偶发的黑色任务预览，验证 Android 进程重建、升级及卸载后旧入口失效、划掉任务仅关闭对应场景。
- [x] 通过 HostLink 对接 Android 输入法，按场景和 RTI 会话路由编辑操作。移除应用内文本输入 Hook 和旧的全局焦点路由。

### 密码框原生编辑

按[密码输入与原生编辑职责](password-input.md)推进。

- [ ] 对照普通文本密码框与安全数字键盘，确认原生输入管理器选择、直接插入、退格和拼写标注处理路径。
- [x] UIKit 原生标记区处理组合与确认，Guest 移除预编辑计数和先删后插。宿主回归覆盖组合确认、取消、退格、旧连接失效和首次场景校验延迟。
- [x] K70 TextProbe 2.0 验证数字直输逐键掩码、三字符选区替换、九宫格取消组合和单次点按切换控件。
- [x] [iOS 模拟器对照](password-input.md#ios-原生重聚焦对照)确认安全文本框重新聚焦后首次插入先清空再写入，K70 与原生行为一致。
- [x] K70 确认英文候选长度与掩码数一致，数字连续退格至空、重新输入和移动光标后插入通过。
- [x] K70 英文逐键掩码、连续两组确认、取消下一轮组合、首次退格与快速退格至空通过。
- [x] K70 与 iOS 27.2 模拟器均复现[首次确认带样式标记](password-input.md#首次确认带样式标记)时选区 2→0→2，第二轮正常追加。
- [x] K70 单密码框[即时校验](password-input.md#即时校验)首轮只提交一次，长度 2→0→2，非空校验失败后恢复，下一轮追加至 4。
- [ ] 对照原生双密码框同时存在时的确认行为，区分联动填充和输入路由。

### 验收

- [x] K70 标准 APK 导入 TextProbe，验证原生输入框中文选词、英文、删除、密码掩码、换行、搜索与键盘收起重开。应用未加载文本输入桥，键盘只显示一份。
- [x] K70 普通框选中 `a😀b` 的 UTF-16 范围 1…3 后经九宫格选词替换为 `a好b`，光标在 2。普通英文退格至空后在同一会话继续输入。单击切换到第二个密码框后首字符进入新目标。
- [ ] K70 本地网页未加载。WebContent、GPU 扩展已部署，LaunchServices 查询两者的 appex 记录返回 `-10814`，单行、多行与富文本编辑待验。
- [x] 宿主测试覆盖 RTI 选区与提交顺序、跨屏返回、面板重连、服务实例替换和 Android 旧 InputConnection 失效。
- [x] K70 服务重建后切换到另一控件建立新会话，未重放旧组合。切换至 UIKitProbe 再返回时旧会话结束，新会话接收编辑。
- [x] 小米 15 验证服务重建后普通框、密码框原焦点恢复并继续输入；结束编辑后重建不弹键盘。TextProbe 切换至 UIKitProbe 再返回，无须触屏即可显示正文和键盘，原框可继续编辑。
- [ ] 双屏移除返回、面板传输独立重连待真机验证。

## Android 系统返回

- [x] 移除应用内返回动态库、启动注入及 RuntimeControl 返回请求。Android 通过现有触控链路向目标面板投递左缘侧滑。
- [ ] 宿主已覆盖按起点选屏、按键焦点和目标失效取消。在主副屏切换、断连重连及不同厂商系统上回归手势进度和取消。根页通过 Home 离开。

## Guest 视频编解码服务

按 [24B156 请求路径与自研服务设计](video-service.md)推进。首个里程碑是普通 Guest 客户端通过远程服务完成 H.264 编码和解码。

- [x] 在隔离 Guest 中区分插件注册、能力查询和远程会话。确认三个服务名，验证视频服务身份下的本地编码出帧和原生解码回退。
- [x] [隔离探针](video-service.md#隔离协议探针)包含三个普通客户端用例和独立视频角色。宿主已验证声明解析、Mach 端口分发与回复权回收。
- [x] 分离宿主编码分派与解码准入，视频角色按宿主握手打开解码设备。宿主已验证仅编码分派、编码传输及 AVC 解码传输排空。
- [ ] 在 K70 上分别记录首条消息、端口与缓冲区描述符、属性、异步回调、排空和错误响应，固化协议对照用例。
- [ ] 在正式 RuntimeManager 声明中登记同一 `runtime-services --video` 任务的三个端口，按需启动自研视频进程。验证并发查找、断连、端口重建和基础宿主独立存活。
- [ ] 接通远程 AVC 编解码与 Android MediaCodec。验证普通客户端双向单帧和不支持的会话参数。
- [ ] 接入 HEVC、`ftvc` 和 HEIC 请求。分别验证 Main10、P010、帧重排、强制关键帧、图片实际像素和透明 HEVC 的 Alpha 值。明确图片与透明图层的自研处理路径。
- [ ] 验证多客户端并发、拖动、排空、服务重启和缓冲区回收。按客户端能力查询结果确定解码插件是否随包交付。
- [ ] 标准 APK 验证真实应用播放、录制或导出。在原版 CarPlay 接收端验证出图、触控、音频及断开重连。远程路径覆盖已有能力后，移除 iOS 解码注册 Hook 及对应地址表，单独回归 macOS 路径。

## Guest CMake 构建迁移

按 [Guest CMake 构建设计](guest-cmake.md)迁移，正式构建入口保留 Gradle Wrapper。

- [x] 独立试编 `H264H7.videoencoder`，确认 arm64e、安装名、导出入口、签名和无改动重建行为。
- [x] 建立 Guest CMake 工程与 iPhoneOS 工具链，接入 Gradle 协议生成和 Ninja 构建目录。先迁移视频插件、IPC 与 XPC 静态库，验证单目标构建和聚合构建共用目标定义。
- [x] 迁移 Manager、Services、安装器、场景宿主及配件程序。覆盖混合 ARC、部署版本、嵌入 plist、签名权限和 DER，验证单源文件及公共头增量重建。
- [x] 迁移动态库和音频驱动。对照 12 项正式产物的路径、架构、依赖、签名权限，验证只修改权限或 Info.plist 也会重新签名。
- [x] 迁移 Debug 诊断与独立目标，逐个切换测试脚本和文档中的调用方，清理已无使用方的编译脚本与临时归档逻辑。
- [x] 从空构建目录并行请求 Debug 和 Release，核对两份 APK 的 12 项正式产物、Release 诊断隔离和音频签名文件缺失后的恢复。
- [x] K70 覆盖安装 Debug APK，验证服务启动、应用渲染、触控、音频输出链路。隔离探针验证 VideoToolbox 枚举和插件注册。
- [x] 主线 `c6fd69f` 已通过 Debug、Release 联合构建、12 项正式产物归档对照、Release 诊断隔离和 Debug APK 签名验证。
- [ ] 物理断开测试设备后，从空构建目录复验 Debug 和 Release，确认正式构建不依赖设备。
