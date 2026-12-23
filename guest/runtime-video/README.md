# RuntimeVideo 视频编码

RuntimeVideo 向 iOS 24B156 的 VideoToolbox 注册 AVC 编码器。输入采用视频范围的 NV12 像素缓冲区，每帧返回一个 CoreMedia 样本，保留显示时间戳与时长。宿主请求禁用 B 帧，在返回 H.264 参数集前检查首帧同步输出。

[Gradle 构建](../../docs/build.md)将客体库打入 APK。独立 BackBoard 探针在固件包含 airplayd 时启动 VideoEncoderHost。每次隔离启动使用独立的抽象 Unix 套接字，双方核对对端 UID。客体打开 `/dev/idroid-video-encoder` 并读取一个字节的协议版本。

## AVC 数据流

整数均采用网络字节序。客户端发送四字节标记 `EAVC` 和两个 32 位整数表示的宽、高。服务端先发送 SPS、PPS 长度，再发送两个原始参数集。

客户端按帧发送一个同步帧请求字节（0 表示普通编码），随后发送紧密排列的 Y、UV 平面。响应长度为 32 位有符号整数，正数表示关键帧，负数表示依赖帧。载荷是 Annex B 访问单元。RuntimeVideo 将 NAL 起始码转换为 CoreMedia 需要的四字节长度。

## 隔离编码探针

准备好客体测试根目录和已配对的接收端后执行：

```sh
ANDROID_SERIAL=DEVICE scripts/run-carplay-desktop.sh --wireless --seconds 300
```

检查场景宿主日志中的设置助理处理结果与原生图层挂载结果。将 guest.log 中的 `RuntimeVideo MediaCodec frame=` 与 `adb -s DEVICE logcat -d -s iDroidEncoder:I` 返回的编码器名和帧数对应。分别验证虚拟帧缓冲区连接及接收端解码，最终以接收端实际画面为准。

## 已知限制

实现依赖该固件的 arm64e CoreMedia 类布局。MediaCodec 采用 30 fps、一秒关键帧间隔，码率根据画面尺寸计算。尚未实现按会话控制码率或通过客体 VideoToolbox 工厂进行 HEVC 编码。
