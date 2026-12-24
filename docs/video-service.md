# Guest 视频编解码服务设计

普通应用使用原生 VideoToolbox 客户端。RuntimeManager 按需启动同一份 `runtime-services` 的独立视频进程，由项目实现端口协议、会话和帧交付。Android MediaCodec 提供硬件能力。首个交付目标是普通客户端通过服务完成一帧 H.264 编码和解码。

## 24B156 的请求路径

在小米 15 的隔离 Guest 根目录中，每组请求启动一个新客户端。用 RuntimeManager 记录 Bootstrap 查询，在测试插件中记录注册、工厂调用和样本回调。对照组分别初始化 CoreMedia 的视频服务身份和 AirPlay 服务身份。固件的 `SeparateCodecProcess` 和 `SeparateCodecProcess_Encode` 均已启用。

| 客户端行为 | 观察结果 | 对实现的要求 |
| --- | --- | --- |
| `VTCopyVideoEncoderList`、`VTCopyVideoDecoderList` | 进程内加载插件，测试环境分别列出 10 和 23 项 | 枚举结果与可成功创建的会话分开记录 |
| `VTIsHardwareDecodeSupported` | 进程内查询。注册测试工厂后 AVC、HEVC 均返回真，工厂仍可拒绝会话 | 能力声明须与宿主可用格式一致 |
| `VTCompressionSessionCreate`，`ftvc`、`avc1`、`hvc1` | 查询 `com.apple.coremedia.videocodecd.compressionsession`。先枚举或要求硬件加速仍查询同一端口 | 三种类型共用编码入口 |
| `VTDecompressionSessionCreate`，H.264、HEVC | 查询 `com.apple.coremedia.videocodecd.decompressionsession.xpc` | 优先对照视频会话的连接、回调和共享帧传递 |
| ImageIO 读取 HEIC 像素 | 查询 `com.apple.coremedia.videocodecd.decompressionsession` | 单独对照静态图请求，不能直接将两个名称设为别名 |

调用端加载插件后仍会查找远程端口。隔离副本关闭上述两个开关后，查询改到 `com.apple.coremedia.compressionsession` 和 `com.apple.coremedia.decompressionsession`，仍需远程服务。正式配置沿用固件默认值。

视频服务身份下，三个编码工厂都在调用进程执行。640×480 NV12 黑帧经独立 VideoEncoderHost 和 MediaCodec 返回的首帧分别为 103、103、130 字节。解码对照中，高优先级测试工厂被选中并主动拒绝后，原生路径成功创建 AVC 会话、输出 64×64 HEVC 帧并读取 128 像素宽的 HEIC 图像。该对照只验证本地工厂选择和回退。

## 进程与职责

```text
普通应用、系统应用
    ├─ VideoToolbox 枚举与能力查询 → 进程内插件
    └─ VideoToolbox / ImageIO 会话请求
          │ 查询服务名 → RuntimeManager（登记、激活、退出回收）
          │ 客户端持有服务端口后直接通信
          ▼
RuntimeServices 视频进程（runtime-services --video）
    ├─ 编码、视频解码、图片解码三个入口
    ├─ 客户端连接、会话队列、回调端口、帧与缓冲区
    └─ 宿主通道 → ikernel 设备桥接 → avc.sock
                                      ├─ VideoEncoderLink → MediaCodec 编码
                                      └─ VideoDecoderLink → MediaCodec 解码
```

在 [providers.plist](../guest/runtime-manager/providers.plist) 的 `Providers` 增加一个独立任务 `dev.iosruntime.video`，使用 `ProgramArguments` 传入 `/usr/local/bin/runtime-services` 和 `--video`。三个名称归同一任务，分别 check-in，端口关闭后重建。沿用 [RuntimeManager](../guest/runtime-manager/main.c) 按任务共享 PID 的逻辑。首个查询激活服务，后续并发查询等待各自端口就绪。普通播放无需连接车机。

[RuntimeServices](../guest/runtime-services/main.m) 在启动通用子服务前分流参数。视频进程只初始化 `guest/runtime-services/video/`，基础宿主继续运行 DNS、Trust 和 RuntimeBoard。复用同一个 Mach-O，单独回收编解码会话占用的内存和硬件实例。视频进程退出时仅重置其端口，客户端重新创建会话。正常停止由 RuntimeManager 统一管理。

服务端的消息解析、会话状态、帧调度和错误响应均由项目实现。沿用 [Guest XPC 库](../guest/xpc/README.md) 和 Mach 基础通信。苹果原版 `videocodecd` 与 `VT*SessionServerStart*` 均不参与服务。探针中的 CoreMedia 身份初始化仅用于对照。视频服务不调用高层 VideoToolbox 会话 API，避免请求再次路由到自身。

## 协议与会话

三个端口分别建立最小客户端用例。先对照连接和首条请求，记录消息种类、操作标识、同步回复、异步端点、端口权利及共享内存描述符。以实际消息决定哪些入口复用 XPC 监听器、哪些直接接收 Mach 消息。将可复现的字段与预期响应写入测试，区分客户端发出的字段和服务端分配的标识。端口名只能确认路由，不能确定报文格式。

| 阶段 | 视频服务职责 | 验收信号 |
| --- | --- | --- |
| 建立连接 | 保存回调端点，按连接管理会话；不同客户端可使用相同的局部编号 | 两个进程同时创建、关闭会话互不影响 |
| 创建与配置 | 读取格式描述、尺寸、参数集、像素格式和必要属性，向宿主申请实例 | 客户端获得会话或可识别的失败状态；未支持的属性不返回虚假成功 |
| 提交与完成 | 每会话串行提交，异步回收结果；按帧标识关联源帧、PTS、时长和同步帧标志 | 重排帧与原请求对应，输出顺序符合客户端约定 |
| 排空与失效 | 停止接收新帧，完成待交付帧后回复排空；失效、断连时取消未完成工作 | 不重复回调，释放端口、映射、套接字和 MediaCodec 实例 |

帧数据从业务控制消息中分离。先按客户端实际交付的 IOSurface、内存对象或样本描述符取得有效数据，保留引用直到消费完成。首版沿用现有宿主复制路径，按平面宽度和步幅处理，解码输出按客户端要求交付可读缓冲区。等待硬件或缓冲区时只阻塞所属会话。像素正确、背压和退出回收通过后，再评估共享表面优化。

## 宿主与插件衔接

- 编码复用 [RuntimeVideo](../guest/runtime-video/README.md) 的帧格式与 [VideoEncoderLink](../app/src/main/java/dev/iosruntime/ikernel/VideoEncoderLink.java)。`ftvc`、`avc1` 使用 `EAVC`，`hvc1` 使用 `EHVC`。抽取不依赖插件注册的传输代码供服务和插件链接。首版输入为 8 位 NV12，区分 `420v` 与 `420f`。保留强制关键帧、参数集和源时间戳。
- 解码遵循 [AvcProtocol](../app/src/main/java/dev/iosruntime/ikernel/AvcProtocol.java)，`IAV1` 表示 H.264，`IHV1` 表示 HEVC。对照现有 [avc.cpp](../app/src/main/cpp/kernel/avc.cpp) 的参数集、位深、重排与排空。HEVC Main、Main10 和 P010 分开验收。现有共享表面 ioctl 限于 macOS 路径，不能直接当作 iOS 能力。
- [VideoDecoderLink](../app/src/main/java/dev/iosruntime/ikernel/VideoDecoderLink.java) 当前在读取编码标记前就可能按解码能力结束连接。拆分硬件能力声明与请求分派，覆盖仅有编码能力的设备；独立编码探针不经过这一分支。
- [bsd.cpp](../app/src/main/cpp/kernel/bsd.cpp) 当前检查解码器注册位和可执行路径。新服务按实际宿主能力和视频任务身份打开设备，同路径的基础宿主不应被识别成视频进程。迁移后移除 iOS 对 [signals.cpp](../app/src/main/cpp/kernel/signals.cpp) 注册拦截及 [固件地址表](../app/src/main/cpp/kernel/avc.h) 的依赖，保留 macOS 路径。
- 保留 `H264H7.videoencoder`。自定义文件名 `RuntimeVideo.videodecoder` 在本版未自动加载，空闲的 `H264H6.videodecoder` 可触发 `H264H6Register`。只有确认客户端需要解码能力声明且宿主能兑现时才交付解码插件。插件不替代远程服务。

## 与构建迁移的关系

[Guest CMake 迁移](guest-cmake.md)期间，视频代码随 RuntimeServices 的当前构建入口交付。传输实现只维护一份源码，插件与服务各自链接，注册入口只属于插件。进程角色由运行参数选择，避免增加第二份服务程序。协议探针和测试插件只进入诊断目标。

## 验收与已知限制

标准 APK 从空工作区启动。使用相同输入分别记录客户端请求、服务端收到的操作、宿主实际编码器或解码器、首帧、排空及释放。先完成 AVC 双向单帧，再验证 HEVC、连续播放、拖动、并发、客户端退出和视频进程重启。外接设备另验原生 CarPlay 会话及接收端出图。

当前随包根目录缺少原版服务，普通客户端编码创建返回 `1102`，视频解码在远程连接阶段出现客户端异常，HEIC 能读尺寸但取不到像素。服务身份探针未覆盖真实远程会话或原版 airplayd 的内部选项。透明 HEVC 样本的参考 Alpha 为 127，Guest 原生对照和测试插件回退均为 255。HEIC、透明通道和普通视频分别验收，不能将可解码主图层视为透明度正确。移除现有 iOS 拦截前必须证明远程路径覆盖原有播放能力，并明确处理这些格式。

实施顺序见[视频服务待办](todo.md#guest-视频编解码服务)。
