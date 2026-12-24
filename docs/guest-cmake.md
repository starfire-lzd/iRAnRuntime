# Guest CMake 构建设计

正式入口保持仓库根目录的 Gradle Wrapper 和 `:app`。Guest 的 C、Objective-C、静态库、链接与签名依赖迁入独立的 CMake 工程，使用 Ninja 保留对象文件并按源文件增量编译。当前可执行命令见[构建说明](build.md)，下文的目标和目录用于迁移。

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

[当前 Gradle 任务](../app/build.gradle)按组件调用脚本。[RuntimeServices](../guest/runtime-services/build.sh) 每次任务执行都会串行编译源文件，链接后清除临时对象。目标是修改单个服务实现只重编该编译单元，再链接并签名所属程序。公共头变化由 Ninja 读取编译器依赖文件确定影响范围。

## 目标和交付位置

按[资源映射](../scripts/package-runtime-assets.py)统计，正式 Guest 自研二进制共 12 项。驱动按一个可加载组件计算，签名、描述文件和固件图形包单列为资源。

| 分组 | 目标产物 | 交付位置 |
| --- | --- | --- |
| 正式程序 5 项 | `RuntimeManager`、`RuntimeServices`、`runtime-installer`、`runtime-scene-host`、`runtime-ea-consumer` | 前四项部署到 `/usr/local/bin/`，前两项分别命名为 `runtime-manager` 和 `runtime-services`。配件程序进入 `/usr/local/libexec/runtime-ea-consumer.app/` |
| 正式动态库 5 项 | `libRuntimeTouch.dylib`、`libRuntimeCarPlay{Pairing,Session,Service,App}.dylib` | `/usr/local/lib/` |
| 系统插件 2 项 | `RuntimeAudio.driver/RuntimeAudio`、`H264H7.videoencoder` | `/System/Library/Audio/Plug-Ins/HAL/` 下的驱动包和 `/System/Library/VideoEncoders/` 下的视频插件 |
| 公共静态库 | `libruntime_ipc.a`、`libruntime_xpc.a` | 仅链接，保留现有 Gradle 归档输出直到独立调用方完成迁移 |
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
| IPC 与 XPC | `target_link_libraries` 表达静态依赖。Manager 链接 XPC，Services 链接 IPC 与 XPC，SceneHost、Touch、CarPlaySession 链接 IPC。静态库随所需目标构建，移除重复的临时归档逻辑 |
| 生成协议 | HostLink 供 Services、Audio、Touch、SceneHost 和 Android 端使用，RuntimeControl 供 SceneHost 使用，CarPlayPrompt 供 Services 和 CarPlaySession 使用。生成源和头声明为输入，禁止多个任务并发改写 |
| ABI 和部署版本 | 默认 `arm64e`、iOS 16。RuntimeDisplay 保持 `arm64`，配件程序与诊断用 runtime-carplay 保持 iOS 17。对照实际 clang 命令和 Mach-O 的最低系统版本，避免同时传入冲突的 target 和部署版本 |
| 语言与框架 | 保留各组件 C11/C17、Blocks、优化级别和宏。RuntimeServices 按文件区分 ARC，CarPlayApp 保留手动引用计数与 weak 支持。音频驱动只借用 macOS SDK 的 CoreAudio HAL 声明，链接 iPhoneOS 框架 |
| 动态库和插件 | 显式指定输出名、后缀及 Guest 绝对安装名。视频插件隐藏默认符号、导出 `H264H7EncoderRegister`，保留 `-not_for_dyld_shared_cache`。SceneHost 保留嵌入的 `__TEXT,__info_plist` |
| 签名 | 链接后对最终文件签名。签名权限和嵌入的 plist 进入链接依赖或独立签名规则，改动权限文件必须触发重新签名。SceneHost 保留 DER 权限，音频驱动先复制 Info.plist 再对整个包签名 |

## 视频插件试编

本机用 CMake 3.22.1、Ninja、iPhoneOS 27.2 SDK 和现有 [encoder.m](../guest/runtime-video/encoder.m) 验证单目标。关键配置如下，路径由 Gradle 解析后传入。

```cmake
# 在 project() 前通过工具链文件或配置参数设置
set(CMAKE_SYSTEM_NAME iOS)
set(CMAKE_OSX_SYSROOT "${IPHONEOS_SDK}")
set(CMAKE_OSX_ARCHITECTURES arm64e)
set(CMAKE_OSX_DEPLOYMENT_TARGET 16.0)
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)

project(Guest LANGUAGES C OBJC)
add_library(video SHARED runtime-video/encoder.m)
set_target_properties(video PROPERTIES PREFIX "" OUTPUT_NAME H264H7
    SUFFIX ".videoencoder" NO_SONAME YES)
target_compile_options(video PRIVATE -fobjc-arc -O2 -Wall -Werror -fvisibility=hidden)
target_link_options(video PRIVATE -Wl,-not_for_dyld_shared_cache
    -Wl,-install_name,/System/Library/VideoEncoders/H264H7.videoencoder)
target_link_libraries(video PRIVATE "-framework Foundation" "-framework CoreMedia"
    "-framework CoreVideo" "-framework VideoToolbox")
add_custom_command(TARGET video POST_BUILD
    COMMAND codesign --force --sign - "$<TARGET_FILE:video>" VERBATIM)
```

试编结果为 arm64e Mach-O，`otool -D` 返回 `/System/Library/VideoEncoders/H264H7.videoencoder`，`nm -gU` 只列出 `_H264H7EncoderRegister`，`codesign --verify` 通过。无改动重建时 Ninja 报告 `no work to do`。该结果覆盖插件编译、链接和签名，完整 APK 仍使用当前 Gradle 和 Shell 任务。

## 迁移验收

先迁移视频插件和公共静态库，再接程序、动态库、驱动和诊断目标。每批只保留一个正式产物写入方，切换时同步修改 [Gradle](../app/build.gradle)、独立探针、[构建说明](build.md)和[测试入口](testing.md)。

| 操作 | 应观察到的结果 |
| --- | --- |
| 断开设备，从声明输入执行 `./gradlew clean :app:assembleDebug :app:assembleRelease` | 两个变体均能打包，Release 不含诊断程序、对象或静态库，正式文件的路径、架构、加载依赖、权限和签名一致 |
| 无改动重建，再改一个服务源文件 | 前者无 Guest 编译链接，后者只编译该文件并重新链接、签名 RuntimeServices |
| 分别修改公共头、协议字段、权限文件和驱动 Info.plist | 实际使用方重新构建，权限或驱动描述变更进入签名和 APK，其他组件无无关重编 |
| 删除一个签名输出，再并行请求两个变体 | 依赖图恢复缺失产物，正式目标只有一个写入方 |
| 标准 APK 安装与独立探针 | 分别验证服务启动、场景显示、触控、音频驱动、视频插件发现；车载投屏按真实接收端验收 |

任务拆分见[Guest 构建待办](todo.md#guest-cmake-构建迁移)。
