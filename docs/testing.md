# 测试入口和设备验收

## 选择验证方式

| 要确认的行为 | 入口 | 失败时检查 |
| --- | --- | --- |
| Gradle 任务与 Android 检查 | `./gradlew :app:check` | 首个失败任务、源码或配置 |
| 本机工具及 Guest 接口回归 | `python3 -m unittest discover -s tests/ikernel -p 'test_*.py'` | 对应用例与实现。单项变更可缩小文件模式 |
| Darwin ABI 对照 | `tests/abi/check.sh xnu` | macOS 观测与内核语义差异 |
| 客体探针构建 | `tests/abi/check.sh build` | iPhoneOS SDK、编译与签名产物 |
| 正式用户路径 | [Gradle 安装和 APK 操作](../README.md#构建和安装) | 资源释放、服务启动、面板和实际输入 |
| [视频端口与传输](video-service.md#隔离协议探针) | `bash tests/video/build-probe.sh` 构建隔离探针，`python3 -m unittest discover -s tests/video -v` 验证宿主传输 | 分别检查端口、描述符、帧编号和像素步幅 |
| 车载交互 | 从 APK 进入无线桌面，操作真实接收端 | 分别核对连接、场景、视频帧和触控回传 |

`python3 tests/ikernel/test_sharing_service.py` 在 macOS 使用真实 NSXPC 匿名连接验证配对卡片事务的 64 位参数、提示通道可用性、独占、重复请求、断开释放和停止清理。它不注册宿主系统的 Mach 服务。设备端从正式无线入口连接 MacPlay，核对原生 carkitd 的 prox-card 请求完成，再分别检查 RemoteAlert、用户确认和车载会话。

`python3 tests/ikernel/test_remote_alert_presenter.py` 验证原生 presenter 就绪和 Android 已显示的双向确认、失败回收与连接失效。`python3 tests/ikernel/test_prompt_overlay.py` 执行 PromptLink 的请求编号、队列取消、替换连接和停止清理逻辑。设备验收需手动授予悬浮窗权限，返回 Android 桌面后从真实接收端发起连接；核对卡片可见、按钮结果回传、关闭后不遗留窗口，以及原生 RemoteAlert 的 activate/deactivate/invalidate 记录。

`python3 tests/ikernel/test_acc_stream_lifecycle.py` 和 `python3 guest/runtime-services/acc-transport/test_lifecycle.py` 使用实际读线程、socketpair 与模拟原生客户端，验证连接元数据分片、真实远端地址、首包、断开重连和旧回调隔离。`test_bluetooth_peer.py` 验证 Android 转发只将首部写入 HostLink，不写入 RFCOMM。独立 `tools/ikernel/iap2-probe.py` 同样使用连接首部，调用时必须通过 `--peer-address` 指定该配件实际代表的蓝牙地址；正式功能不依赖此探针。

## 首次固件下载与许可确认

| 命令 | 检测的故障 |
| --- | --- |
| `python3 -m unittest discover -s tests/ikernel -p test_runtime_firmware_consent.py` | 取消或打开官方协议链接误授权、同意前执行启动动作、浏览器返回后重复弹窗 |
| `python3 -m unittest discover -s tests/firmware` | HTTP Range 和 ZIP64 解析、截断下载续传、未同意时访问网络、安装合并覆盖应用数据 |
| `python3 -m unittest discover -s tests/ikernel -p test_runtime_assets.py` | 标准打包读取苹果输入、旧版固件在覆盖安装时被删除、项目资源更新或退休异常 |
| 在 `tools/fwprep/` 执行 `./with-apfs.sh test -run '^TestRuntime' -count=1 .` | Cryptex 链接、扩展元数据、系统默认配置或旧 HAL 清理错误，错误覆盖非空根目录 |

以上宿主测试分别使用本地 HTTP 服务、Android 替身和临时目录，不触碰手机，不下载真实固件。需要 Python 3、JDK 和项目指定的 Go 工具链；fwprep 测试通过 `with-apfs.sh` 使用项目 APFS 补丁。

真机验收使用标准 APK 的首页启动入口：未确认时不开始下载，打开 Apple 协议链接不自动同意；确认后显示进度，停止再启动可以续传。下载和准备完成后检查首次启动、覆盖安装后保留环境、已安装应用和数据，再分别验收渲染、触控及外接设备。完整下载会从 Apple 服务器传输约 11 GB 并写入应用私有目录，需要至少 25 GiB 可用空间。共享设备上先停止当前工作区，不能用清除应用数据代替升级验收。

## 内核线程与连接回归

`python3 -m unittest discover -s tests/ikernel -p test_kernel_thread_defaults.py -v` 检查 pthread 注册结构的紧凑布局、信号入口的 errno 保存、sigwait 消费与等待重试、sigpending 对宿主及线程和进程待处理信号的合并、线程 CPU/核簇分配，以及 CPU/TSD 跳板的指令编码和分支。用例同时编译 `pthread_defaults`、`sigwait` 和 `cpunumber` 三个 iPhoneOS 探针，产物在 `build/kernel-thread-tests/`。`tests/abi/check.sh xnu` 对照 macOS 的默认 mutex 策略和线程栈位置；Guest 探针实际运行需单独记录设备结果。

`python3 -m unittest discover -s tests/ikernel -p test_bluetooth_session.py -v` 使用本机阻塞套接字验证旧会话关闭、串行接管和关闭期间待接管连接的回收。该测试不验证车机 RFCOMM 或原生 iAP2 会话。

`test_wifi_associate.py` 检查加入请求的频率提示和 SSID/BSSID 匹配。`test_wifi_socket_binding.py` 检查明确源地址、接口与默认监听接口的选择，以及文件描述符请求的构造和网络绑定应答。`test_wifi_socket_broker.py` 使用 Android 平台替身执行宿主接收和关闭代码，检查分片请求、网络选择、描述符释放和关闭唤醒。`test_listener_environment.py` 检查 Guest exec 清除旧监听策略及服务声明。分别以 `python3 -m unittest discover -s tests/ikernel -p 文件名 -v` 运行。真实 Android 文件描述符传递、Network 归属、双栈监听和断网重连按[网络真机回归](network.md#android-真机回归)验收。

## GPU 补丁回归

在准备好补丁源码后运行下列定向用例。LLVM 工具路径使用本机安装位置，不加入仓库配置。

```sh
cd tools/gpu/work/src/metal2vulkan
METAL2VULKAN_LLVM_AS=/path/to/llvm-as cargo test -p metal2vulkan a_copys_loops_count_in_32_bits --lib -- --nocapture
RUSTFLAGS='--cfg m2v_gpu' cargo test -p metal2vulkan-runtime every_device_samples_textures_placed_in_a_shared_heap --lib --no-run
cd ../reims-vgpu
cargo test -p reims-vgpu --no-default-features --features testkit a_region_buffer_s_address_is_answered_after_its_create --lib -- --nocapture
```

上述用例分别检查异步复制的 32 位循环、Shared heap 纹理采样回归的编译，以及普通缓冲区的宿主 GPU 地址应答。Shared heap 的 `--no-run` 不执行设备采样。`./gradlew :app:assembleDebug` 构建配套 Android 库和 arm64e 图形 bundle，并将生成的 bundle 打入 APK；纹理内容和 VFX 应用渲染仍需设备验证。

## Guest 增量构建

在装有 Xcode 和 Android SDK CMake 3.22.1 的 Mac 上运行 `python3 -m unittest discover -s tests/ikernel -p 'test_guest_cmake.py'`。测试在 `build/guest-cmake/` 的临时副本中构建视频单目标和正式集合，检查无改动重建、服务单文件、公共头、三组协议、签名权限、场景和音频 plist 的影响范围及缺失产物恢复。同时检查已有 arm64e 构建树切换到 arm64、12 项正式产物的架构、arm64/arm64e IPC 与 arm64 XPC 归档、IPC 消费方的链接路径及 7 项诊断程序的架构。无需设备或固件。

## 应用安装回归

构建两个变体后运行 `python3 -m unittest discover -s tests/ikernel -p 'test_runtime_apk.py'`，检查首页、进程归属、两份 APK 系统资源和固定 RuntimeManager 入口。保留同轮的 `app/build/generated/guest/assets/`，测试会解压两个变体内的 RTD，逐字节对照 12 项正式产物、驱动 Info.plist 和 CodeResources，并核对 Debug 诊断清单与 Release 隔离。macOS 上的 `test_application_registration.py` 用 Foundation 检查原生记录构造和注销选择。用 test_ipa_archive.py、test_ipa_plist.py 检查 APK 使用的 Java 解析器和容器格式。test_manager_catalog.py、test_runtime_control.py 覆盖活动进程保护、同步应答和断线重连。

用 `tests/ikernel/build-uikit-ipa.sh scene` 和 `legacy` 生成不同标识的样本。将样本作为普通文件放入手机下载目录，从首页和文件管理器分别打开。确认安装、重启、升级和卸载后核对用户目录、应用自己的数据和 Guest 的 `/private/var/tmp/runtime-installer.log` 中的 `RuntimeInstaller lsd=`。样本文件不属于 APK 运行依赖。

保持 UIKitProbe 运行，依次用 `UIKIT_PROBE_VERSION=1.0 UIKIT_PROBE_BUILD=1 bash tests/ikernel/build-uikit-ipa.sh catalog build/Catalog1.ipa` 和版本 2.0、构建号 2 生成 CatalogProbe 两版。通过系统文件选择器安装第一版并启动，结束 CatalogProbe 后升级并再次启动，界面应显示 Version 2.0 / first 1.0。结束并卸载 CatalogProbe，核对原生查询、程序和数据目录均已移除，UIKitProbe 的 PID、代次与页面状态保持不变。断开 RuntimeControl 后检查全量同步和再次启动。

## 启动和热切换耗时

用同一 APK 先启动再停止工作区。再次启动 UIKitProbe，分别记录 ActivityTaskManager 的任务入口、Runtime assets ready、Catalog synchronized、Guest 前台快照和录屏中首个可辨认的 UIKit 页面。Android 面板 Displayed 仅代表宿主窗口。再从首页切换至 TextProbe 并返回 UIKitProbe，检查热切换不出现资源准备文案。结束前台 TextProbe 后返回 UIKitProbe，全程不向页面发送触控，确认静态页面可见。长按「启动运行环境」执行修复后，下一次启动仍应复用资源。

## 导航栈与切换首帧

用 navigation 模式构建 UIKitProbe，按普通 IPA 安装。进入 Push 后切换到 TextProbe，返回 UIKitProbe。再切到 TextProbe，从首页结束它，返回 UIKitProbe。两次返回均应在无触摸时显示 Push。录屏逐帧核对目标面板是否出现旧页面。检查 Guest 的 runtime-manager.log 中 NavigationProbe 事件，同一进程的 session、scene、window 和 nav 应保持一致，栈深度保持 2，后台出现 didEnterBackground，恢复出现 didBecomeActive。结束进程或销毁场景后才允许断开和重新连接。最后在 Push 页执行原生侧滑，应回到 Root。

## 原生编辑与系统输入法

设置 `ANDROID_HOME` 指向含 API 35 的 SDK，`ROBOLECTRIC_CLASSPATH` 指向 [Robolectric 与 JUnit](dependencies.md) 的运行类路径，包含 AndroidX Test AAR 中的 `classes.jar`。使用 JDK 17 执行 `python3 -m unittest discover -s tests/ikernel -p test_android_text_input_bridge.py`。缺少类路径时跳过。用例在 `build/password-input/` 生成 HostLink Java 协议并编译输入桥，验证密码组合、选区变化、退格、回车、连接切换和普通文本输入，无需设备。

`python3 -m unittest discover -s tests/ikernel -p test_runtime_text_input.py` 在 macOS 使用 Foundation 和模拟编辑会话验证服务端的队列、状态与过期操作。面板重连和分片消息分别由 `test_panel_link.py` 与 `test_hostlink_panel_reader.py` 覆盖。

在 K70 上通过系统键盘输入英文、切换输入框、九宫格选词「你好」、退格并点搜索，检查控件内容、光标和键盘显隐。多行框按回车应换行。密码框使用测试字符，检查 `dumpsys input_method` 的当前 EditorInfo 对文本密码框报告 `inputType=0x80001`，保留禁止个性化学习标志。分别记录逐键输入后的选区与候选确认次数，输入法保持不变，UIKit 只显示掩码。普通 IPA 应显示 No Runtime injection，并核对应用实际加载的镜像。


用 `bash tests/ikernel/build-uikit-ipa.sh text-input build/TextProbe.ipa` 生成独立的 UIKit 输入样本，按普通 IPA 导入。依次点击 First、Second、密码框、多行框和 End editing。对照 `runtime-manager.log` 中 TextProbe 的动态库加载情况、场景标识、原生编辑通知、UTF-16 选区与 TextInputService 的会话标识。First 输入 `Hello AndroidRuntime` 后应有变更通知、`expected=1` 和选区 20…20。切换至 Second 后验证旧会话不能修改新控件。仅有焦点通知或监听器启动日志不能证明 RTI 编辑成功。

- 从 Second 单击 Password，先在单框模式完成两轮组合确认。另起一轮，点「Add second password field (paired test)」再分别单击两个密码框。结合录屏、`TextProbe focus`、RTI 会话和各框掩码确认首次点按是否生效。UIKit 手势可能截获触摸，不能单靠 `tap` 计数判断。两个密码框分别统计[即时校验](password-input.md#即时校验)，不记录正文。
- 点「Prepare First」，样本设置 `a😀b` 并选中 1…3，核对 `TextProbe prepared` 和实际选区。等待输入法显示，不输入时正文应保持不变。用键盘确认替换，再退格至空并重新输入，核对 RuntimeServices PID 与代次不变。
- 点「Open Web editing sample」，滚动到本地网页。核对 runtime-manager.log 中同一宿主的 WebContent、GPU 和 Networking 进程及独立 PID。确认页面可见，点击 Web input 后检查脚本返回的 `TextProbe web event=pointerdown` 和 `focusin`，目标均为 `web-input`。
- 分别在 First、网页单行框和多行框输入 `a😀b`，选中表情，确认 UTF-16 选区 1…3，替换为「好」后应显示 `a好b`，光标在 2。多行框另测换行，在富文本区选中一个单词后用中文候选替换。对照 `TextProbe web` 的目标、焦点、input 和选区事件及画面。若页面未加载，单独记录 WebKit 启动状态。
- 单屏恢复测试用 TextProbe 和 UIKitProbe。First 输入 1，记录应用与 RuntimeServices 的 PID、代次和会话。仅重启 RuntimeServices，等待新会话，原框继续输入 2 后应显示 12。切到 UIKitProbe，返回 TextProbe 后先不触摸，核对正文、光标和键盘。用密码框复测，只记录掩码数量。点 End editing 后再次重启服务，键盘应保持收起。用 `runtime-scene-host.log` 的 `rebound layer` 和 `runtime-manager.log` 的 `TextInputService validated` 分别核对图层与输入目标。
- 在主副屏分别建立输入会话，保留未确认组合后切换应用、移除副屏、重连面板、重启 RuntimeServices，每次恢复后仅提交一次新字符。对照各屏编号、RTI 操作和控件最终内容，旧编号不得再发起编辑，已提交操作不得重放。

用 `bash tests/ikernel/build-uikit-ipa.sh navigation build/Navigation.ipa` 生成 UIKitProbe，通过首页「安装 IPA」导入。样本枚举已加载的动态库，应显示 No Runtime injection。点 Push 后分别测试左缘右滑、导航栏返回和 Android 系统返回。NativePanelActivity 通过 HostLink 触控发送左缘右滑；Push 应退一层。点 Present 后从标题栏下滑，Present 应关闭，Locked 应保留并由 Done 关闭。根页通过 Android Home 回到桌面。逐次核对页面标题、深度和任务恢复后的状态，不能只看触控日志。

给两个已安装应用分别点「添加到桌面」，在系统桌面确认。停止运行后点第一个图标，进入详情页，回桌面点第二个图标。打开系统最近任务，从第一张卡片返回，确认详情页和触控恢复。重复点相同图标，核对 `adb shell dumpsys activity recents` 中每个安装实例只有一条 IpaTaskActivity 任务。通过管理页结束其中一个应用，确认另一应用仍可操作。升级保留原入口，卸载重装后旧入口失效。

## 多应用生命周期回归

`test_running_board_registry.py` 检查进程记录扩容、按标识查询、代次、订阅和退出。
`test_runtime_board_launch.py` 检查不同应用的启动回调、超时与断言清理。在 K70 从首页依次启动、切换、结束并重启应用，核对 `adb logcat -s Runtime` 中 Guest 的 PID、代次和前台状态，同时核对画面与触控。

## 设备脚本索引

以下工具在仓库根目录使用，依赖 macOS 工具链、ADB 和明确的 `ANDROID_SERIAL`。先停止占用同一设备的工作区，避免争用蓝牙、显示和端口。单台设备同时只运行一套专项环境。

| 脚本 | 输入与行为 | 用途或输出 |
| --- | --- | --- |
| [run-app.sh](../scripts/run-app.sh) | 默认构建、安装并打开首页；`--no-build` 复用已安装 APK | `--capture-panel --ipa PATH` 使用显式样本启动隔离 Guest/GPU 探针 |
| [deploy-runtime.sh](../scripts/deploy-runtime.sh) | 已有 Debug APK，覆盖安装并打开首页 | 部署诊断 |
| [resume-app.sh](../scripts/resume-app.sh) | 默认打开已安装首页；`--capture-only` 读取运行目录、推送内核并重新启动专项 Guest/GPU | 面板恢复或隔离环境捕获 |
| [run-carplay.sh](../scripts/run-carplay.sh) | 准备设备基线或用 `--device-root` 复用已有基线，运行车载服务探针 | 服务就绪与设备日志 |
| [run-carplay-desktop.sh](../scripts/run-carplay-desktop.sh) | 已准备的设备基线、桌面资源及 GPU，支持虚拟显示或无线接收端；`--ipa PATH` 可重复传入专项附加应用 | 桌面、显示和协议诊断 |
| [test-backboard.sh](../guest/runtime-render/test-backboard.sh) | 专项脚本调用，组装隔离环境并启动 Guest | `build/runtime-render/` 下的运行记录、日志或捕获画面 |

构建关系见[构建说明](build.md)。`package-runtime-assets.py` 在构建机归档固件、补充声明和已编译 Guest 组件，不访问设备。独立探针使用同一 RuntimeManager 和固件声明。`--probe-app` 按应用标识查找已登记样本，`--probe-exec` 运行独立诊断程序。服务选择见[服务目录](services.md)。

独立探针构建并部署同一 `/usr/local/bin/runtime-manager` 和 `/usr/local/bin/runtime-services`。RuntimeServices 承载 DNS 与 Trust，使用同一 Bootstrap 命名空间，服务任务按名称查询去重启动。探针保留原始 `/System/Library/xpc/launchd.plist`；`scripts/prepare-probe-catalog.py WORK OUTPUT` 将样本暂存元数据写为普通 `runtime-users.json`，系统 CarPlay 使用 `/Applications/CarPlay.app/CarPlay`。

`--probe-app BUNDLE [DYLIB_PATH]` 按正式目录启动应用，可将绝对路径诊断动态库仅注入目标应用。`--probe-exec PATH [ARG...]` 继承诊断环境运行独立程序，不自动启动 SceneHost。Render 探针通过 `IOSRUNTIME_PROVIDERS_PLIST` 指定测试声明，`IOSRUNTIME_PROBE_PROGRAM` 和 `IOSRUNTIME_PROBE_ARGS_JSON` 指定程序及参数；这些输入不改变 APK 的正式启动路径。

`test_probe_catalog.py` 检查普通应用目录及探针服务部署入口，`test_runtime_firmware.py` 检查固件声明解析和名称归属。`tests/ikernel/test-trust-service.sh DEVICE_ROOT` 构建 RuntimeServices 与原生 SecTrust 客户端，依赖前台 Android 证书桥和已准备的固件根目录；验证结果写入本机 `build/trust-service-strict.*`。DNS 与 Trust 的并发、单模块重启及宿主退出恢复还需分别记录真实客户端响应与 Guest PID，不能用宿主模块测试代替。

`python3 tests/ikernel/test_manager_probe_start.py` 编译执行 RuntimeManager 的事件循环，替换进程和 Mach 端点，检查 `--probe-app` 等待目录注册期间仍处理 Bootstrap、注册成功后启动一次，以及注册或启动失败时的退出状态和服务回收。该宿主回归不启动设备。


`run-carplay.sh` 准备或复用 `/data/local/tmp` 基线并运行服务探针；`run-carplay-desktop.sh` 复用该基线，推送桌面资源并运行显示或无线专项。`test-backboard.sh` 负责专项隔离目录、补充服务声明和捕获；这些脚本拥有独立于 APK 服务的运行环境。它们会修改设备测试目录、启动进程及占用硬件，桌面脚本还会停止 APK 和已有 GPU/显示中继。专项结果不能用于证明 APK 在干净设备上能独立启动。

默认快捷脚本打开正式首页，应用选择、安装、资源准备和工作区启动均走 APK 自身路径。隔离捕获模式单独记录探针结果。

## 工程基础治理验收

用没有专项脚本部署目录的测试环境，从已声明的本地输入构建 APK。安装后从桌面图标进入，依次验证主页、应用启动、返回、恢复、停止和无线工作区启动。记录设备、构建变体及每项实际观察。确认 Debug 和 Release 的合并清单都只有一个桌面入口，并验证正式路径不依赖 Debug 组件。

编译、安装、主屏渲染、触控、无线显示和车载应用交互分别记录。把工作区启动与接收端地图可用分开验收。设备日志与截图保存在本地 `build/`。

## 历史设备记录

### 小米 15 内核、网络与 GPU 兼容性回归（2026-12-25）

设备为小米 15（24129PN74C，Adreno 830），覆盖安装 Debug APK，保留已安装 IPA 和数据。Guest 探针使用 APK 内核与正式安装的系统根；网络和 GPU 地址探针在目标应用进程中运行。

| 项目 | 实测结果 |
| --- | --- |
| 正式入口 | 从首页启动高德地图，地图出图，触控操作有响应 |
| pthread 注册 | 默认 mutex 策略为 3，与 macOS 对照一致；新线程栈距主线程栈小于 256 MB |
| sigwait 与 sigpending | 等待、消费、待处理信号保留及错误返回探针退出 0，输出 `done` |
| CPU/核簇提示 | 四个线程得到 `0 7 1 6`，均在 8 个逻辑 CPU 范围内；重复查询稳定 |
| errno | 真实 SIGUSR1 处理期间执行失败的 open，返回后保留被中断代码的 errno |
| Android Network | 物理 Wi-Fi 上的 IPv4/IPv6、UDP/TCP 套接字均完成绑定和解除；SO_MARK 为 `0 → 0x50073 → 0`，地址和端口保持，描述符回收及关闭后拒绝连接检查通过 |
| Shared heap | 系统 Vulkan 驱动上的两个纹理均不接受堆内存类型，独立分配后的写入、回读与采样通过；普通和双副本路径均通过，无跳过用例 |
| GPU 地址与参数缓冲区 | Guest 写入缓冲区 GPU 地址后，由 GPU 解引用并计算得到 `5,12,24,36`，参数反射返回 2 项 |
| 蓝牙监听 | 无线入口发布真实 iAP2 RFCOMM 监听，停止工作区后释放端点 |

记录位于 `build/xiaomi15-idroid-validation/`。真实车机 RFCOMM 重连交接、主动加入网络的信道提示效果和 opaque pointee 特殊反射分支尚未覆盖。Adreno 750 专有驱动的异步复制故障不由本次 Adreno 830 实测证明，32 位循环保持翻译器回归验证。

### 直显验证

小米 15（Adreno 830）使用系统 Vulkan 驱动，在 1170×2532 原始渲染分辨率下完成地图往返平移。
SurfaceFlinger 连续 127 帧的呈现记录为 59.98 FPS，帧间隔中位数 16.46 ms，P95 24.69 ms。
GPU host 以实际 flip 完成或复制确认归还缓冲区复用权限，50 ms 只作为慢提交日志阈值。
Android 面板保留最后一张 GPU 缓冲区，切换前后台后可恢复静止画面。

已知问题：地图部分地名文字未显示，首页透明区域仍可能出现重影；K70 的性能与动态画面尚待用同版 host 复测。

### K70 独立包

K70 独立包已完成隐私授权和使用期间定位授权，原生面板显示地图和中文首页，触摸可进入驾车路线输入页。定位探针收到 4 次真实定位和 2 次罗盘回调，未使用模拟位置。地图后台连续 60 秒捕获 88 帧并维持进程运行。首次授权状态保存在独立客体 Data 中。

平移缩放和导航全流程尚未完成独立项目验收。截图与设备日志保留在本机 `build/`，不进入 Git。

## HostLink 验收

运行 `python3 -m unittest discover -s tests/ikernel -k hostlink -k host_devices -k panel_link -k wifi_link -k runtime_control -k running_board_registry`。需要 Python 3、JDK 17 和 C/C++ 编译器。宿主测试核对协议互解、拆包连包、设备回收、请求乱序、超时和重连恢复。

K70 安装标准 APK 后，从首页启动工作区，通过 `adb shell ss -xl` 检查 [各端点](hostlink.md)，切换应用并对照 Guest 日志和实际画面。退出工作区后确认监听消失，再启动检查每个端点只有一个监听者。无线工作区分别检查 Wi-Fi、蓝牙、提示与音频；外接设备建联和实际播放独立验收。

独立 shell 探针使用 Debug 的 HostLinkProbeActivity 和 HostLinkProbeService，通过 `tcp_port` 连接显式启动的探针。独立网络测试 APK 的 `wifi-tcp-port` 用于同一调试适配。探针与正式运行环境不能同时占用设备。首页不启动这些适配器。

### 模块边界与设备重启

`test_hostlink_protocol.py` 检查三套协议生成产物和跨语言互解。面板测试用一条 UDS 交错投递焦点和电源事件，单独停用、恢复逻辑设备，再断开并重连。网络测试覆盖无线状态、P2P 和 mDNS 的独立注册与关闭。应用控制测试核对请求编号、状态先后顺序、超时及断线恢复。

在设备上检查 `adb shell ss -xa` 的 LISTEN 和 ESTAB。应用工作区应同时存在 `runtime-control.sock`、`runtime-trust.sock`、`@androidruntime-gpu`、`@androidruntime-display` 和硬件端点。无线工作区另有 `carplay-prompt.sock`，音频监听在客体打开扬声器时建立。每次停止后核对监听消失，再次启动时检查画面、输入和服务可用性。

`python3 -m unittest discover -s tests/ikernel -k ipc_descriptor -k runtime_ipc -k hostlink_transport` 检查描述符传递与回收、显示中继、短读写、EINTR、对端断开和 fork 后副本关闭。设备回归同时检查显示窗口重新创建和整组服务停止后的端点。

## 后台执行、退出与双屏

在 macOS 上运行 `tests/ikernel/build-uikit-ipa.sh multi build/RuntimeMulti.ipa`。脚本用 iPhoneOS SDK 编译、签名并打包测试应用。通过首页导入该 IPA 和另一个普通 IPA。测试应用每秒向自身数据容器的 `Documents/RuntimeMulti.log` 追加心跳，同时记录进程标识、场景标识、触控、后台任务与终止回调。日志只用于验收。卸载测试应用会一并移除这些记录。

1. 切换到另一个应用。对照 AndroidRuntime 日志中的 PID、代次和状态与测试应用的心跳。挂起期间心跳应停止，切回后同一进程继续计数并响应触控。
2. 点击「开启 8 秒后台任务」后立即切换。任务结束前应继续计数，释放断言并经过宽限后才可挂起。
3. 从首页分别结束正常、已挂起和主线程阻塞的应用。核对 runtime-scene-host.log 的 graceful termination、RuntimeMulti.log 的 application-will-terminate 与 RuntimeManager 的实际退出状态。正常与恢复挂起后退出应各收到一次回调，wait=0。点击「阻塞主线程 12 秒」后立即结束应用，三秒超时后应为 wait=9。单应用退出时另一应用的 PID 与代次保持不变，重新打开已退出的应用应取得新代次。停止运行环境时，前台与挂起应用各自完成退出后再回收服务。
4. 从首页在副屏打开应用，分别操作两屏，核对两屏场景标识和触控计数。用同一应用的两个场景验证独立输入。将副屏从 1170×2532 调到 1080×2160，两屏分别再点击一次，核对原场景标识不变、触控计数各增加一次。关闭并重新接入副屏，主屏应保持交互。

宿主测试 `test_running_board_registry.py` 检查挂起策略、后台任务、真实子进程退出与旧句柄；`test_runtime_control.py` 检查控制消息关联、挂起和退出状态、显示接入和关闭。内核安全点和 UIKit 窗口行为以设备结果为准。

## 原生 CoreLocation 设备验证

[真机字段对照](analysis/locationd/10-device.md)使用独立 UIKit 样本。macOS 执行 `bash tests/ikernel/location-trace/build.sh`，用 iPhoneOS SDK、codesign 和 ditto 将 main.m 与 Info.plist 打成 `build/location-trace/LocationTrace.ipa`，不连接设备。安装运行后会请求定位并在应用容器记录真实坐标，后台采集结束后点停止。Python 3 标准库工具 `python3 tests/ikernel/location_trace.py LOG.jsonl` 将导出的事件转换为标准输出 JSONL，`--same-site` 增加同地点精度对照。执行 `python3 -B tests/ikernel/test_location_trace.py` 验证两种布局、缓存匹配、授权与精度过滤。

先从普通工作区停止运行，确保 AndroidRuntime 已获前台位置权限且设备定位开启。Debug APK 自带独立客户端，使用随包 RuntimeManager 和 RuntimeServices。

```sh
ANDROID_SERIAL=DEVICE ./gradlew :app:installDebug
adb -s DEVICE shell am start -n dev.androidruntime.ikernel/dev.iosruntime.ikernel.HostActivity --es probe native-location
adb -s DEVICE shell run-as dev.androidruntime.ikernel grep NATIVE_LOCATION files/runtime/debug-host/ikernel.log
```

检查授权回调、持续订阅、同一时间戳的硬件采样、回调及同步读取的双轴比对（含 `coordinate` 和 `rawCoordinate`）、停止、重订阅、单次请求和主线程回调。在 K70 上另核对两轮日志均含 `calibration phase=` 和 `axes=3`，表示按时间戳验证了原生 CLHeading 三轴与硬件测量值减偏置的结果。停止后应有 `calibration_stopped empty=1`。无偏置传感器时只验收航向与空响应。航向精度 -1 表示硬件未提供估计。成功日志包含 `summary=PASS` 和 `bridge_loaded=0`。普通应用另从首页启动，拖动地图后点定位并检查回中和底图。完整停止工作区后重新启动，再向反方向拖动，确认蓝点和底图都回到设备所在区域。宿主运行 `python3 tests/ikernel/test_location_metadata.py` 验证字段转换、定位源断连重订阅和同步接口。

## 原生 CoreMotion 设备验证

[运动探针](../guest/runtime-services/motion/README.md#验证) 使用 Debug APK 的 native-motion 入口，连接真实 Android 传感器。在 Android 设置中依次拒绝、允许、撤销身体活动权限，每次重新启动探针，核对 NATIVE_MOTION authorization 依次为 2、3、2。有气压计且已授权时，核对两轮 NATIVE_MOTION altitude 回调和停止后的静默。Android sensorservice 的 hPa 读数应约为 CMAltitudeData.pressure 的 10 倍。无气压计时要求 `barometer=0 hid=0 native=0`，有气压计时三项均为 1，授权变化不改变硬件结论。与正式工作区共用面板端点，运行前先停止工作区。宿主运行 `python3 tests/ikernel/test_motion_service.py`，覆盖采样间隔、首包处理、按通道分发、断线重订阅和停止重启。

宿主执行 `python3 tests/ikernel/test_motion_capabilities.py`，检查五处能力常量、版本和范围不匹配、fork 继承。用 [iPhone 罗盘采集应用](../tests/compass-reference/README.md) 导出提示与航向 JSONL。

缺少 CPAS 时，`native-location` 在航向订阅和停止后均应收到 `kCLConnectionMessageError` 和数字 `CMErrorMessage=103`，实时偏置扩展单独核对。另起 `native-motion`，按 `NATIVE_MOTION pid=` 对齐同轮 `LocationService compass pid=` 日志，检查原生查询后的磁场与姿态回调、停止及重订阅。没有对应请求时，原生错误消费行为仍待验证。

## 守护进程状态与死亡通知

在安装 APK 后从首页启动普通 IPA。核对 RuntimeManager 日志中 RuntimeSceneHost 的首次 `RuntimeBoard death` 记录，subscriber 与 target 均为场景宿主 PID，role 为 2，result 为 0。

[独立探针](../tests/ikernel/runtime-board-daemon.m)使用 Xcode 的 iPhoneOS SDK、Foundation 和固件 RunningBoardServices。停止正式工作区，在独立 Guest 根目录使用与 APK 同版的 RuntimeManager、RuntimeServices 和服务声明。探针会终止该测试环境中的 `/usr/sbin/cfprefsd`，仅用于隔离环境。

```sh
mkdir -p build/runtime-board
xcrun --sdk iphoneos clang -target arm64-apple-ios16.0 -fobjc-arc -fblocks -framework Foundation \
    tests/ikernel/runtime-board-daemon.m -o build/runtime-board/daemon-monitor
codesign -f -s - build/runtime-board/daemon-monitor
```

将产物部署到测试根目录的 `/usr/local/bin/daemon-monitor`，以 `/usr/local/bin/runtime-manager --probe-exec /usr/local/bin/daemon-monitor` 启动。检查客户端先收到目标的运行状态，再收到终止状态和一次死亡通知。重新查询 Bootstrap 服务触发启动，原监视器应收到新 PID 的运行状态。通过标志为 `BOARD PASS` 和退出码 0。

## 后台执行资格与定位订阅

运行 `python3 -m unittest discover -s tests/ikernel -p 'test_*board*.py'`。macOS 宿主用真实子进程验证挂起和恢复，模拟单调时钟推进、恢复失败、授权撤销和端口错误。定位用例直接调用 LocationService 的订阅汇总逻辑，检查同 PID 两个订阅只申请一次、撤销定位不结束短任务、停止服务后释放资格。

执行 `bash tests/ikernel/build-uikit-ipa.sh board build/board-work/BoardProbe.ipa`。通过首页文件选择器安装普通 IPA。点击开始后台定位和申请短任务，切换至其他 IPA 后在 RuntimeManager 日志按 PID 和代次核对 `reason=location` 和 `reason=task`。短任务到期后应仍有定位资格，返回停止定位，再切走验证挂起。测试界面只显示回调次数，不记录位置。若 Android 未授权位置，预期没有定位资格。测试结束后停止定位、结束短任务并退出应用。

重建 RuntimeServices 前让 BoardProbe 留在前台并取得定位回调。仅重建服务宿主，先不操作探针。对照新宿主的两个 Bootstrap check-in、`LocationService startup notification status=0` 和原场景的 `event=service-started`。按原 PID 查新宿主的 `LocationService open`、`registered`、`demand` 和新定位令牌，并核对同一 manager 的 `event=first-update`、通知序次和递增的回调数。连续重建两次，确认接收权能再次交还。令牌编号可能复用，按 `holder` 和 `start_ms` 区分两次申请。通知送达只证明探针观察到启动事件。若没有自动恢复，先点“同进程新定位管理器”，核对同 PID 下不同 manager 的 `control first-update` 和自动停止。再分别测试原 manager 手动停止后开始、新进程首次启动。对照组回调不能计入原 manager 的恢复结果。

在 Android 设置中撤销定位权限，记录 Host PID 是否改变。若进程被回收，从正式入口重新打开工作区，检查定位拒绝、无定位令牌及无 location 前台服务类型。若进程存活，另查短任务未被撤销。在设置中重新授权后返回面板，对照当前进程的授权、订阅、令牌与回调。AppOps 限制单独记录。

BoardProbe 的“原生断言与到期回调”逐项申请旧式断言，随后申请 6 秒任务，提前 2 秒预警。核对客户端日志 `BoardProbe duration result` 中预警和失效各一次。仅见服务端 `task deadline` 不能判定通过。“CPU 上限对比”在相同双线程负载下记录基线、20% 限制、撤销后三段 CPU 时间与墙钟时间之比。定位撤权期间同时观察应用授权回调、定位令牌、前台服务类型和独立任务。测试后恢复原权限状态。

设置 `BOARD_HARDWARE=1` 构建 board IPA 可增加“硬件权限与撤销（20 秒）”。该版本声明音频、配件、蓝牙、通话和运动后台模式。首页安装时按需要申请 Android 权限，该按钮只检查授权和断言。对照 `BoardProbe hardware TCC`、各原因的 `acquired` 和 RuntimeManager 的 `cpu=acquire`。在 20 秒内限制一种已授权的 AppOp，核对对应令牌撤销和原生失效通知，其他原因应保持到探针主动释放。恢复原权限，重新申请验证。无配件时原因 3 应拒绝。真实外设数据、音频输入和通话需另用相应会话验证。

同一 IPA 的“运动采集”通过 CMMotionManager 同时订阅加速度、陀螺仪、磁力计和设备运动。检查 `BoardMotion result=PASS`、停止后回调为零及令牌释放。“麦克风输入”和“本机语音回环”分别使用 Record 和 PlayAndRecord，短时使用真实麦克风。只保留帧数和信号统计，通话媒体只发往本机 UDP 端点。核对 `BoardCall` 的非零输入、媒体收发、前台服务类型以及停止后的断言和设备释放。“分享扩展”通过 NSExtension 请求同包 BoardShare.appex，检查独立 PID 和输入项数量。展示后按 Home，返回原任务，点击远程界面的“回执并结束”。按请求 ID 比对 presented、completion 和扩展端 remote-ended，核对原因 9、13 及系统会话令牌的撤销或到期。结束宿主后核对两个 PID 对应代次的退出事件。

“切换屏幕常亮”通过 UIApplication 的 idleTimerDisabled 申请或取消常亮。核对当前 Android 窗口的 KEEP_SCREEN_ON 标志。场景请求来自客户端设置，系统防休眠请求另查 idle-sleep 令牌。比较启动时记录同一设备上的 `BoardProbe main-to-window`、进程代次与 `RuntimeBoard prefetch`。计时从 main 到 makeKeyAndVisible 返回，CPU 时间按进程汇总，峰值常驻内存单位为字节。面板呈现首帧需要独立测量。

用 `python3 scripts/runtime-board-grants.py runtime-manager.log --pid 16` 汇总指定进程仍持有的后台资格。输入应包含本次启动以来完整的 RuntimeManager 日志，也可通过标准输入传入。省略 `--pid` 列出所有目标。脚本只用 Python 标准库，不访问设备。输出按 PID、代次和令牌排列，窗口可见性另看场景日志。

## 普通音乐应用与音频输出

在 macOS 上运行 `bash tests/ikernel/build-music-ipa.sh`，可传入输出目录。脚本使用 Python 3 标准库合成两首 44.1 kHz 双声道循环曲，使用 Xcode 的 iPhoneOS SDK 和 codesign 构建 `build/music/RuntimeMusic.ipa` 和 `RuntimeMusicB.ipa`。两者标识独立，均声明后台音频，使用 UIKit、AVAudioSession 和 AVAudioPlayer。将 IPA 放到手机的下载目录，在首页通过“安装 IPA”分别选取。测试应用不随 APK 发布。

1. 在没有外接设备时启动第一个应用并播放。检查应用容器 `Documents/RuntimeMusic.log` 的会话激活结果、isPlaying 和 currentTime。每首曲子循环周期为 8 秒。检查 RuntimeManager 的 `VA Init Status: 0`、`port phdm` 和 RuntimeAudio 首帧。Android 日志 `AudioTrack played PCM` 中 head 超过 signalFrame 表示播放头越过首个非静音采样所在帧。记录系统媒体音量和静音状态。
   - 在应用日志中对照 `route phase=play`、`pause`、再次 `play` 和 `stop`。播放时应有输出，逐项记录 type、uid、speaker、hdmi。路由变更看 `phase=change`。只有原生端口匹配 BuiltInSpeaker 才记为应用识别到内建扬声器。
   - 对照 Android 同一时段的 `AudioTrack played PCM`。device 是设备类型，speaker 表示是否为内建扬声器，unknown 表示当时未取得路由。由用户确认外放可听、暂停静音、续播连贯、停止后无残音，记录是否有断续或失真。
   - 暂停时检查进度停住，续播后继续推进。单应用点 STOP 后核对 `session_inactive=1`，最后一个 HAL 客户端停止后按 Android session 对应 `AudioTrack released`。暂停期间允许保留会话。
2. 切换到非音乐应用，观察至少 30 秒，检查后台心跳、播放进度和 AudioFlinger 轨道的 Server 帧位置。RuntimeBoard 的 `grant` 日志中 `op=5235` 的 owner 应是 audiomxd，target 应是音乐进程。返回暂停后再切走，确认断言释放并在其他任务结束后挂起。返回时核对 PID、代次、进度和触控。
3. 让第一个音乐应用持续播放，启动第二个音乐应用并播放。检查前者收到中断开始（type=1）、失去播放断言并挂起。点击第二个应用的 STOP 释放会话，保持前者在后台，检查中断结束（type=0、options=1）、重新授权及原 PID 和代次上的播放进度。交换角色重复验证。在另一应用前台时结束播放应用，按令牌核对 revoke、退出状态和音轨释放。重新启动应使用新代次和新令牌。

`bash tests/ikernel/check-runtime-audio.sh` 使用 macOS SDK 检查数字终端、未注册的 Speaker UID、未支持的 hdsp/outp/0、采样时钟、双客户端启停、重开格式头和 PCM 输出，不连接手机。原生服务发现、加载、后台调度和扬声器输出需单独在设备上验证。

独立 Guest 探针 `tests/ikernel/native-audio.m` 接受一条 Guest 内的 WAV 路径。用下列命令构建，测试曲目可取自同一脚本生成的 IPA。仅在独立探针根目录部署可执行文件和音轨，通过 RuntimeManager 的 `--probe-exec /usr/local/bin/native-audio /usr/local/bin/track.wav` 运行。探针记录激活、播放、暂停、续播和停止时的端口快照。播放两秒后检查输出和进度，暂停后续播一秒，再停止并释放会话。退出码 0 要求播放时有输出，端口类型按快照单独判读。正式 APK 不包含此探针。

```bash
xcrun --sdk iphoneos clang -target arm64-apple-ios16.0 -fobjc-arc -Wall -Wextra -Werror \
    -framework Foundation -framework AVFoundation tests/ikernel/native-audio.m -o build/music/native-audio
codesign -f -s - build/music/native-audio
unzip -p build/music/RuntimeMusic.ipa '*/original-a.wav' > build/music/track.wav
```

网页 HTTPS 探针可通过 TextProbe 的 `TEXT_PROBE_WEB_URL=https://example.com` 环境变量加载在线页。等待 `TextProbe HTTPS result` 返回 URL、标题和正文，同时核对设备画面及 RuntimeTrust 证书验证结果。


## 苹果资源准备

```sh
python3 -m unittest discover -s tests/ikernel -p test_firmware_download.py
python3 -m unittest discover -s tests/ikernel -p test_prepare_resources.py
(cd tools/fwprep && ./with-apfs.sh test -run 'TestExtract(Path|Arguments|SelectedFile)' .)
```

下载测试用小型 IPSW 和本机 HTTP 服务验证 CLI 下载、Range 续传、HTTP 失败、已有归档复用及版本拒绝。资源准备测试用替代的提取进程验证两卷目录映射、WebKit 链接、缓存与注册表处理顺序、失败保留旧资源和替换范围。fwprep 测试验证卷内路径筛选、单文件提取和执行权限。以上宿主测试不访问设备或下载完整固件。

真实固件准备使用 `python3 scripts/prepare-resources.py --output build/resource-preparation`，输出独立于标准 `local/` 输入；完整流程与参数见[构建说明](build.md#苹果资源一键准备)。准备成功只证明苹果资源已生成，APK 编译、安装与设备功能按各自入口验收。
