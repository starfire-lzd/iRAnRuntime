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

准备 `local/firmware/root`、`local/apps/amap.ipa` 和 `local/gpu/driver`。GPU 源码位置与构建方式见 [tools/gpu/README.md](tools/gpu/README.md)。

```sh
./gradlew :app:assembleDebug
adb -s "$ANDROID_SERIAL" install -r app/build/outputs/apk/debug/app-debug.apk
```

APK 包含固件、共享缓存、高德和自研组件。首次启动从 assets 释放运行环境；覆盖安装后按文件清单增量更新，保留客体用户数据。点击桌面“高德地图（iOS）”或运行 `ANDROID_SERIAL=DEVICE scripts/run-amap.sh` 即可启动，后者会先构建并安装 APK。`scripts/resume-amap.sh` 进入相同的应用服务。[打包、清单和运行说明](docs/amap-desktop.md)。

画面沿用原生 `QuartzCore / IOMobileFramebuffer → ikernel → GPU host → AHardwareBuffer → SurfaceControl`。面板连接传递触摸和控制消息，定位及信任桥继续调用 Android 能力。小米 15 自动选择系统 Vulkan，K70 自动选择 Turnip。

`--capture-panel` 保留隔离 shell 像素探针，需要按原部署流程准备基础目录。该模式使用已安装 APK 的 GPU 程序，可用 `ANDROIDRUNTIME_GPU_DRIVER=system|turnip` 选择驱动；像素捕获不能代替直显与触摸验证。

### 直显验证

小米 15（Adreno 830）使用系统 Vulkan 驱动，在 1170×2532 原始渲染分辨率下完成地图往返平移。
SurfaceFlinger 连续 127 帧的呈现记录为 59.98 FPS，帧间隔中位数 16.46 ms，P95 24.69 ms。
GPU host 以实际 flip 完成或复制确认归还缓冲区复用权限，50 ms 只作为慢提交日志阈值。
Android 面板保留最后一张 GPU 缓冲区，切换前后台后可恢复静止画面。

已知问题：地图部分地名文字未显示，首页透明区域仍可能出现重影；K70 的性能与动态画面尚待用同版 host 复测。

首次本地部署要求完整准备后的固件根目录，包含 `registry.bin`、已补丁的 arm64e 共享缓存、系统服务、ICU、`usr/share/langid`、FontServices、CoreUI、HID 插件和匹配的 reims 图形 bundle。系统服务和 dyld 需保留执行权限。固件输入及 GPU 二进制均保存在 Git 忽略目录。

## 已验证范围

K70 独立包已完成隐私授权和使用期间定位授权，原生面板显示地图和中文首页，触摸可进入驾车路线输入页。定位探针收到 4 次真实定位和 2 次罗盘回调，未使用模拟位置。地图后台连续 60 秒捕获 88 帧并维持进程运行。首次授权状态保存在独立客体 Data 中。

平移缩放和导航全流程尚未完成独立项目验收。截图与设备日志保留在本机 `build/`，不进入 Git。
