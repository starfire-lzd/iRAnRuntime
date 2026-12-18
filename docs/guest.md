# 客体组件

`guest/` 保存运行在 iOS 客体进程中的自研代码。它们由 iPhoneOS SDK 编译为 Mach-O 可执行文件或动态库，在 Android 上由 ikernel 加载；Android Activity 和硬件桥接代码位于 `app/`。

这些组件提供启动应用所需的有限服务、协议接口和 Android 能力桥接。UIKit、Foundation、QuartzCore、Security 等框架仍来自使用者本地准备的固件；`guest/` 不包含完整 iOS 实现或苹果系统库。

## 目录职责

| 内容 | 职责 |
| --- | --- |
| `dns/` | 将 iOS DNS-SD 和 DNS 查询接到 Android 解析器，提供网络解析桥接。 |
| `entitlements/` | 客体显示组件签名使用的权限声明，本身不实现服务。 |
| `location.m` | 定位管理器的授权、订阅和回调实现，使用原生 CLLocation 等对象。 |
| `mobilegestalt-helper/` | 回答显示规格和设备能力等有限的 MobileGestalt XPC 查询。 |
| `runtime-board/` | 通过管理器的进程状态提供启动应用所需的 RunningBoard XPC 子集。 |
| `runtime-display/` | 回答 BackBoard 主屏尺寸、比例等查询的最小显示服务。 |
| `runtime-location/` | 将 `location.m` 连接到 Android 定位和罗盘；编译为注入应用的动态库。 |
| `runtime-manager/` | 管理客体进程、bootstrap 服务注册与查找、按需启动及 persona。 |
| `runtime-render/` | 使用原生 QuartzCore 建立独立渲染服务及虚拟显示，含原生显示联调脚本。 |
| `runtime-scene-host/` | 管理前台应用场景，将应用窗口接入原生 BackBoard 的显示与输入链。 |
| `runtime-trustd/` | 接收 Security XPC 请求，将证书链和主机名交给 Android 信任后端验证。 |
| `runtime-webkit/` | 当前只有 `prepare-data.sh`，用于初始化客体 Data 目录，不是 WebKit 实现。 |
| `runtime-xpc/` | XPC 回显和服务生命周期测试探针，不是应用运行所需的通用服务。 |

## APK 与高德启动路径

[app/build.gradle](../app/build.gradle) 的 `preBuild` 构建内核和五项客体资产：

| Gradle 任务 | APK 资产 |
| --- | --- |
| `:app:buildRuntimeManager` | `RuntimeManager` |
| `:app:buildRuntimeDisplay` | `RuntimeDisplay` |
| `:app:buildRuntimeRender` | `RuntimeRender` |
| `:app:buildRuntimeTrust` | `RuntimeTrust` |
| `:app:buildRuntimeLocation` | `libRuntimeLocation.dylib` |

这些资产生成在 `app/build/generated/guest/assets/`。普通宿主的 Run guest app 路径使用上述服务；定位库通过管理器的 `--app-env DYLD_INSERT_LIBRARIES=...` 仅注入应用。

高德的原生场景路径由 [run-amap.sh](../scripts/run-amap.sh) 调用 [test-backboard.sh](../guest/runtime-render/test-backboard.sh)，另行构建管理器、trustd、定位库、DNS、scene host、RunningBoard 和 MobileGestalt helper。它使用固件原生 BackBoard 显示与合成，连接 GPU host 时，`AMapiPhone` 和 BackBoard 均使用 GPU，采用 FP16 帧缓冲并保留原生计算模糊路径，Android 查看器通过 AHardwareBuffer 零拷贝显示。系统资源包含同版本固件的 FeatureFlags 和原生材质框架，应用通过 `BSServiceDomains` 获取场景初始化上下文与安全区。独立的 RuntimeDisplay 和 RuntimeRender 不承担这条路径的显示服务。脚本还使用 `runtime-webkit/prepare-data.sh` 初始化 Data，以及 `runtime-render/EventProcessorConfiguration.plist` 配置原生触摸事件处理。

## 构建

所有命令均在仓库根目录执行。需要 macOS、完整 Xcode 的 iPhoneOS SDK、`xcrun` 和 `codesign`。脚本自动进行 ad hoc 签名；render 和 scene host 还嵌入显示权限及 DER entitlement。客体架构为 arm64 或 arm64e，具体由各组件脚本指定，不能作为 Android ELF 直接执行。

构建 APK 还需要 JDK 17、Android SDK 35、NDK `30.0.16248370` 和 SDK 中的 CMake 3.22.1。Android SDK 通过 `local.properties` 的 `sdk.dir` 或 `ANDROID_HOME` 指定。

```sh
./gradlew :app:assembleDebug --offline
```

输出为 `app/build/outputs/apk/debug/app-debug.apk`，内核为 `app/build/ikernel/ikernel`。`--offline` 要求 Gradle 插件和依赖已缓存；首次构建可移除此参数。构建 APK 不需要固件或 IPA，也不会自动构建 GPU 运行库。

只构建 APK 使用的客体资产：

```sh
./gradlew :app:buildRuntimeManager :app:buildRuntimeDisplay \
  :app:buildRuntimeRender :app:buildRuntimeTrust :app:buildRuntimeLocation --offline
```

单独构建时显式指定输出，避免各脚本默认目录的差异：

```sh
mkdir -p build/guest
guest/runtime-manager/build.sh build/guest/runtime-manager
guest/runtime-display/build.sh build/guest/runtime-display
guest/runtime-render/build.sh build/guest/runtime-render
guest/runtime-trustd/build.sh build/guest/runtime-trustd
guest/runtime-location/build.sh build/guest/libRuntimeLocation.dylib
guest/runtime-scene-host/build.sh build/guest/runtime-scene-host
guest/runtime-board/build.sh build/guest/runtime-board-xpc
guest/mobilegestalt-helper/build.sh build/guest/MobileGestaltHelper
guest/runtime-xpc/build.sh "$PWD/build/guest/runtime-xpc"
```

DNS 没有独立 `build.sh`；与高德启动脚本相同的编译、签名方式为：

```sh
mkdir -p build/guest
xcrun --sdk iphoneos clang -target arm64e-apple-ios16.0 -O1 -fblocks \
  -framework CoreFoundation -framework SystemConfiguration \
  guest/dns/idroid-dns.c -o build/guest/idroid-dns
codesign --force --sign - --entitlements guest/dns/idroid-dns.entitlements \
  build/guest/idroid-dns
```

`location.m` 由定位库编译脚本间接编入，不单独生成可执行文件。`entitlements/` 和 Data 初始化脚本不需要编译。

## 验证与运行前置条件

本机可运行脚本和 IPA 容器处理测试，不需要连接设备：

```sh
python3 -m unittest discover -s tests/ikernel
```

构建与签名只能证明产物可生成。客体运行测试还需要选定的 arm64 Android 设备、adb、已部署的 ikernel、准备后的固件根目录和原生系统服务。相关入口包括 [test-runtime.sh](../tools/ikernel/test-runtime.sh)、[runtime-render/test.sh](../guest/runtime-render/test.sh) 和 [test-location-service.sh](../tests/ikernel/test-location-service.sh)；它们会操作设备，不能作为纯本机测试运行。定位测试需要 Android viewer 位于前台并已获使用期间定位权限。

高德需要使用者有权使用的未加密 IPA、完整系统资源和匹配的 GPU host、驱动及客体 bundle。输入约定见 [local/README.md](../local/README.md)，GPU 构建见 [tools/gpu/README.md](../tools/gpu/README.md)，启动与保留 Data 复跑见 [项目 README](../README.md)。默认 APK 内的五项资产不等于上述系统资源和 GPU 已部署。

固件、官方库、IPA、应用 Data、日志和构建产物留在 Git 忽略目录；自研客体源码、接口声明、权限配置和构建脚本进入版本控制。
