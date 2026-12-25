# HostLink 硬件设备桥接

Debug 和 Release 首页都从应用私有目录 `files/runtime/root/private/var/tmp` 建立本机流式 Unix 域套接字。Guest 通过挂载根目录看到 `/private/var/tmp`。Android 端统一由 HostEndpoints 定位，ikernel 接收完整路径。跨进程传递图形缓冲区和视频帧继续使用原有 Unix 域套接字及共享内存。应用联网、外部 CarPlay 网络与 Guest 内部 Mach/XPC 各自独立。

| 端点 | 监听方 | 连接方与用途 |
| --- | --- | --- |
| hl-panel | ikernel | PanelLink 发送触控和编辑操作，TextInputService 发布分屏编辑状态，Guest 设备订阅前台和触控 |
| hl-audio | ikernel 音频设备 | AudioLink 读取格式并消费 PCM |
| hl-wifi、hl-bluetooth | ikernel 对应设备 | 无线面板连接 Android Wi-Fi 服务和 RFCOMM |
| hl-location | AndroidLocationBridge | Guest 订阅定位与传感器数据 |

## 通道划分

同一对端的低频消息按协议类型或操作码分发。面板由 ikernel 监听，显示电源、键盘焦点和触控共用同一条 Android 连接。TextInputService 以 PanelControl 版本 2、订阅号 3 注册。PanelFocusInput 携带屏幕、会话和 EditorState，零会话清空对应屏幕。面板向重新连接的查看端重放有效焦点，向当前会话所属服务转发 PanelText，断开服务时清空其焦点。编辑和触控事件只投递一次。网络连接在首个 Guest 进程启动前初始化，网络状态和扫描、Wi-Fi Direct、mDNS 共享该连接，通过操作码路由，扫描和发现结果携带命令序号。暂停其中一个服务不关闭其他服务的通道。

音频 PCM 与蓝牙 RFCOMM 都是持续字节流，各自独立处理背压。蓝牙 HostLink 每条连接先发送生成协议中的 `BluetoothPeer` 首部，携带实际远端蓝牙地址；该首部只在 Android 与 Guest 之间传输，不进入 RFCOMM。RuntimeServices 消费首部后以远端地址创建原生 ACC 连接，再原样转发 iAP2 字节。LocationService 汇总各应用的位置与罗盘需求，MotionService 根据 hl-panel 的采样间隔通过 hl-location 汇总运动订阅。

## 音频输出

普通应用使用原生 AVAudioSession 和播放器。RuntimeManager 按 Mach 服务请求启动 audiomxd，无需车载连接。RuntimeBoard 按进程实例提供 Info.plist 字段，后台执行资格由 RuntimeManager 管理。

audiomxd 加载固件的 [VirtualAudio.plugin](dependencies.md#原生虚拟音频设备) 管理虚拟设备与路由，同时加载 [RuntimeAudio](../guest/runtime-audio/) 提供三台逻辑设备。VirtualAudio 初始化期间只允许有限的设备 UID，通过 `Null_Device` 和 `null` 传输类型建立初始路由。序列化上下文就绪后才枚举普通设备。空设备有独立时钟和客户端计数，不打开 HostLink。

`RuntimeAudio` 通过 HAL 的 HDMI 数字输出类型交付立体声，Guest 可见端口为 `phdm`。Android 负责实际扬声器选择和硬件保护，无需外接显示器。数字输出的首个客户端 StartIO 打开 `/dev/idroid-audio`，使用生成的 HostLink 编码器写入格式头。WriteMix 交付 48 kHz 双声道 Float32 PCM，最后一个客户端 StopIO 关闭设备。RuntimeService 在 Guest 运行期间持有唯一的 AudioLink，按格式创建 AudioTrack 并处理部分写入。面板重建和车载连接变化不影响音频设备。独立探针由面板持有 AudioLink。蓝牙扬声器由 Android 选择，Guest 不加载依赖 bluetoothd 的 BTAudioHALPlugin。音频传输不判断进程是否可以挂起。

内置输入设备 `DigitalMic` 由 VirtualAudio 发布为 `pmbi`。仅手机的 audiomxd 可打开 `/dev/idroid-mic-demand` 和 `/dev/idroid-mic-pcm`。两个私有 FIFO 分别传递 HAL 的读请求和 48 kHz 单声道 Int16 PCM，均位于 Guest 根目录外。MicrophoneLink 收到读请求后核对权限和 AppOps，给 RuntimeService 增加 microphone 类型并打开 AudioRecord。HAL 将同一单声道样本复制到原生输入图所需的四个 Float32 通道，欠载部分填零。最后一个客户端停止、授权失效或读请求中断超过 300 ms 后释放采集和麦克风前台类型，保留同时使用的定位类型。

### 内建扬声器与数字端口

24B156 的 VirtualAudio 将 UID `Speaker` 发布为 `pspk`。该路径选择 `speakerProtectionType = 3`，创建 `DSPGraphChain_HAL_SpeakerProtection`，向 HAL 写入 `hdsp/outp/0` 时收到 `1852797029 (nope)`。RuntimeAudio 没有实现该保护链，不能仅靠改 UID 或接受属性写入提供内建扬声器语义。现有 `phdm` 虚拟流记录为 `DSP chain 'none'`、`HAL DSP override 'no'`，满足普通立体声输出。

[端口验收](testing.md#普通音乐应用与音频输出)分别读取 VirtualAudio 的流类型、应用的 `AVAudioSession.currentRoute.outputs` 和 Android 播放头越过非静音帧时的 `AudioTrack.getRoutedDevice()`。Android 选择内建扬声器时，应用仍可能只看到数字端口。

## 设备与连接

面板按工作区注册 HostDevice。每个 HostDevices 在所属线程记录启动顺序，蓝牙授权回调只启动一次。启动异常时连同部分启动的设备一起逆序关闭。回到首页保留面板，销毁面板时停止设备并解绑服务。定位订阅跟随可见状态，运动传感器随订阅启停。[IPC 基础模块](ipc.md)的 SocketLink 分别持有面板、音频和网络连接，断开后通知设备释放当前会话资源，再连接同一端点。Wi-Fi 和蓝牙分别管理网络回调、热点和 RFCOMM。停止时先标记关闭，再关闭套接字并终止重连。

原生 IPC 的 transport 负责监听、同 UID 接入及完整读写。面板读取器先消耗已经缓冲的变长载荷，再开始下一条消息。输入订阅者通过 IDNP 登记，首次收到 IDFG 前台状态，后续按序接收 IDFG 和 IDTC。

蓝牙 RFCOMM 每次只向原生 Guest 栈交付一个会话。已配对设备重连时，Android 关闭旧会话的 RFCOMM 和 HostLink socket，释放双向阻塞读，等待两条转发线程退出后再连接新的 HostLink。停止 Runtime 时同时回收当前会话与等待交接的新连接，停止接受连接；Java 层只转发字节流，iAP2 协议仍由原生 accessoryd 处理。
