# 密码输入与原生编辑职责

Android 系统输入法负责组合输入，IPA 内的 UIKit 负责正文、选区、删除和掩码。Runtime 只适配协议、校验焦点和管理会话，不维护第二份编辑状态。

## 编辑行为

[AndroidTextInputBridge](../app/src/main/java/dev/iosruntime/ikernel/AndroidTextInputBridge.java) 将密码框的 `setComposingText` 作为整段预编辑发送，Android 的 `BaseInputConnection` 只保留当前组合，不缓存已提交密码。[TextInputService](../guest/runtime-services/text-input/service.m) 通过 `RTIStyledIntermediateText` 将组合交给 UIKit。控件内部维护标记范围，即使 RTI 文档快照不提供这个范围也无需推算位置。

非空 `commitText` 通过 `insertText:` 确认密码内容。空组合取消标记内容。输入法仅调用 `finishComposingText` 时，桥接层从系统组合区取出待确认内容，提交一次并清空组合。再次结束组合不发送编辑。回车先结束组合再执行动作。

组合期间暂缓向输入法回报 UIKit 选区，避免候选被提前结束。连接关闭或切换会话时丢弃 Android 未确认组合。

服务按屏记录最近通过场景校验的会话顺序。首次校验未通过时，后续文档或属性更新可重新申请焦点。已被替换的会话无法通过迟到的更新抢回焦点。

## 输入属性与选区

文本密码框向输入法提供 `TYPE_CLASS_TEXT | TYPE_TEXT_FLAG_NO_SUGGESTIONS`。数字和小数键盘沿用原生类型。密码框均设置 `IME_FLAG_NO_PERSONALIZED_LEARNING`。输入桥原样提交输入法确认的内容，保留用户输入的空格。

Android 允许从右向左选择。发送给 RTI 的区间按起止位置升序排列，Android 本地普通文本仍保留选择方向。

## 固件中的原生行为

| 入口 | 当前固件静态分析结果 |
| --- | --- |
| `_UIKeyboardStateManager documentStateFromInputDelegate:` | 安全文本走 `documentStateOfSecureTextDocument:`。构造的文档中 `markedText` 为空，标记区内选区为 `{NSNotFound, 0}`，不能据此恢复组合区间 |
| `candidateSelectionPredictionForTraits` | 安全文本关闭候选选择预测。Android 输入法仍可能发送预编辑事件 |
| `UIKeyboardInputManagerMux setSystemInputManagerFromTextInputTraits:autofillMode:implProxy:` | 设备口令和满足键盘类型、自动填充条件的部分安全输入走 `TIKeyboardInputManagerStub`。普通文本密码框的实际分支待验证 |
| `TIKeyboardInputManagerStub handleKeyboardInput:keyboardState:completionHandler:` | 字符串输入设置 `insertionText`，退格设置一次删除。输入事件与 Android 的整段预编辑更新语义不同 |
| `UIKBRTIPartner` | 将键盘输出交给代理执行 `performKeyboardOutput:userInfo:`。原生执行端区分直接插入和结束标记文本 |

## 编辑链路

```text
Android 系统输入法 → InputConnection（处理组合与确认）
    → HostLink 面板通道（按显示器和会话路由）
    → TextInputService（校验目标，映射 RTI 编辑操作）
    → RTITextOperations（styledIntermediateText / keyboardOutput）
    → 原生 RTI / XPC → IPA 内 UIKBRTIPartner → UIKit 编辑控件
```

## K70 实测（2026-12-24）

标准 Debug APK、TextProbe 2.0、系统默认搜狗输入法。英文连续确认两组双字符候选，选区从 1 依次移至 4，显示四个掩码。每组只有一次 RTI 提交。相同键序在普通框中选择第四个候选，得到三个字符。掩码数量对应候选的实际长度。

首次退格从 4 回到 3。继续组合两个字符再逐个取消，选区依次为 4、5、4、3，之前确认的三个字符保留。随后连续三次退格，选区依次为 2、1、0。

重新聚焦空框后快速输入四个数字，首次退格剩三个。双击选中三个字符后输入一个数字，选区为 1…1。再输入三个数字，拖动光标到第二个字符后插入一个数字，显示五个掩码，选区为 3…3。

密码框与 Second 单次点按切换后各自建立 RTI 会话。密码框正在组合时切到 Second，原控件保留已显示的掩码，Second 初始选区为 0…0，选择中文候选「你好」后选区为 2…2。

## iOS 原生重聚焦对照

iOS 27.2 模拟器（24B8117）在同一界面分别创建普通和安全 UITextField。连续调用两次 `insertText:`，失焦再聚焦，两个控件都保留长度 2，选区为 {2, 0}。再次插入一个字符，普通框长度变为 3，只发一次通知。安全框先变为 0 再变为 1，发出两次通知。K70 的安全输入与此一致。保留 UIKit 的重新编辑行为，按单次 RTI 插入核对重复提交。

## iOS 原生标记区对照

同版模拟器的安全输入框接受 `setMarkedText:selectedRange:`。标记范围从 {0, 1} 更新为 {0, 2}，画面显示两个掩码。解除标记保留两个字符，传入空标记可取消当前组合。另一次在单字符标记上插入一个字符，结果长度为 1，标记消失。

首次聚焦空密码框后输入四个字符，分别对照直接插入、两次标记并解除标记、两次标记并用 `insertText:` 确认。三组在首个 `deleteBackward` 后都从四个字符减为三个，选区从 {4, 0} 移到 {3, 0}，各产生一次通知。

### 首次确认带样式标记

在两个独立的原生安全框中分别使用 `setAttributedMarkedText:selectedRange:` 和 `setMarkedText:selectedRange:`，每轮连续更新两个字符，再用一次 `insertText:` 确认。带样式标记的首轮通知长度和选区位置均为 2→0→2，第二轮确认保持 4。普通标记两轮分别保持 2、4。K70 的 RTI 带样式标记与模拟器一致，首轮只有一次提交。

24B156 的 `UIFieldEditor` 在普通标记起始时调用 `_clearOnEditIfNeeded`。带样式标记直接交给文本控制器，首次插入时才执行清空判断。与重新聚焦已有内容时的替换行为分开验收。

### 即时校验

TextProbe 的 Password 在每次正文变更通知中按非空规则更新校验结果。首次聚焦空框，连续组合两个测试字符，确认一次，全程不删除、不切换焦点。对齐同一会话的 RTI 操作与 `TextProbe validation`。若长度为 2→0→2，校验应依次通过、失败、恢复，最终保留两个掩码，选区为 2…2。再追加一轮检查最终长度 4。若最终仍无效，核对最后一条变更通知和当时的焦点。

K70 单框实测首轮只提交一次，正文长度 2→0→2，校验 PASS→FAIL→PASS，最终选区 2…2。第二轮追加至 4，空值与恢复次数各保持 1。

另做主动退格至空再输入的对照。两种操作都能增加空值和恢复计数，只有结合通知顺序与单次确认记录才能区分。样本不改变焦点或改写正文。

## 已知限制

- 单框非空校验可以恢复。若应用遇到空值即主动失焦或提交表单，仍需单独验证。双框同时存在时，K70 曾在第一框确认后观察到第二框同步变更，第一框选区经过 0，但正文通知未出现空值。该行为尚缺原生双框对照。
- K70 英文键盘在组合期间仍展示候选。真机需覆盖连续快速输入时上一次提交的选区回调与下一轮组合交错的情况。
- 首次校验失败后的恢复依赖后续 RTI 通知。实际键盘管理器选择和拼写标注行为仍需对照。密码编辑继续清除无上下文的 RTI 拼写标注。

## 验收

按 [输入测试说明](testing.md) 安装标准 APK 并导入 TextProbe。仅使用测试字符，保持普通 Android 输入法，禁止记录密码正文。对照 UIKit 编辑通知、选区和掩码数量，确认连续输入、组合确认与取消、移动光标、选区替换、退格至空和重新输入在同一编辑会话内无重复提交或误删。首次带样式确认和重新聚焦后的清空按上述原生对照判读。切换控件、面板重连和会话结束后，旧组合不得写入新目标。回归普通输入框中文选词和多行换行。
