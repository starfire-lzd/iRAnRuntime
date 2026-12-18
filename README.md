# AndroidRuntime

AndroidRuntime 将 Android 宿主、ikernel、客体服务和固件准备工具放在一个 Git 仓库中。Gradle 只有 `:app` 一个模块；Android 宿主通过 ikernel 运行 iOS 客体程序。

| 目录 | 内容 |
| --- | --- |
| `app/` | Android 应用，包名 `dev.androidruntime.ikernel` |
| `app/src/main/cpp/` | ikernel 内核与构建配置 |
| `guest/` | 自研客体组件，包括管理、显示、渲染、定位、DNS 和服务桥接 |
| `tools/` | fwprep 固件准备工具及客体应用处理脚本 |
| `scripts/` | 内核与 fwprep 构建入口 |
| `tests/` | 宿主侧 Python 测试 |
| `local/firmware/` | 本机固件、官方库和解包数据，不进入 Git |
| `local/apps/` | 本机 IPA 和应用数据，不进入 Git |

## 构建

当前构建环境为 macOS，需要 JDK 17、Android SDK 35、NDK `30.0.16248370`，以及带 iPhoneOS SDK 的 Xcode。客体组件由 `xcrun` 编译并进行 ad hoc 签名。通过 `local.properties` 的 `sdk.dir` 或 `ANDROID_HOME` 指定 Android SDK。

```sh
./gradlew :app:assembleDebug
# 依赖已缓存时
./gradlew :app:assembleDebug --offline
# 单独构建固件准备工具（需要 Go 和 cgo 工具链）
scripts/build-fwprep.sh android
scripts/build-fwprep.sh host
```

APK 位于 `app/build/outputs/apk/debug/app-debug.apk`，ikernel 位于 `app/build/ikernel/ikernel`，Android fwprep 位于 `build/android/fwprep`。构建输出和本机配置由 Git 忽略。

## 来源与归档

代码选择性迁自原 `idroid` 提交 `6a6b761` 和 `iOSRuntime` 提交 `35b0f0f`。两个旧仓库在原位置保留归档，新项目独立维护单一 Git 历史。旧版独立高德应用、CarPlay 和完整系统启动流程留在旧仓库。多进程高德所需 GPU host、兼容组件和上游补丁位于 `tools/gpu/`。

本仓库保存自研源码及其原有许可声明，不保存苹果固件、官方库、共享缓存、密钥或解包产物。这些本地输入放在 `local/` 下，具体约定见 [local/README.md](local/README.md)。

## 已知限制

APK 构建成功只说明编译与打包通过，不代表设备安装、客体应用运行或车辆功能已经验证。完整系统和旧版独立应用流程留在归档仓库。

## 高德真机复跑

准备 `local/firmware/root`（已补丁的共享缓存、registry.bin、原生系统服务和框架资源，包含与 GPU host 同版的 reims-graphics.bundle）、`local/apps/amap.ipa` 和 `local/gpu/{bin,lib,driver}`。GPU 源码和构建方式见 [tools/gpu/README.md](tools/gpu/README.md)。

```sh
./gradlew :app:assembleDebug
adb -s "$ANDROID_SERIAL" install -r app/build/outputs/apk/debug/app-debug.apk
ANDROID_SERIAL=DEVICE scripts/run-amap.sh
# 也可显式指定本地输入
ANDROID_SERIAL=DEVICE scripts/run-amap.sh --root /path/to/prepared-root --ipa /path/to/amap.ipa
```

脚本构建本仓内核和客体组件，复用本仓 `build/android/fwprep`（缺失时通过 Go 构建），首次将固件部署到独立 shell 目录，随后为每次运行分配新的 root 和 scratch，生成应用容器及启动器，启动独立 GPU socket，并连接 Android 原生面板。画面由 GPU host 通过 AHardwareBuffer 交给 SurfaceFlinger；面板 socket 传递触摸和控制消息。前台定位桥提供 Android 定位和罗盘，trustd 通过 Android 信任后端验证证书。首次定位需要授予权限。独立包使用信任端口 37978、定位端口 37979。

默认运行 86400 秒，可通过 `IOSRUNTIME_TEST_SECONDS` 调整。输出保存在 `build/runtime-render/backboard.*`，包含客体日志和场景日志；`--capture-panel` 模式另存 IDFB 像素验收及面板截图。初次部署后复跑复用基础固件；更换固件时请另行部署新的基础目录。已有独立 GPU 部署可通过 `ANDROIDRUNTIME_GPU_REMOTE` 指定其设备目录。

该入口的成功退出表示原生场景已提交并记录 SwapEnd；`--capture-panel` 另检查像素接收。运行结束会停止本次 GPU host 与客体组；设备运行目录保留应用 Data。不要同时运行多个该入口。

复用上次运行的客体容器和 Data（包括隐私授权状态）：

```sh
ANDROID_SERIAL=DEVICE scripts/resume-amap.sh build/runtime-render/backboard.RUN
```

此命令使用该目录的 `device-root` 记录并建立新的 scratch，持续运行到应用退出或终端中断。`ANDROIDRUNTIME_GPU_REMOTE` 可指定已有的独立 GPU 目录，面板端口默认 39774。初次后台出帧可以使用 `scripts/run-amap.sh --capture-panel`；基础固件已部署、构建产物已就绪时可加 `--device-root --no-build`。后台模式不会开启 Android viewer，不能代替定位与信任服务及触摸验收。

GPU 直显沿用苹果原生 QuartzCore / IOMobileFramebuffer 提交：`SwapEnd → ikernel → GPU host → AHardwareBuffer → SurfaceControl`。GPU host 使用 `--display` 启动 APK 内的 `libdisplayrelay.so`，通过 `run-as` 转发缓冲区句柄和同步 fence。APK 内的 `libruntime_display.so` 接收缓冲区并直接提交给 SurfaceFlinger，按实际客体画幅设置显示和触摸区域。此路径不经过 Java Bitmap，也不受 IDFB 的 30 FPS 限速；实际帧率由客体、GPU 和 Android 显示调度决定。启动前需安装包含上述两个 native 文件的 Debug APK。直显模式不同时运行 IDFB 像素采集，避免额外的整帧读回。

### 直显验证限制

AHardwareBuffer 接收端与启动入口已完成本地编译；设备直显、颜色、切换前后台、触摸和定位尚待复测。GPU 转译层现有的绘制功能缺口及首页透明区域重影仍需单独处理。

首次本地部署要求完整准备后的固件根目录，包含 `registry.bin`、已补丁的 arm64e 共享缓存、系统服务、ICU、`usr/share/langid`、FontServices、CoreUI、HID 插件和匹配的 reims 图形 bundle。系统服务和 dyld 需保留执行权限。固件输入及 GPU 二进制均保存在 Git 忽略目录。

## 已验证范围

K70 独立包已完成隐私授权和使用期间定位授权，原生面板显示地图和中文首页，触摸可进入驾车路线输入页。定位探针收到 4 次真实定位和 2 次罗盘回调，未使用模拟位置。地图后台连续 60 秒捕获 88 帧并维持进程运行。首次授权状态保存在独立客体 Data 中。

平移缩放和导航全流程尚未完成独立项目验收。截图与设备日志保留在本机 `build/`，不进入 Git。
