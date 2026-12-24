# 本机进程通信基础模块

IPC 位于单个 `:app` 工程内。HostLink、GPU、Display、RuntimeControl 分别调用适合自己运行环境的基础实现。依赖方向由业务模块指向 IPC。服务发现、消息类型、设备注册、会话状态、重放与重连策略归各业务模块。

| 实现 | 公共能力 | 使用方 |
| --- | --- | --- |
| [原生 Unix 域套接字](../app/src/main/cpp/ipc/unix.c) | 文件系统及抽象地址、绑定、监听、连接 | HostLink、GPU、Display 和显示中继 |
| [原生描述符传递](../app/src/main/cpp/ipc/descriptor.c) | 封装 SCM_RIGHTS、接收并转移所有权、借用单个描述符、关闭多余描述符 | GPU 返回资源、Display 栅栏和显示中继 |
| [原生流传输](../app/src/main/cpp/ipc/transport.cpp) | 同 UID 校验、失效端点清理、完整读写和描述符管理 | ikernel 硬件设备 |
| [Android IPC](../app/src/main/java/dev/iosruntime/ipc/) | LocalSockets 连接与关闭、FilesystemLocalServer 监听和唤醒、SocketLink 持有可重连的流式连接 | GPU 就绪检测、面板、音频、网络、蓝牙、定位、视频、证书、配对和应用控制 |
| [Guest IPC](../guest/ipc/unix.c) | Darwin 套接字连接、完整读写、短读写与 EINTR 处理 | 场景控制、输入、无线配对和证书验证 |
| [协议生成器](../scripts/generate-protocol.py) | 由字段定义生成同一业务协议两端的消息结构、长度计算和编解码 | [协议生成任务](build.md#本机协议生成) |

## 接口与链接

Android 和 Guest 分别构建[独立 IPC 静态库](build.md#ipc-静态库)。原生公共头声明接口，实现位于同目录的 C 或 C++ 文件。库不引用 HostLink、RuntimeControl 或配对协议。每个业务模块从自己的 schema 生成头文件和实现文件，按目标 ABI 编译链接。

## 所有权与消息边界

流式连接由一个读取方确定消息边界。Android 监听器跟踪已接入的会话，停止时用 shutdown 唤醒阻塞的 accept、read 或 poll，工作线程退出时关闭自己持有的连接。工作区结束时回收该次启动拥有的端点。设备停止订阅只解除相应路由，其他逻辑设备仍可使用共享连接。

GPU 与 Display 使用 SOCK_SEQPACKET 保留包边界。发送描述符时调用方保留所有权；接收方处理所需的描述符，关闭未使用的副本。显示中继转发控制消息后释放本地副本。AHardwareBuffer 句柄、同步栅栏与 SurfaceControl 的提交和释放仍由显示模块管理。
