# GPU 硬件渲染与诊断

AndroidRuntime 在 Android 上执行 iOS 的 Metal 命令。APK 的构建入口、第三方源码获取方式与驱动准备见[图形桥接](../README.md)。本文说明移植自 iDroid 的图形协议、驱动兼容策略和独立实验。上游设备数据与本项目的 [APK 验收记录](../../../docs/testing.md)分开统计。

## 图形链路

```text
客体应用 Metal
    │
    ▼
reims-graphics.bundle  客体图形驱动
    │ IOKit 用户客户端
    ▼
ikernel                设备注册、命令转发和内存映射
    │ 套接字
    ▼
gpu-host               上下文、控制环、共享事件和区域内存块
    │ libreims_vgpu.so / metal2vulkan
    ▼
Android Vulkan         GPU 执行与 AHardwareBuffer 输出
    │ 显示中继
    ▼
SurfaceControl         Android 图层呈现
```

[reims-vgpu](https://github.com/steelbrain/reims-vgpu) 的客体驱动位于固件的 `/System/Library/Extensions/`。Metal 根据 ikernel 发布的 RgfxAccelerator 加载它。ikernel 经 `--gpu SOCKET` 指定的套接字转发调用并映射宿主提供的内存。每次交换的表面绘入 AHardwareBuffer 后交给 Android 图层。

## 目录与来源

| 路径 | 用途 |
| --- | --- |
| [sources.lock](sources.lock) | 上游仓库及各自固定的提交 |
| [patches](patches/) | reims-vgpu 的 Android 移植、metal2vulkan 驱动兼容、Mesa 图形缓冲区导入等补丁 |
| [host](host/) | GPU 宿主、显示与同步协议、Vulkan 驱动加载和适配 |
| [bundle](bundle/) | 客体驱动构建需要的 SDK 兼容头文件和 IOGPU 链接声明 |
| [record](record/) | 记录创建上下文前的设备信息。`--gpu-record FILE` 可返回设备对象，但不绘制图像 |
| [tests](tests/) | 独立设备实验和回归测试 |
| [perf](perf/) | 帧率、呈现时间和帧间隔分析 |
| [env.sh](env.sh) | 独立工具路径和 NDK 编译器环境 |

上游源码由 [gpu-sources.sh](../scripts/gpu-sources.sh) 放入工具目录的 `work/src/`。Android 目标使用 [rustup](https://rustup.rs) 管理，在 reims-vgpu 工作目录执行 `rustup target add aarch64-linux-android`，以便匹配仓库指定的工具链。构建 GPU 库本身与打包整个 APK 的输入不同，后者还需要[系统固件](../../../docs/dependencies.md)。

## 设备与驱动能力

图形桥接上游支持 Android 11 起的缓冲区标识管理，Android 12 起使用系统缓冲区 ID。AndroidRuntime 的最低系统版本以 [app/build.gradle](../../../app/build.gradle) 为准。

| 上游测试设备 | 记录的能力 |
| --- | --- |
| Adreno 840，Android 16 | 高通驱动 Vulkan 1.4.295 |
| Pixel 9a，Mali-G715 | 驱动 v1.r54p3，Vulkan 1.4.343 |
| MT6995，Mali-G2 Ultra NX MC12 | 驱动 v1.r56p0，Android 17 |
| Pixel 6，Mali-G78 | 驱动 v1.r54p3，Vulkan 1.4.305，降低能力要求后应用可用 GPU，窗口服务由 CPU 合成 |

`--driver` 通过 libadrenotools 加载随包驱动。`--adapt` 通过扩展或等价命令实现旧版 Vulkan 所缺的操作。Vulkan 1.1、1.2 设备还要检查缓冲区设备地址、时间线信号量和描述符索引。降低能力要求的 `M2V_SMALL_FLOOR=1` 允许缺少 shaderOutputLayer，计算工作组仍需支持 512 次调用。

在独立 GPU 工具目录可单独构建适配器。完整的 driver 目标也包含适配器。

```sh
scripts/gpu-sources.sh reims-vgpu metal2vulkan libadrenotools
scripts/build-gpu.sh lib bundle host shim
```

上游实验先尝试正常能力要求，再尝试降低要求的系统驱动。原生 Vulkan 1.3 以上、只缺少着色器分层输出或 1024 线程工作组的设备可尝试完整合成并限制到 60 Hz。旧版驱动使用适配器时可让 backboardd 走 CPU。通过 `--gpu-only` 限定进程是隔离实验手段。实际 APK 的驱动、合成与设备策略由宿主代码管理。

## 设备呈现和时序

### 从交换到显示

`--trace-frames` 记录每个交换或呈现请求，包含拒绝和超时。它独立于 `-v` 与 `--trace`。仅在定位卡顿期间开启，测量正常性能时关闭。

每条 `frame:` 日志包含请求类型、IOSurface ID、内核 SwapEnd 时间 `swap_ns`、等待与释放事件、控制环序号 `seq`。表面会复用，同一帧应按时间和序号关联。独立 present 的等待与释放事件为 0:0。

| 字段 | 含义 |
| --- | --- |
| `state=drawn` | 画面已绘制 |
| `state=refused` | 宿主拒绝该帧 |
| `state=pending` | 等待超时，复制仍未完成 |
| `state=none` | 未尝试复制，包括等待失败或清屏 |
| `result=0x5` | 合并交换成功释放 |
| `result=0x2` | 合并交换回退到面板路径 |
| `0xe00002c7` | 独立呈现返回 kIOReturnUnsupported |

表面 0 请求清屏，显式清屏成功时结果为 0。隐藏显示也会触发清屏，但保留原请求的返回值。有旧画面时提交序号非零，否则可直接返回序号 0。清屏无需等待复制，通知时间为 0。

### 七个时间戳

`ns` 字段使用 CLOCK_MONOTONIC，按以下顺序记录：

1. 请求校验和线程调度准备完成，开始处理。
2. 生产者事件等待返回。独立呈现立即通过。
3. 获得呈现互斥锁。清屏时在 present_none 中获取。
4. 将呈现请求写入控制环，清屏时写入表面 0。
5. 等待复制返回并重新持锁，读取复制状态。
6. 呈现返回，包含性能提示和线程调度处理。
7. 完成请求处理，包含合并交换的释放，时间戳先于日志格式化。

零值表示未经过该阶段。相邻非零值之差分别对应生产者等待、前置检查与锁竞争、提交、窗口复制等待、呈现收尾、释放。复制等待包含调度和重新获取锁的时间。GPU 执行时间需查看命令缓冲区采样，物理呈现时间需查看 Android 显示反馈。`swap_ns` 到首个时间戳的间隔包含内核显示队列和 IPC。

### 节拍控制

Core Animation 的节拍要经过 BackBoard、图形翻译、GPU、显示缓冲区及 SurfaceFlinger。显示链路通过 IDPT 报告呈现栅栏时间和 SurfaceFlinger 的提前量。ikernel 在 IOMobileFramebuffer 帧信息中扣除提前量，使客体节拍与系统取帧相符。`--glass-lead US` 用于固定相位实验。

上游 Android 13 以上的 `--adaptive-phase` 实验根据近期慢帧和波动逐步调整提前量。判断余量时取事务准备和获取栅栏就绪时间中较晚的一项。迟到帧不能产生正余量。缺少截止时间、刷新率不一致或对端不支持时不采样，连续缺少样本后恢复原测量相位。固定提前量和关闭节拍控制优先。

- 在当前队列深度最近六次反馈中有三次错过或预计错过期限时，增加一个刷新周期。
- 运动中连续 16 帧满足更早取帧条件且余量至少为刷新周期的 1/12 时，可减少一周期。Android 提供截止时间时该条件也必须成立。
- 停顿四个刷新周期后，连续四帧满足条件即可降低深度。间隔达到 120 个刷新周期或客体周期变化时重置估计和深度。
- IDSH 用于声明是否反馈物理呈现时间和按目标时间显示。对端缺少相应能力时，分析日志先区分是否真的收到了时间反馈。

### 帧率与卡顿诊断

使用相同设备、分辨率、刷新率、手势和前台状态比较。区分客体每秒交换数、宿主提交数和 SurfaceFlinger 实际呈现数。开机后台活动、热降频、输入提升、日志开销及窗口失焦都会影响测量。持续 120 Hz 测试需先确认 Android 当前显示模式。

[perf/present.py](perf/present.py) 分析呈现数据，[perf/gaps.py](perf/gaps.py) 可用 `--min-ms 50` 筛查长间隔。上游的 boot-wait、drag、app-drag 和 cpu 脚本依赖各自的实验环境，用于启动等待、重复拖动和 CPU 观测。AndroidRuntime 的真机复跑按[测试入口](../../../docs/testing.md)执行。

| 诊断选项 | 能观察的行为 |
| --- | --- |
| `ikernel --log frames` | 进程调用时间、最慢选择器和错误计数，排除完成等待 0x107 |
| `gpu-host -v` | 按客户端汇总调用和交换耗时 |
| `--no-frame-hint` | 关闭性能提示会话，用于区分 CPU 调频影响 |
| `--trace-pipelines` | 记录管线 ID 与着色器名，设备丢失时可与同轮未完成工作对应 |
| `--trace-draws` | 记录渲染阶段、图元计数、裁剪区、纹理与颜色附件 |
| `--env M2V_TRACE_PASSES=16` | 每 16 个命令缓冲区采样一次 CPU 录制、提交、调度、回收和 GPU 耗时 |
| `--env REIMS_VGPU_LOG=warn,reims_vgpu::trip=debug` | 库内部命令缓冲区阶段日志，开启会影响帧率 |

`m2v-passes` 以纳秒记录渲染编码器 R 和计算派发 C。没有校准时间戳时显示 `start=? ns=?`，单个阶段仍可用查询对计算耗时。缺少查询对的区间显示问号。每次采样最多 256 个区间。耗时包括前序 GPU 等待。

例如 `DontCare+DontCare>1+0~6@0` 表示先清零并暂存，最终丢弃掩码 0x6 对应槽 1 和 2，中断次数为 0。掩码和中断次数作用于整个编码器。绘制日志示例：

```text
#68/f80i+1#69/f115p/--+2#6a/f55p/-- R1170x2532/LS {fixed_frag_lph_cph} s0,0+1170x2532*4 …
```

颜色 0 来自 IOSurface 对象 #68，像素格式 80，执行加载和存储。颜色 1、2 为独立纹理，格式 115、55，不加载也不存储。后缀 p、h、b、l、i、m、s、x、v 依次表示独立、堆、缓冲区、线性缓冲区、IOSurface、托管、共享、已打开的共享纹理和视图。大写表示临时附件。

## 附件原位读取

颜色反馈环依赖 VK_EXT_attachment_feedback_loop_layout、VK_EXT_attachment_feedback_loop_dynamic_state 和 VK_KHR_dynamic_rendering_local_read 及相应特性。只有读取反馈环的绘制才启用颜色反馈。瓦片读取还要求 VK_EXT_shader_tile_image 支持颜色读取及加速一致性访问。

Adreno 840 和 Mali-G715 等缺少反馈环的设备使用 Vulkan 渲染通道对象。颜色附件支持输入用途时，Metal 的 `[[color(n)]]` 在 GENERAL 布局中通过 subpassLoad 读取当前像素。

上游应用资源库与复制参考路径的差异由约 73,662 个像素降至 0，涉及以下行为：

1. 对 DontCare 颜色加载执行清零。
2. 有条件地启用[光栅化顺序附件访问](https://github.com/steelbrain/metal2vulkan/pull/62)。支持该能力时，首次加载屏障之后可跳过逐次绘制屏障。
3. 在首次原位读取之前使用 BY_REGION 屏障保证加载顺序。
4. 高通专有驱动对至少有一个颜色附件的单采样通道使用两个子通道，避免 FlexRender 直接模式与 GMEM 的差异。

不中断的通道可省略无需保留的 Memoryless 颜色、深度和模板附件的最终回写。多重采样解析时仍保留解析目标。首个绘制子通道使用继承渲染信息的次级命令缓冲区，主缓冲区在结束时据是否中断选择 DONT_CARE 或 STORE。

缺少光栅化排序的设备对符合条件的单采样原位读取或扩展范围混合分拆实例和三角形，用通道内屏障维持顺序。第一次分拆后，用 4×8 网格记录中间普通绘制裁剪区的并集。后续分拆不重叠时可跳过重启，仍需保留已标记区域。可能重叠或无法追踪时必须重启。Adreno 750 的材质层实验因此减少了 40% 至 50% 的重启。

完整记录的单三角形读取在普通绘制之后仍要重启。带可见性结果的绘制不参与分拆。顶点着色器读取绘制基址、顶点缓冲区实例步进不为 1 时保留实例组。

### 附件回归探针

上游 metalfetch 的参数次序如下。使用对应测试环境时保留参数位置。

```text
WIDTH HEIGHT FORMAT CELLS ROUNDS HEAP THREE SURFACE SHORT OVERLAP PLAIN MIXED NOSEED BLEND READ0 TILES DRAWS ROUNDED SMALL
```

HEAP 选择堆，THREE 增加 RGBA16Float 和 R32Float 两个临时附件，SURFACE 选择 IOSurface，SHORT 只绑定前两个颜色，OVERLAP 绘制重叠三角形。PLAIN 将临时附件改为 Private，MIXED 穿插仅写颜色 0 的绘制，NOSEED 省略初始填充，BLEND 开启混合。READ0 跨轮加载颜色 0，TILES 以 8×8 像素瓦片叠加，DRAWS 指定每格读取次数。SMALL 把每格两个方向的绘制范围都缩至 1/8，检查时应包含裁剪外像素。

## 内存导入与一致性

部分 ARM Mali 驱动具备 VK_EXT_robustness2 的 nullDescriptor。移植补丁按设备选择 robustImageAccess2、shaderClipDistance、shaderTessellationAndGeometryPointSize、multiViewport 和 vertexPipelineStoresAndAtomics。

在 Android aarch64 的 ARM 专有驱动上，开启 Shared 一致性并确认 vkMapMemory 在原地址映射导入页后，可使用非一致的 HOST_VISIBLE 内存，优先选择 HOST_CACHED。其他平台或驱动仍要求 HOST_COHERENT，无法直接导入时使用复制路径。

直接非一致导入的 EscapedCopies 无需 CPU 复制。可能越过绑定范围读取的命令通过 declare_read_block 声明提交前刷新，可能写入时通过 use_heap 声明完成后失效。只声明堆不触发缓存维护，已绑定纹理及缓冲区仍声明自身范围。

`--env REIMS_VGPU_TRACE=/absolute/writable/path` 在提交和完成时记录 rtmetrics，记录间隔至少 50 ms。`--trace` 只控制宿主命令缓冲区日志。比较原始区间、原子对齐区间和合并后的 union_ranges/union_bytes，配合 flush_ns、invalidate_ns 和错误标志判断范围放大。设备累计值也包含 Shared 内存池、暂存上传和零初始化。Adreno 830 上出现缓存维护调用并不能单独证明使用了直接非一致导入。

logicOp 和 dualSrcBlend 可按设备能力选择。缺少这些特性时 Copy 和 NoOp 仍可运行，其他逻辑运算或声明第二颜色输出的管线会失败。

## 双平面纹理与缓冲区复制

- RGB8_444_2P 和 RGB8_420_2P 首次使用时分配 RGBA16Float 中间图像。[4:2:0 存储](https://github.com/steelbrain/metal2vulkan/pull/57)保留全分辨率绿色平面，另一平面对每个 2×2 区域的蓝色和红色取平均。渲染目标宽高须为偶数。
- YCBCR8_420_2P、YCBCR8_444_2P、YCBCR10_420_2P 按范围与矩阵转换。Adreno 840 的[整数转换](https://github.com/steelbrain/metal2vulkan/pull/55)覆盖读取、最近采样和聚集读取。线性过滤沿用设备平面采样。
- [保留纹理用途声明](https://github.com/steelbrain/metal2vulkan/pull/60)。平面支持读取，着色器通过槽写入仍缺少存储元素。奇数尺寸的转换纹理可以创建和读取，但不能用作 4:2:0 渲染目标。
- WebKit 的 RGB10A8_2P_XR10 蒙版使用[固定功能混合](https://github.com/steelbrain/metal2vulkan/pull/58)会限制到 0 至 1。有序读取设备可在片段着色器中保留扩展范围。Adreno 840 和 M4 Pro 原生 Metal 对目标代码 (512, 256, 984, 191) 与蒙版 (1.25, 0.25, −0.25, 0.5) 均得到 (544, 352, 234, 96)，透明度平面独立混合。
- 绑定顶点或片段缓冲区时要同步包括偏移前字节在内的完整缓冲区。回写只标记活动管线可写槽。[块检查](https://github.com/steelbrain/reims-vgpu/pull/273)可排除整块写入，每个 4 KiB 块首次可写时仍需快照。
- replaceRegion: 的暂存上传可以早于 GPU 复制完成返回。启用 COMMIT_ORDER 与 SURFACE_ORDER 后，其他队列等待复制队列发布的最新时间线。回读、共享导出、保留区复用和无法发布的上传仍需 CPU 等待。
- Linux 和 Android 完成线程可同时等待 SYNC_FD 与 eventfd。需要监测事件信号量或无法导出栅栏时改用时间线等待。

## 异步复制与参数反射

异步 simdgroup 复制的行列循环使用 32 位计数，地址运算仍扩展为 64 位，避免 Adreno 750 专有驱动在 64 位循环中丢失设备。客体反射接受不透明指向类型，并登记缓冲区绑定的来源函数。未固定地址的缓冲区读取 `gpuAddress` 时查询并缓存宿主实际地址，释放时仍使用原客体地址。三个变更分别移植自 iDroid `f9e0bf3`、`268c991`、`6e72b03`，固定源码版本保持不变。

## 设备限制与参考数据

- 上游 Adreno 840 移植时，库测试 2871 项中通过 2850 项。新建数据卷首次 GPU 启动和 GPU 被拒绝的设备没有覆盖在该次应用测试内。
- Adreno 840 在 3840×2160 的 YCBCR8_444_2P 线性采样中可能超过 1.5/2048 的误差范围。坐标 (31, 0) 亮度采样为 135.375，直接读取为 135，转换后红色通道为 0.15916002 和 0.15722656。
- Shared 堆图像不接受堆的内存类型时，使用独立图像分配，保留堆范围检查、生命周期和依赖；该图像不与堆字节别名。
- 上游 Galaxy S25 的 Adreno 830 系统驱动已验证 RenderBox GPU 路径。Turnip SAFE 实验仍有渲染错误和频繁重启。Mali-G715 的一次可变模糊计算通道耗时 9 至 16 ms。驱动策略以当前宿主配置为准。
- GPU 宿主未提供表面种子、重新填充、休眠块及表面块调用的复制形式。
- Mac 独立对照可用 `cargo xtask dist` 和上游 guest/bundle 的 `make peer-test-build`。上游库使用 Mesa KosmicKrisp，要求可执行文件旁提供 libvulkan_kosmickrisp.dylib。手机构建无需该实验。

## 补丁维护

在 `tools/gpu/` 工作目录使用 `scripts/gpu-sources.sh` 检查固定版本和补丁序列。每个上游项目的 `patches/NAME/series` 按应用顺序列出补丁文件，忽略空行和注释。准备脚本在固定版本上先执行必要转换，再通过 git am 应用补丁。`refs/idroid/base` 标记补丁开始前的位置。

工作副本位于 `work/src/NAME`。维护补丁时在 idroid 分支上按独立变更组织提交。上游补丁说明保留 Signed-off-by 和 Upstream-Status 字段，分别用 Pending、Submitted 与链接、Inappropriate 与原因标记提交状态。经授权维护补丁序列时，`scripts/gpu-sources.sh save` 将本地提交导回补丁与 series。更新固定版本后检查补丁顺序和已被上游接纳的变更，避免重复应用。设备特有处理与基于 Vulkan 能力选择的上游通用逻辑分开维护。

## 许可与来源

reims-vgpu 和 metal2vulkan 由各自作者提供，可选择 GNU GPL 2 或更新版本，或 GNU LGPL 3 或更新版本。对应补丁沿用原项目许可。gpu-host 引用 reims-vgpu 的协议及内核扩展头文件并链接其库。

Turnip 来自 Mesa，使用 MIT 许可。PanVK 来自 JimVulkan/mali-panvk 的 Mesa 分支，使用 MIT 许可，AOSP gralloc 头文件使用 Apache-2.0。Billy Laws 的 libadrenotools 及 linkernsbypass 使用 BSD 2-Clause。具体来源由 sources.lock 管理，分发时保留相应许可声明。

iDroid 上游移植版本的完整实验参数和命令可从仓库根目录执行 `git show 2eb99ce:tools/gpu/gpu/README.md` 查阅。
