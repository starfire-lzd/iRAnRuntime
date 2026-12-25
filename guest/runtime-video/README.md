# RuntimeVideo 视频编码

iOS 24B156 的 VideoToolbox 枚举编码器时加载 `/System/Library/VideoEncoders/H264H7.videoencoder`，调用 `H264H7EncoderRegister` 注册 `ftvc`、`avc1` 和 `hvc1`。插件按进程注册一次，创建编码会话时才打开宿主通道。输入支持 NV12 的 `420v` 和 `420f`，后者转换到视频范围。每帧返回一个 CoreMedia 样本，保留显示时间戳与时长。宿主请求禁用 B 帧，在返回参数集前检查首帧同步输出。

[Gradle 构建](../../docs/build.md)将系统插件打入 APK。独立 BackBoard 探针在固件包含 airplayd 时启动 VideoEncoderHost。每次隔离启动使用独立的抽象 Unix 套接字，双方核对对端 UID。客体打开 `/dev/idroid-video-encoder` 并读取一个字节的协议版本。

## 编码会话与数据流

整数均采用网络字节序。客户端发送四字节标记和两个 32 位整数表示的宽、高。

| VideoToolbox 请求 | 宿主标记 | 参数集响应 | CoreMedia 样本 |
| --- | --- | --- | --- |
| `ftvc`、`avc1` | `EAVC` | SPS、PPS 长度，随后是两个原始参数集 | H.264 |
| `hvc1` | `EHVC` | 总长度，随后是包含 VPS、SPS、PPS 的 Annex B 数据 | HEVC |

客户端按帧发送一个同步帧请求字节（0 表示普通编码），随后发送紧密排列的 Y、UV 平面。响应长度为 32 位有符号整数，正数表示关键帧，负数表示依赖帧。载荷是 Annex B 访问单元。RuntimeVideo 将 NAL 起始码转换为 CoreMedia 需要的四字节长度。

## 共享宿主传输

[transport.h](transport.h) 提供插件与 RuntimeServices 共用的静态传输实现，只依赖 Foundation、CoreVideo 和 POSIX，不执行 VideoToolbox 注册或创建会话。调用方负责持有和关闭文件描述符：

1. `runtimeVideoOpenEncoder()` 打开设备并完成协议版本握手。
2. `runtimeVideoConfigureEncoder()` 发送格式和尺寸，返回 AVC 参数集或 HEVC Annex B 数据及长度。
3. 发送一个强制关键帧字节，调用 `runtimeVideoWritePixels()` 按平面步幅发送 NV12，再用 `runtimeVideoReadFrame()` 读取 Annex B 帧与关键帧标志。
4. `runtimeVideoEachNAL()` 与 `runtimeVideoLengthPrefixedSample()` 供参数集和样本转换使用。

共享代码不依赖插件构建目标。使用它的构建任务须将该头文件计入输入；插件构建已按目录追踪。

宿主回归使用 socketpair 校验 AVC/HEVC 请求、参数集、关键帧标志、Annex B 转换、NV12 步幅与全范围转换，不打开 Guest 设备：

```sh
python3 -m unittest discover -s tests/video -p test_transport.py -v
```

该测试需要 macOS、Xcode 命令行工具及系统 Foundation/CoreVideo，编译产物位于 `build/video/transport/`。

## 隔离编码探针

准备好客体测试根目录和已配对的接收端后执行：

```sh
ANDROID_SERIAL=DEVICE scripts/run-carplay-desktop.sh --wireless --seconds 300
```

检查场景宿主日志中的设置助理处理结果与原生图层挂载结果。在 guest.log 确认 `RuntimeVideo ftvc registration status=0`，再将 `RuntimeVideo MediaCodec frame=` 与 `adb -s DEVICE logcat -d -s iDroidEncoder:I` 返回的编码器名和帧数对应。分别验证虚拟帧缓冲区连接及接收端解码，最终以接收端实际画面为准。

## 已知限制

实现依赖该固件的 arm64e CoreMedia 类布局。MediaCodec 采用 30 fps、一秒关键帧间隔，码率根据画面尺寸计算。编码依赖 Android 10 及以上系统提供支持相应尺寸和 NV12 的硬件编码器。当前只支持 8 位 SDR 输入，尚未实现按会话控制码率。
