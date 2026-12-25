# Android GPU 图形桥接

原生 iOS Metal 命令通过 reims-vgpu 客体组件和 ikernel 图形协议送到 Android GPU 宿主，由 metal2vulkan 转交 Vulkan。当前目录维护宿主源码、协议头文件、SDK 声明、上游版本清单与补丁。第三方源码检出目录及构建产物留在本地。

## APK 构建

从仓库根目录使用 `./gradlew :app:assembleDebug`。Gradle 通过 `buildRuntimeGpu` 编译 Android 图形组件，`stageGpuBundle` 准备客体图形资源。源码路径优先级和当前固件限制见[依赖说明](../../docs/dependencies.md)。宿主和客体 bundle 由 `buildRuntimeGpu` 从同一套打过补丁的 reims-vgpu 源码构建，客体 bundle 经 `stageGpuBundle` 进入 APK，构建需要 Xcode 的 iOS SDK。

Android 面板通过 `kernel/display_link.h` 中的协议传递 AHardwareBuffer 句柄和同步栅栏。显示中继把它们交给 `libruntime_display.so`，SurfaceControl 直接显示，无需 CPU 读回。面板连接仍传递触控和显示控制，IDNP 模式 2 关闭像素传输。单独抓取像素时使用 `--capture-panel`。

## 独立准备 GPU 输入

以下为 GPU 工具链的独立准备流程。APK 使用项目 Gradle 指定的 NDK。独立工具原有验证环境使用 NDK 29、Rust、rustup 和 iOS SDK。

在 `tools/gpu/` 内运行：

```sh
export ANDROID_NDK=/path/to/android-ndk
scripts/gpu-sources.sh
(cd work/src/reims-vgpu && rustup target add aarch64-linux-android)
scripts/build-gpu.sh lib bundle host driver
```

驱动构建还需要 Meson、CMake、flex、bison、glslangValidator 和 Python 的 mako、packaging、pyyaml。Mesa Turnip 与 libadrenotools 使用 [sources.lock](gpu/sources.lock) 中的版本。已有驱动可通过 `TURNIP` 和 `TURNIP_NOTICES` 一起指定。Mac 缺少可用的 Metal 编译器时，`RVG_COMMITTED_METALLIBS=1` 选用上游已提交的着色器产物。

| 独立构建产物（相对 build/gpu） | 用途 |
| --- | --- |
| `host/bin/gpu-host`、`host/bin/reims-vgpu-compile`、`host/lib/libreims_vgpu.so` | 宿主与编译工具 |
| `driver/` | Turnip、加载组件及 libadrenotools |
| `bundle/reims-graphics.bundle` | 固件根目录下的 `/System/Library/Extensions/` 图形组件 |

## 设备诊断

APK 自行启动宿主与显示中继。独立测试需分配各自的套接字、根目录、临时目录及面板端口。宿主参数 `--display 'run-as dev.androidruntime.ikernel APK_NATIVE_DIR/libdisplayrelay.so' --mode 1170x2532` 中的 APK_NATIVE_DIR 指已安装 APK 的 arm64 库目录。

支持驱动选择的探针可通过 `ANDROIDRUNTIME_GPU_DRIVER=system` 使用系统 Vulkan 驱动，小米 15（Adreno 830）已验证该路径。K70 使用 Turnip。翻转完成时归还上一帧的合成源，IDCP 复制通知还会归还当前源。宿主等待实际确认或断开，不将等待 50 ms 视为完成。在仓库根目录执行 `python3 -m unittest discover -s tests/gpu -p 'test_present.py'` 可验证该行为。

## 来源

代码来自 iDroid 的 GPU 目录、构建与源码准备脚本、许可工具及 GPU 和显示协议头文件，原有许可证声明保留。metal2vulkan 补丁包含 K70 高德路径使用的临时深度与模板附件合并修复。详细协议、性能分析与补丁背景见[硬件渲染说明](gpu/README.md)。
