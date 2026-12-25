# Guest CMake 构建设计

正式入口保持仓库根目录的 Gradle Wrapper 和 `:app`。Guest 的 C、Objective-C、静态库、链接与签名依赖迁入独立的 CMake 工程，使用 Ninja 保留对象文件并按源文件增量编译。当前可执行命令见[构建说明](build.md)。

## 构建边界

```text
Gradle 生成 HostLink、RuntimeControl、CarPlayPrompt 协议
    ├─ Android NDK → app/src/main/cpp/CMakeLists.txt → ikernel 与 Android 原生库
    └─ Xcode iPhoneOS SDK → guest/CMakeLists.txt → Ninja
          ├─ 公共静态库 → 正式程序、动态库、插件 → 签名 → Guest 资产
          ├─ Debug 诊断目标 → 诊断资产
          └─ 按需诊断目标 → 独立输出

Guest 资产、固件、图形包、无线资源 → packageRuntimeAssets → APK
```

Gradle 管理变体、协议生成、工具链定位、固件准备、资源压缩和 APK。CMake 声明源码、头文件使用关系、框架、链接参数与最终产物。独立探针按目标构建并复用同一份定义。设备控制、资源准备和测试编排保留现有脚本入口。宿主 Go 工具、GPU 构建、用户安装的 IPA 均不进入 Guest 编译图。

[Gradle 任务](../app/build.gradle)合并同一次请求中的目标，调用 [Guest 工程](../guest/CMakeLists.txt)。[RuntimeServices](../guest/runtime-services/CMakeLists.txt) 按文件编译，单个实现变化只重编对应对象并重新链接、签名。Ninja 从编译器依赖文件追踪跨目录头文件。

## 目标和交付位置

按[资源映射](../scripts/package-runtime-assets.py)统计，正式 Guest 自研二进制共 12 项。驱动按一个可加载组件计算，签名、描述文件和固件图形包单列为资源。

| 分组 | 目标产物 | 交付位置 |
| --- | --- | --- |
| 正式程序 5 项 | `RuntimeManager`、`RuntimeServices`、`runtime-installer`、`runtime-scene-host`、`runtime-ea-consumer` | 前四项部署到 `/usr/local/bin/`，前两项分别命名为 `runtime-manager` 和 `runtime-services`。配件程序进入 `/usr/local/libexec/runtime-ea-consumer.app/` |
| 正式动态库 5 项 | `libRuntimeTouch.dylib`、`libRuntimeCarPlay{Pairing,Session,Service,App}.dylib` | `/usr/local/lib/` |
| 系统插件 2 项 | `RuntimeAudio.driver/RuntimeAudio`、`H264H7.videoencoder` | `/System/Library/Audio/Plug-Ins/HAL/` 下的驱动包和 `/System/Library/VideoEncoders/` 下的视频插件 |
| 公共静态库 | `libruntime_ipc.a`、`libruntime_xpc.a` | 仅链接，归档路径供独立探针复用 |
| Debug 诊断 5 项 | `RuntimeDisplay`、`RuntimeRender`、`runtime-carplay`、`NativeLocation`、`NativeMotion` | `app/build/generated/diagnostic/assets/`，调试用 Manager 和 Services 直接复用正式产物 |
| 独立诊断 2 项 | `RuntimeTrust`、`idroid-dns` | `app/build/standalone/guest/`，按需请求 |

新增[视频服务](video-service.md)的业务代码链接进 RuntimeServices。若需解码插件，再单独声明目标和安装路径。新增组件必须同步修改资源映射和归档测试。

## 工具链与任务图

1. 在 `guest/CMakeLists.txt` 启用 C 和 OBJC，按组件使用 `add_subdirectory`。从已配置的 Android SDK 取得 CMake 3.22.1 与 Ninja，从当前 Xcode 取得 clang、iPhoneOS SDK 和签名工具。禁止沿用 Android NDK 的 CMake 缓存。
2. Gradle 在配置前完成对应协议生成。正式、Debug 诊断和独立诊断分别使用 `app/build/guest-cmake/{main,diagnostic,standalone}/`。正式产物由 Debug 和 Release 共享，诊断目录单独管理对象文件，允许少量重复编译以避免多个任务同时写同一 Ninja 构建树。配置、编译同一目录的入口按序执行。
3. 每个目录只由一个 Gradle 构建任务写入。正式任务调用一次 Ninja 构建正式目标集合，保留必要的外部单目标入口，复用同一目标定义。单目标请求与聚合请求合并去重。诊断目标显式排除在正式默认集合之外。
4. 声明 CMake 文件、源码、头文件、生成协议、plist、签名权限、SDK 路径与版本、编译器版本和目标参数为输入。配置变化时重新生成构建图，切换编译器或 SDK 时重建对应缓存。将构建图和对象目录作为本地状态，签名产物按文件或独占包目录声明输出。构建入口交给 Ninja 判断文件变化，避免 Gradle 漏报跨目录头文件。
5. 签名完成的正式文件进入 `app/build/generated/guest/assets/`。Gradle 继续独立暂存 `reims-graphics.bundle`，各任务只拥有自己写出的文件。资源打包依赖已签名产物，严格按映射装入 Guest，保持原有 RTD 增量压缩。

### 编译和链接规则

| 依赖 | 处理方式 |
| --- | --- |
| IPC 与 XPC | `target_link_libraries` 表达静态依赖。Manager 链接 XPC，Services 链接 IPC 与 XPC，SceneHost、Touch、CarPlaySession 链接 IPC。IPC 分为 `runtime_ipc`（arm64）与 `runtime_ipc_arm64e`，按消费方架构链接；XPC 仅构建 arm64。`buildGuestIpc` 同时导出 `app/build/ipc/iphoneos-{arm64,arm64e}/libruntime_ipc.a`，`buildGuestXpc` 导出 `app/build/xpc/iphoneos-arm64/libruntime_xpc.a`。独立脚本复用对应架构的归档 |
| 生成协议 | HostLink 供 Services、Audio、Touch、SceneHost 和 Android 端使用，RuntimeControl 供 SceneHost 使用，CarPlayPrompt 供 Services 和 CarPlaySession 使用。生成源和头声明为输入，禁止多个任务并发改写 |
| ABI 和部署版本 | 自研独立程序与独立诊断默认 `arm64`；RuntimeTouch、RuntimeCarPlay{Pairing,Session,Service,App}、RuntimeAudio 和 H264H7 显式使用 `arm64e`，匹配原生进程 ABI。各目标最低部署版本不变，通常为 iOS 16，配件程序与诊断用 runtime-carplay 为 iOS 17。苹果固件、共享缓存与第三方 GPU 架构沿用原有配置 |
| 语言与框架 | 保留各组件 C11/C17、Blocks、优化级别和宏。RuntimeServices 按文件区分 ARC，CarPlayApp 保留手动引用计数与 weak 支持。音频驱动只借用 macOS SDK 的 CoreAudio HAL 声明，链接 iPhoneOS 框架 |
| 动态库和插件 | 显式指定输出名、后缀及 Guest 绝对安装名。视频插件隐藏默认符号、导出 `H264H7EncoderRegister`，保留 `-not_for_dyld_shared_cache`。SceneHost 保留嵌入的 `__TEXT,__info_plist` |
| 签名 | 链接后对最终文件签名。签名权限和嵌入的 plist 进入链接依赖或独立签名规则，改动权限文件必须触发重新签名。SceneHost 保留 DER 权限，音频驱动先复制 Info.plist 再对整个包签名 |

## 构建验证

`./gradlew :app:buildH264H7Videoencoder` 和 `./gradlew :app:buildGuestMain` 共用[视频插件目标](../guest/runtime-video/CMakeLists.txt)。`otool -D` 应返回 `/System/Library/VideoEncoders/H264H7.videoencoder`，`nm -gU` 只列出 `_H264H7EncoderRegister`。签名检查使用 `codesign --verify --strict`，驱动检查整个包。

Guest CMake 迁移阶段与基线 `2220723` 的 12 项正式产物对照，文件名、当时的架构、最低系统版本、加载依赖和签名权限一致。[增量回归](testing.md#guest-增量构建)覆盖正式目标。

### 迁移阶段双变体和 K70 验收记录

从空输出目录执行 `./gradlew --offline --parallel :app:assembleDebug :app:assembleRelease`，正式 Guest 任务执行一次。两个 APK 的 12 项正式产物、音频驱动 Info.plist 和 CodeResources 解压后与签名输出一致。Debug 额外包含 7 个诊断文件，Release 无诊断文件。移走驱动 CodeResources 后再次请求两个变体，Ninja 只重新组装并签名驱动包，两个 APK 均通过归档回归。

| 验收入口 | 结果 |
| --- | --- |
| K70 覆盖安装 Debug APK | 首页保留应用目录，RuntimeServices 启动。安装后释放的 12 项产物及驱动描述、签名资源与构建输出一致 |
| UIKitProbe | Root 页面可见，点击 Push 后进入第二页，同一导航栈深度变为 2 |
| RuntimeMusic | RuntimeAudio 首次 IO 为 192 帧，Android AudioTrack 报告 `head=4800` 和 `speaker=true`，停止后会话释放 |
| K70 隔离 Guest | `VTCopyVideoEncoderList` 返回 0，枚举到 10 项。插件注册 `ftvc`、`avc1`、`hvc1` 均返回 0 |

### arm64 独立程序小米 15 验收

主空间 Debug、Release 联合构建通过，17 项宿主测试及 2 项 APK 回归全部通过。小米 15（24129PN74C，`d3d14d0a`）覆盖安装标准 Debug APK，保留 3 个用户应用，从正式首页启动。12 项二进制及 RuntimeAudio 的 Info.plist、CodeResources 共 14 个文件与构建输出逐字节一致：5 项独立程序为 arm64，7 项进程内组件为 arm64e。

Manager PID 1、Services PID 3、SceneHost PID 4 启动，登记 263 项服务和 3 个应用，installer 对 3 个应用均报告 `verified=1`。UIKitProbe（PID 14、generation 11）从 Root 触控进入 Push，切换 TextProbe 后返回，无需额外触摸即显示 Push；session、scene、window、nav 和 PID 保持，原生返回操作回到 Root。TextProbe（PID 15、generation 12）的 First 输入框通过系统键盘实际键入 `arm`，显示 `3…3`，Services 报告 `TextInputService validated`。

首页停止后 Manager 以状态 0 退出，Services 停止，无 Guest、GPU 子进程及本项目监听端点残留。本地证据位于 `build/guest-arm64-integration/device-xiaomi/` 的 `{manager-final,guest-final,scene-final,installer-final}.log`、`installed-products.json`、`processes-after-stop.log`、`sockets-after-stop.log` 及截图；构建和宿主回归日志位于父目录的 `assemble.log`、`host-tests.log`、`apk-tests.log`。

### 验收范围

小米 15 验收覆盖标准 APK 的文件交付、正式启动、场景恢复、触控、系统键盘输入和停止清理。未接车载或 EA 外设，未验收音视频会话；ea-consumer 仅核对文件交付，未触发运行。K70 记录属于迁移阶段，构建期间设备已连接；断开设备构建、扬声器听感和真实车载接收端联调仍待验收。

### 回归操作

| 操作 | 应观察到的结果 |
| --- | --- |
| 断开设备，从声明输入执行 `./gradlew clean :app:assembleDebug :app:assembleRelease` | 两个变体均能打包，Release 不含诊断程序、对象或静态库，正式文件的路径、架构、加载依赖、权限和签名一致 |
| 无改动重建，再改一个服务源文件 | 前者无 Guest 编译链接，后者只编译该文件并重新链接、签名 RuntimeServices |
| 分别修改公共头、协议字段、权限文件和驱动 Info.plist | 实际使用方重新构建，权限或驱动描述变更进入签名和 APK，其他组件无无关重编 |
| 删除一个签名输出，再并行请求两个变体 | 依赖图恢复缺失产物，正式目标只有一个写入方 |
| 标准 APK 安装与独立探针 | 分别验证服务启动、场景显示、触控、音频驱动、视频插件发现；车载投屏按真实接收端验收 |

任务拆分见[Guest 构建待办](todo.md#guest-cmake-构建迁移)。
