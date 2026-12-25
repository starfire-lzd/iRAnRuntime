# 应用进程与服务管理

RuntimeManager 是 Guest PID 1，读取原始 `/System/Library/xpc/launchd.plist` 和 `/usr/local/share/runtime/providers.plist`，通过独立 [XPC 静态库](../xpc/README.md) 提供 Bootstrap。DNS 与 Trust 在独立 [RuntimeServices](../runtime-services/README.md) 中执行。

RuntimeManager 按应用目录中的标识、可执行文件和数据容器创建进程，并提供服务发现、
按需启动及进程退出回收。主工作区和其他登记应用共用应用环境构造。

目标应用的 `Info.plist` 在
`UIApplicationSceneManifest` / `UISceneConfigurations` 中声明以下任一角色时，
RuntimeManager 为该进程加入 CarPlay 触控和模板场景桥：

- `CPTemplateApplicationSceneSessionRoleApplication`
- `CPTemplateApplicationDashboardSceneSessionRoleApplication`
- `CPTemplateApplicationInstrumentClusterSceneSessionRoleApplication`

桥接库与已有 `DYLD_INSERT_LIBRARIES` 合并，同一路径只保留一次。未声明上述角色的应用保持原有注入配置。相关动态库由正式构建任务生成并随 APK 分发。

## 构建与探针

`./gradlew :app:buildRuntimeManager` 使用 iPhoneOS SDK 编译并签名程序。正式入口固定为 `/usr/local/bin/runtime-manager`。应用目录读取 `/private/var/tmp/runtime-users.json`，应用按 Bundle ID 激活。应用沿用 Info.plist 中的 BSServiceDomains。FrontBoard 系统服务域由 RuntimeSceneHost 独占，应用按需创建自己的托管工作区。

独立探针使用 `--probe-app BUNDLE [DYLIB_PATH]` 启动已登记应用，或使用 `--probe-exec PATH [ARG...]` 执行诊断程序。前者可指定仅注入目标应用的绝对路径动态库；后者继承环境并跳过 SceneHost 自动启动。两者均使用同一固件与补充声明，测试根目录须部署 RuntimeServices。

`--probe-app` 先异步完成应用目录的原生注册，再启动目标应用；等待期间继续处理 Bootstrap 请求。注册或启动失败返回 126，并沿统一退出路径回收服务。

### 应用目录同步

RuntimeSceneHost 在控制连接建立及安装、更新、卸载后发送 `RB_SYNC_CATALOG`（5238）。请求使用 `RB_HOST`，Bundle ID 指定本次变更应用，空 Bundle ID 同步完整目录。Android 先原子提交 `runtime-users.json` 和待注销标识列表 `runtime-removed.json`，PID 1 按请求读取，不轮询目录文件。

PID 1 保留未变应用的 PID，RuntimeBoard 中的代次、场景可见性和运行断言保持有效；仍存活的应用不能替换或删除。同步期间变更应用不能启动。原生注册由独立 `runtime-installer` 完成，PID 1 继续处理 Bootstrap 和生命周期消息，收割安装器后再发布目录并回复。客户端等待上限为 12 秒，安装器执行上限为 10 秒；注册失败不发布目录。安装器查询 LaunchServices 中对应标识的路径、版本及注销结果并记录日志。待注销列表由 Host 在收到成功回复后清除，Guest 保留文件供失败重试。

全量同步时，安装器向原生 LaunchServices 登记系统框架声明的扩展点。应用和所属 `PlugIns/*.appex` 在同一次安装操作中登记。扩展不占用首页的应用条目。原生 pkd 发现扩展后向 RuntimeBoard 请求启动，RuntimeServices 经 `RB_LAUNCH_EXTENSION`（5239）传递宿主 PID 和扩展标识，PID 1 核对请求来源和存活的宿主，按已登记应用目录解析扩展程序。扩展使用独立的 `Library/PlugIns/<标识>` 数据目录，随宿主退出回收。

正式启动由 Host 首次连接发送全量同步请求；独立 Bundle 探针保留自行启动安装器的入口。

## 系统网页扩展

RuntimeInstaller 将系统 ExtensionKit 目录的独立扩展登记到 LaunchServices。RuntimeBoard 加载 ExtensionFoundation 解码原生进程身份，按宿主和实例复用进程句柄。RuntimeManager 为每个新实例分配独立的 Bootstrap 端口，按 PID 返回主服务端点。WebContent、Networking 和 GPU 使用固件的 libXPCService 启动参数和 NSRunLoop。浏览器引擎的前台执行随宿主场景维持，后台工作使用限时扩展额度，挂起状态不增加执行额度。
