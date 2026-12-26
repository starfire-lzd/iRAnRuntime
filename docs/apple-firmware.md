# 苹果固件内容清单

本页统计对应下述本地完整固件快照。标准 APK 不包含这些苹果资源，由设备首次运行时从 Apple 官方服务器下载并准备；历史完整包的清单和打包证据保留在本页。当前准备方式以[依赖说明](dependencies.md)和[工作区说明](workspace.md)为准。

快照中的高德路径使用准备后的整套 dyld 共享缓存，以及系统服务和资源。共享缓存共 **82 个文件、6,249,398,272 字节（5.820 GiB）**。它不是按 317 或 346 个镜像投影出的精简运行库。

清单快照为 2026-12-18，固件目标为 iPhone14,7、iOS 27.2.1 / 24B156。所有明细路径均相对于 `local/firmware/root/`。目录中的苹果来源文件包括准备工具处理后的版本，不能视为原始 IPSW 的逐字节副本。

快照之后从同版 OS 卷补入的 [VirtualAudio.plugin 和调音资源](dependencies.md#原生虚拟音频设备) 位于 `Library/Audio/`，不计入下表。

## 文件明细与证据口径

[apple-firmware-files.tsv](apple-firmware-files.tsv) 列出路径、来源分类、角色、逻辑字节数、证据等级、打包证据和文件级运行证据。明细不包含文件内容、用户应用 Data、密钥或证书内容，也不包含高德 IPA 和 Android/GPU 宿主的二进制。

证据分为三个层次：

- **运行映射/执行**：已有高德日志明确记录该共享缓存文件的映射、系统服务执行，或客体进入 dyld。
- **运行元数据查询**：日志记录了对确切文件路径的 `getattrlist` 查询；这不能证明文件内容已读取或完成渲染。
- **打包清单已列入**：已生成的 `runtime-manifest.json` 包含该路径，但选用日志没有更强的文件级运行证据。这不等于设备上已释放或使用。

本地普通文件共 2,369 个、7,058,574,119 字节（6.574 GiB）。明细排除 4 个身份或证书类文件的条目，共 1,944 字节，保留 **2,365 个文件、7,058,572,175 字节**。另有 7 个目录符号链接，不重复计算其目标文件：WebKit、WebKitLegacy 和五个 WebKit 扩展的常规路径指向 `System/Cryptexes/OS/` 中对应内容。

当前 2,369 个普通文件的路径均出现在已生成的 APK 打包清单中，未发现独立的“仅本地库存、尚未列入打包清单”文件。大量文件只有打包证据，仍不能称为已实际使用。

| 来源分类 | 文件数 | 字节数 |
| --- | ---: | ---: |
| 固件派生数据 | 4 | 283,181 |
| 生成身份配置 | 1 | 79 |
| 苹果固件 | 2,326 | 7,053,366,904 |
| 项目组件/配置 | 34 | 4,922,011 |

| 文件级证据 | 文件数 | 字节数 |
| --- | ---: | ---: |
| 打包清单已列入 | 2,237 | 593,955,283 |
| 运行元数据查询 | 31 | 210,939,820 |
| 运行映射/执行 | 97 | 6,253,677,072 |

运行证据选自本仓 `build/runtime-render/backboard.1vYItt/guest.log` 和 `backboard.Wyvzdq/` 下已有高德日志；TSV 给出具体文件及行号，不转录日志正文。打包证据来自 `app/build/generated/runtime/assets/runtime-manifest.json`。这些本机证据位于 Git 忽略目录，不随文档提交。

## 容量分解

下表按常规文件路径计逻辑字节数，不按磁盘分配块计费，也不统计目录符号链接目标的重复副本。FontServices 已从“其余私有框架资源”扣除，各行互不重叠。

| 内容 | 文件数 | 字节数 | GiB |
| --- | ---: | ---: | ---: |
| 共享缓存主文件及分片 | 82 | 6,249,398,272 | 5.820 |
| System/Library/Fonts | 265 | 397,456,818 | 0.370 |
| FontServices.framework | 1 | 61,473,880 | 0.057 |
| 其余私有框架资源 | 1,268 | 281,107,880 | 0.262 |
| 公开框架目录中的资源 | 25 | 11,664,270 | 0.011 |
| ICU | 2 | 36,108,003 | 0.034 |
| 语言识别数据 | 1 | 9,152,288 | 0.009 |
| 其余清单文件 | 721 | 12,210,764 | 0.011 |
| 明细合计 | 2,365 | 7,058,572,175 | 6.574 |

共享缓存为主文件 `dyld_shared_cache_arm64e` 加编号 01–81 的 81 个分片，其中包括 `.dylddata`、`.dyldreadonly` 和 `.dyldlinkedit` 分片。82 个文件均有映射日志；映射不表示每个页面已驻留内存，也不表示缓存中所有框架都执行过。旁边的 `idroid-cpu`、`idroid-screen-v7` 是准备状态或补丁数据，单独归为固件派生数据。

## 系统服务与资源

- **加载器与服务**：`usr/lib/dyld`、`usr/libexec/backboardd`、`usermanagerd`、`containermanagerd`、`containermanagerd_system`、`lsd`，以及 `usr/sbin/cfprefsd`、`notifyd` 均有当前高德运行日志中的执行或入口证据。
- **字体与国际化**：系统 Fonts、`FontServices.framework/CorePrivate/PingFangUI.ttc`、`usr/share/icu/` 和 `usr/share/langid/langid.inv` 列入部署。字体路径中的元数据查询在明细中单独标记，不据此推断每个字体被绘制。
- **UI 与图形资源**：UIKit、UIKitCore、QuartzCore、CoreText、CoreUI、CoreMaterial、CoreMaterial3D、MaterialKit、CoreEmoji、BackBoardServices、FrontBoardServices 的资源目录，以及 `IOHIDEventServicePlugin.plugin`。目录存在和被复制不代表其中每个资源文件已被读取。
- **WebKit**：WebKit、WebKitLegacy 资源及 GPUExtension、NetworkingExtension、WebContentExtension、WebContentEnhancedSecurityExtension、WebContentCaptivePortalExtension。现有清单只证明它们已列入打包；不能据此宣称高德 WebKit 导航已验收。
- **配置**：`SystemVersion.plist`、`System/Library/xpc/launchd.plist` 和 `System/Library/FeatureFlags/`。启动表用于提取原生服务参数；高德由项目管理器启动，不因此推断完整 launchd 系统已运行。
- **设备树**：`System/Library/Caches/idroid/DeviceTree` 为苹果固件设备树输入；`registry.bin`、`registry.version` 是准备工具形成的 IOKit 注册表及版本信息，属于派生数据。

`usr/local/` 内的运行器、诊断程序与配置，`usr/libexec/MobileGestaltHelper`、`reims-graphics.bundle` 及项目覆盖的 BackBoard 事件配置另列为项目组件/配置，不计入苹果固件文件数。派生数据可能包含由固件提取的设备信息，同样不属于可随源码分发的普通项目代码。

## 部署与打包范围

[deploy-root.sh](../tools/ikernel/deploy-root.sh) 的 `--root` 将准备后的根目录整体传输；`--from-package` 复制 dyld、整个共享缓存目录和 ICU，`--system-resources` 再加入指定的系统资源。它没有根据 317/346 个镜像名单裁剪共享缓存。

[run-app.sh](../scripts/run-app.sh) 的 `--capture-panel --ipa PATH` 隔离探针指定固件根目录和 IPA，[test-backboard.sh](../guest/runtime-render/test-backboard.sh) 为测试根目录复制整个 `System/`、`usr/lib/`、ICU、langid，并加入选定的系统服务、框架资源及自研组件。[resume-app.sh](../scripts/resume-app.sh) 的 `--capture-only` 复用已准备的根目录和应用 Data，并分配新的 scratch；这不是一次新的最小依赖计算。

桌面 APK 的 [package-runtime-assets.py](../scripts/package-runtime-assets.py) 使用 `add_tree(firmware)` 收集整个本地固件根目录，再覆盖项目服务和图形 bundle。固件目录内的本地诊断文件也会被这项全量收集覆盖；它们在明细中与苹果文件分开。当前 APK 的范围由本地输入决定，不能将整个 APK 的大小归因于苹果固件。

## 317/346 个镜像与整套缓存的体积比较

旧版原生宿主将选定镜像投影为 `__TEXT`、`__DATA`、`__AUTH` 等独立段；当前 ikernel 路径部署整套共享缓存。两者的镜像选择、文件形式和资源范围不同。317/346 是旧投影镜像数，82 是当前缓存文件数，不能直接相减或比较数量。

只读核对本机保留的旧 APK 后，镜像段统计如下。旧 APK 的数值仅用于容量对比，不进入本清单的固件文件明细。

| 内容 | 镜像/文件数 | 解压后逻辑字节 | APK 中压缩字节 |
| --- | ---: | ---: | ---: |
| 旧手机 native 镜像段 | 317 镜像 / 1,664 段 | 693,936,315 | 279,330,164 |
| 旧 desktop-native/native 镜像段 | 346 镜像 / 1,827 段 | 745,679,044 | 299,964,818 |
| 旧手机 native 全目录，含索引等 | 1,682 文件 | 1,036,846,492 | 370,072,714 |
| 旧 desktop-native/native 全目录，含索引等 | 1,845 文件 | 1,109,294,648 | 394,216,684 |
| 当前整套共享缓存 | 82 文件 | 6,249,398,272 | 2,290,300,923 |

当前 APK 为 **2,996,365,598 字节**；旧 APK 为 **1,668,233,152 字节**。旧 APK 同时包含手机、desktop 和 DATA 内容，不能把整个 APK 当成单套镜像的成本。当前缓存先按文件 gzip 为 `.rtd`，再以 ZIP stored 方式放入 APK，表中的压缩数值是这些 gzip 资源的合计，不是再次解压后的缓存大小。APK 总大小还含高德、资源、自研组件、Android 代码及 ZIP 开销。

旧数值依据 APK 内 `assets/iosruntime/native/`、`assets/iosruntime/desktop-native/native/` 的 ZIP 目录元数据；镜像段只计文件名带 `__TEXT`、`__DATA`、`__AUTH` 或 `__LINKEDIT` 的段文件。当前压缩数值按明细中的 82 个缓存路径对应 `.rtd` 条目求和。

## 已知边界

缓存文件级映射不能还原“高德实际使用的全部苹果框架”名单。框架代码大多位于共享缓存，框架目录中的 Info.plist、字体或 Assets.car 只是资源。当前日志没有逐镜像加载审计和逐页读取统计，不能从 82 个映射文件推断所有内部镜像已使用，也不能从某资源没有日志推断它可删除。

本清单记录本地现状及已有证据，不提供最小裁剪方案。统计不等于运行时内存占用，也没有将 WebKit 扩展部署、框架目录存在或初始化成功作为功能验收。
