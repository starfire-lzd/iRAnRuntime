# TextInputService 文本输入子服务设计

目标是让普通 IPA 直接使用原生 UIKit 编辑文本，由 Android 输入法提供键盘、拼音组合和候选词。应用无需加载项目的输入动态库。TextInputService 放在 [RuntimeServices](../README.md) 内，优先复用固件 RemoteTextInput（RTI）的服务端能力。

## 键盘场景与服务归属

RuntimeSceneHost 在 FrontBoard 服务域注册键盘管理服务，由 UIKit 创建输入场景工作区并启动原生仲裁器。RuntimeManager 将 hosted 名称解析到同一服务端口。固件使用显式焦点模式，应用启用 RTI。RuntimeBoard 通过端点查询核对进程身份并管理键盘连接断言。

应用内的 UIKit 客户端创建编辑会话。[服务端](service.m) 在独立队列提交编辑，按进程代次和场景向 RuntimeSceneHost 查询 input-target。查询只读取状态，不激活应用。[面板](../../../app/src/main/cpp/kernel/hostlink/panel.cpp) 按屏缓存焦点并按会话转发操作。[Android 输入桥](../../../app/src/main/java/dev/iosruntime/ikernel/AndroidTextInputBridge.java) 对接系统输入法。Android 系统返回由 NativePanelActivity 经 HostLink 发送左缘右滑，根页使用 Android Home。

## 面板传输与编辑队列

服务订阅 `/private/var/tmp/hl-panel`，使用版本 2、`reserved0=3` 的 `PanelControl`。状态经生成的 `EditorState` 和 `PanelFocusInput` 发布，编辑经 `PanelTextOutput` 和 `EditorRange` 接收。面板以非零随机编号标识当前编辑目标，失焦时发布编号 0。即使 RTI UUID 不变，换屏、失焦或面板断开也会更换编号并丢弃待发编辑。旧编号的请求不能进入新队列。同一会话返回原屏时，仅在该屏没有更新的会话接管过焦点时恢复。密码属性随状态传递，已有正文不发送给 Android。文本密码框向普通 Android 输入法声明禁止建议标志，数字密码框保留数字键盘类型。两者均禁用个性化学习，掩码由 UIKit 绘制。当前输入的字符经过所选输入法，应用不调用厂商安全键盘。密码框的[组合输入](../../../docs/password-input.md)由 UIKit 管理标记区，服务通过 RTI 发送预编辑和确认操作。密码文档没有可供拼写检查使用的上文，提交前清除 RTI 的拼写标注。输入法仍可能显示候选词。

会话与编辑在独立串行队列处理，文档和属性通过原生 safe-access 接口取得副本。同一会话等待上次原生结果后提交下一条操作。文档更新刷新已有目标，不能抢占新会话焦点。每次编辑核对 RuntimeManager 的 PID、代次与可见性，再异步查询 RuntimeSceneHost 的 `input-target`，由实际场景决定主屏或副屏。

提交、中文预编辑、结束组合、删除、选区和返回键使用原生 RTI 操作。Android 的 UTF-16 删除长度转换为原生按组合字符计数的删除操作。连接恢复后重新验证并发送当前状态，断开时丢弃尚未提交的操作，已提交操作不重放。日志只记录会话、进程、显示器、操作类型与结果。

## 宿主验证

```sh
python3 -m unittest discover -s tests/ikernel -p test_runtime_text_input.py
```

用例覆盖连续编辑顺序、组合输入与确认、表情删除、返回键、密码正文隔离、选区替换顺序、跨屏往返、断连时的待发操作清理、重连后迟到的提交回调、服务实例替换后的旧编号拒绝，以及初始面板状态和画面跳过。UIKit 控件与 Android 输入法的实际往返仍按真机验收记录判断。

## K70 接入状态

[服务实现](service.m) 随 RuntimeServices 启停。RuntimeManager 为 `com.apple.remote-text-editing-legacy` 登记提供方，由固件 `RTIInputSystemService` 执行 check-in。服务代理接收连接、会话开始、文档变更和结束事件，日志仅记录标识和选区。系统初始偏好为 Assistant 提供会话语言，避免首次聚焦时反复查询空语言。系统管理偏好将 `Offline Dictation Status` 设为空字典，表示 Guest 未安装离线听写模型。AssistantServices 据此缓存空语言集合，避免每次布局都重新通知听写可用性。用户偏好保留。

[TextProbe](../../../tests/ikernel/uikit-text-input.m) 在 K70 无项目动态库环境下验证了两个输入框的会话建立、切换和结束。服务端提交 `Hello AndroidRuntime` 后，UITextField 的内容匹配，收到文本变更通知，控件与 RTI 的选区均为 {20, 0}。

标准 Debug APK 通过系统文件选择器安装 TextProbe 2.0。K70 主屏使用系统键盘输入英文、选择中文候选「你好」、退格至「你」，点击搜索后 UIKit 结束编辑并收起键盘。UITextView 输入「你好」再换行后选区为 {3, 0}。

### 普通框编辑与会话恢复

K70 通过首页导入 TextProbe。First 选中 `a😀b` 的 1…3，键盘展示候选期间正文保持不变，选择「好」后只有一次 RTI 提交，正文为 `a好b`，选区 2…2。删除前清除 RTI 的旧拼写标注，避免在删除后没有上文时用空值重建标注。Second 英文退格至空后，原会话可再次输入。

在 Password 2 组合期间结束 RuntimeServices，服务由 PID 3、代次 1 重建为 PID 15、代次 11，TextProbe 保持 PID 14、代次 10。切换到 Second 后新会话仅提交一次数字，原框掩码数不变。单独切换到 UIKitProbe 再返回，原会话结束，新会话通过相同应用代次的场景校验。

小米 15 验证 RuntimeServices 重建后由[场景宿主](../../runtime-scene-host/README.md#键盘场景与输入目标)通知 UIKit 重新建立会话。TextProbe 的进程和代次保持不变，First 从 1 继续输入到 12，密码框掩码从一个增至两个，结束编辑后重建未唤起键盘。切换应用再返回时，键盘与原内容一起恢复。独立冷启动再测，Second 从 3 继续输入到 34。

### 已知限制

- K70 上 TextProbe 的原生 WKWebView 能显示本地 HTML 的单行框、多行框和富文本区。点击单行框后，网页脚本通过 WKScriptMessageHandler 返回目标为 web-input 的 pointerdown 和 focusin 事件。

## 网页输入与在线加载

K70 已验证网页单行框英文按键和中文候选上屏，DOM 返回 input 与选区事件。WebCore.framework 的 bundle 元数据随 APK 提供，供编辑命令的本地化查询使用。

HTTPS 页面使用 TextProbe 的 TEXT_PROBE_WEB_URL 环境变量验证。K70 加载 https://example.com/ 后显示页面，JavaScript 读取的标题为 Example Domain。

## 固件依据与待验证项

本地固件为 iPhone OS 27.2.1（24B156）。下表记录 dyld 共享缓存中的类和方法，实际调用顺序、参数类型和服务归属由无注入客户端验证。

| 位置 | 已确认的接口 | 需要验证的行为 |
| --- | --- | --- |
| UIKitCore | `UIKBRTIPartner` 的 `_createRTIClient`、`beginInputSessionWithIdentifier:`、`performTextOperations:resultHandler:` | 普通控件取得焦点后，哪些场景和键盘条件会触发 RTI 连接 |
| RemoteTextInput | `RTIInputSystemClient`、`RTIInputSystemService`、`initWithMachName:`、`inputSessionDidBegin:options:` | 服务端能否在 RuntimeServices 的进程身份和队列环境中接收会话 |
| RemoteTextInput | `RTIInputSystemServiceSession`、`modifyAndFlushTextOperations:resultHandler:`、`RTITextOperations` | 指定会话的编辑操作能否到达控件并返回真实文档状态 |
| RemoteTextInput | `RTIDocumentTraits`、`RTIDocumentState`、`selectedTextRange`、`markedTextRange` | 各类控件可提供的输入属性、上下文范围、选区和预编辑状态 |

固件 `/System/Library/xpc/launchd.plist` 中，`com.apple.InputUI` 声明了 `com.apple.inputservice.keyboardui`、`com.apple.inputservice.input-ui-host` 等名称，带有 `_ExperimentalNonLaunching`。键盘仲裁端点 `com.apple.UIKit.KeyboardManagement.hosted` 的归属受 `UIKit/kbarbiter_in_inputui` 等条件影响。`com.apple.TextInput.kbd` 另行声明 `com.apple.TextInput` 等服务。当前裁剪目录未提供 `/Applications/InputUI.app/InputUI` 和 `/System/Library/TextInput/kbd`。

实施前分别追踪键盘窗口托管、焦点仲裁和文本编辑。记录实际 lookup、端点交接、会话开始和首次编辑回调。只为确认需要的名称配置提供方，保留固件激活条件。若依赖非拉起式查询，先明确由谁在查询前建立监听。若会话未建立，按首个缺失的场景事件、端点或服务依赖继续定位。

## 目标架构

```text
普通 IPA · UIKit 控件与第一响应者
    │  原生 UIKBRTIPartner / RTIInputSystemClient
    │  会话、文档状态 ↓       ↑ 编辑操作
    │  原生 Mach / XPC
RuntimeServices · TextInputService ← RuntimeSceneHost 的场景焦点
    │  原生 RTI 服务端、会话选择、编辑语义转换
    │  HostLink · hl-panel 双向 UDS
Android 面板 · EditorInfo / InputConnection
    │
Android 输入法 · 键盘、组合输入、候选词
```

- RuntimeManager 负责声明、服务发现和宿主监督。业务消息直接到 RTI 端点。若原生服务端自行创建监听器，同一名称只由它执行 check-in。
- RuntimeSceneHost 提供显示、场景和应用进程代次的对应关系，决定哪个场景有输入资格。UIKit 决定该场景内的第一响应者，保留应用自定义输入视图。普通文本框只显示 Android 键盘，验证键盘遮挡区域和焦点控件可见性。
- TextInputService 在独立队列维护 RTI 会话与编辑顺序。以 UIKit 回传的文档状态为准。服务随宿主启停，按现有服务表接入，复用 Guest IPC。新增源码和固件依赖纳入 RuntimeServices 的构建任务。
- Android 复用 [HostLink](../../../docs/hostlink.md) 和面板输入连接。面板管理 IME 显隐及窗口尺寸变化，输入法请求从当前编辑上下文读取，主线程不等待 Guest 往返。

## 会话与输入路由

1. 原生会话开始时，关联 RTI 会话标识、进程代次、Scene 和 Display。焦点事件与会话建立先后均可，二者匹配后才向 Android 发布当前编辑目标。同一进程的两个场景分别登记。
2. 每个显示保留自己的焦点。一个 Android 输入连接只绑定一个当前编辑目标。切换控件时，即使键盘保持显示，也要更新会话和 EditorInfo，必要时调用 `restartInput`。只在用户切换编辑目标时转移输入，后台会话上报状态不能抢占焦点。
3. 输入操作携带会话标识，按会话顺序处理。旧 InputConnection 的延迟提交和旧会话的结束通知只作用于原目标。切换时不得把未提交拼音送入新控件。
4. 失焦、场景移除、应用退出或服务中断时释放对应会话、上下文和未完成操作。面板重连后重新同步焦点、属性和文档状态。服务宿主恢复后重新建立原生会话，旧编辑命令不重放。

在现有 [面板协议](../../../scripts/hostlink-panel.json) 和 [输入协议](../../../scripts/hostlink-input.json) 中按方向扩展消息，由统一生成器生成编解码。状态消息表达会话开始、更新和结束，操作消息区分提交、预编辑、删除、选区和编辑器动作。每个会话串行等待原生结果。HostLink 负责传输，ikernel 无需通过全局客户端指针选择编辑目标。

## 编辑语义

| Android 输入 | Guest 目标行为 |
| --- | --- |
| `EditorInfo` | 按原生输入属性配置单行、多行、数字、密码和返回键动作。密码框不向 IME 提供已有正文 |
| `setComposingRegion` | 输入法标记已有文本时只更新本地范围，取消标记不改写正文，首次替换时再向 RTI 提交选区 |
| `setComposingText` | 在同一预编辑范围更新中间文本，验证 RTI 的 intermediate text 与 UIKit marked text 对应关系 |
| `commitText`、`finishComposingText` | 提交时替换选区或当前组合范围。结束组合只确认已有内容，避免候选词重复插入 |
| `deleteSurroundingText` | 分别处理光标前后范围。空文本提交与删除使用不同操作 |
| `setSelection`、光标前后查询 | 以原生文档范围为基准转换局部上下文偏移，区分 UTF-16 单元和码点，回传实际选区 |
| `performEditorAction` | 搜索、发送、下一项交给原生控件处理，多行换行保留文本语义 |

应用主动改写文本、移动光标或拒绝编辑后，使用新的原生状态刷新 IME。优先验证选区替换、中文候选和包含表情的删除。RTI 操作的具体构造以原生控件实测为准。

## 实施顺序与验收

| 阶段 | 验收条件 |
| --- | --- |
| 1. 无注入会话 | 用未加载项目动态库的普通 UIKit 样本点击 UITextField，记录实际服务名、场景、会话开始和失焦结束。区分键盘 UI 连接与编辑会话 |
| 2. 原生编辑往返 | 从 RuntimeServices 向指定会话提交一次 `Hello AndroidRuntime`。核对控件实际内容、原生编辑通知和返回选区。切换输入框后旧会话不能改写新控件。通过后再接入 Android IME |
| 3. Android 输入法 | 在 K70 上验证 UITextField、UITextView、密码框及 WKWebView 输入框。覆盖中文预编辑与选词、英文、表情、删除、选区替换、搜索与换行。键盘只显示一份，收起后触控坐标正确 |
| 4. 多场景与恢复 | 两个应用交替输入，同一应用双屏切换焦点。覆盖副屏移除、面板重连、宿主重启。无串写、重复提交和后台误收返回，PID 1 与其他应用保持运行 |
| 5. 正式迁移 | Debug 和 Release 通过标准构建，检查链接输入、APK 资源和应用启动环境。标准 APK 导入普通 IPA 后重复输入测试，核对已加载镜像及 UIKit 方法归属，确认无文本输入注入、空 inputView 替换和键盘栏 Hook |

文本桥退出后，同步清理旧焦点路由、无会话文本消息和对应构建项，保留同通道的触控、显示和其他设备订阅。普通 IPA 的加载镜像按应用启动依赖验收；CarPlay 场景桥按声明的能力单独验证。

K70 密码框使用普通系统键盘，连续输入两个测试字符显示两个掩码，逐次退格至空，再次输入后选区为 {1, 0}。系统返回收起键盘，点原控件可重新唤起。切换到 Second 后建立新 RTI 会话，选择「你好」只更新 Second。
