# AndroidRuntime

AndroidRuntime 将 Android 宿主、ikernel、客体服务和固件准备工具放在一个 Git 仓库中。Gradle 只有 `:app` 一个模块；Android 宿主通过 ikernel 运行 iOS 客体程序。

| 目录 | 内容 |
| --- | --- |
| `app/` | Android 应用，包名 `dev.iosruntime.ikernel` |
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

代码选择性迁自原 `idroid` 提交 `6a6b761` 和 `iOSRuntime` 提交 `35b0f0f`。两个旧仓库在原位置保留归档，新项目独立维护单一 Git 历史。旧版独立高德应用、CarPlay、完整系统启动流程和 GPU 工程留在旧仓库。

本仓库保存自研源码及其原有许可声明，不保存苹果固件、官方库、共享缓存、密钥或解包产物。这些本地输入放在 `local/` 下，具体约定见 [local/README.md](local/README.md)。

## 已知限制

APK 构建成功只说明编译与打包通过，不代表设备安装、客体应用运行或车辆功能已经验证。完整系统和 GPU 流程不属于本项目当前交付范围。
