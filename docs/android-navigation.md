# IPA 的 Android 任务与返回导航设计

目标是在单个 AndroidRuntime APK 内，让已安装 IPA 可以从桌面直接打开、在最近任务中独立切换，并按当前窗口处理系统返回。AndroidRuntime 首页负责安装、管理、选择应用和诊断。Runtime 保持共享。

## 当前实现

IpaTaskActivity 是每个安装实例的文档根页。首页和固定快捷方式共用 `androidruntime://application/<数据容器 UUID>`，每次进入从安装目录解析应用。面板交接时保留共享显示监听和 Guest 进程，旧任务保留文档根页。桌面和任务图标优先采用包中的独立图标 PNG，缺少可解码图标时使用名称首字。

## 系统返回与原生触控

[NativePanelActivity](../app/src/main/java/dev/iosruntime/ikernel/NativePanelActivity.java) 在默认优先级接收系统返回。输入法和系统弹窗优先处理返回。Android 14 及以上使用 OnBackAnimationCallback。[PanelBackSwipe](../app/src/main/java/dev/iosruntime/ikernel/PanelBackSwipe.java) 从五个触点中分配空闲触点。按目标显示区域归一化坐标，左侧取距左边的距离，右侧取距右边的距离，纵向跟随手指。起点位于 iOS 左缘。提交滑到当前距离和 60% 屏宽中的较大值，取消回到左缘，均以 12 毫秒间隔分四步后抬起。主面板左缘居中保留最多 48 dp × 200 dp 的直接触控区，由系统决定可用范围。Android 13、三键导航和只报告提交的系统从左侧发起约 240 毫秒的完整侧滑。

触控沿用 HostLink Panel、ikernel digitizer 与原生 backboardd。主副屏共用普通触控的坐标变换，开始时记录输入目标、应用和分屏状态。失去目标或面板暂停时取消。UIKit 负责命中测试、交互动画与是否退栈。应用未提供左缘返回手势时，页面可能保持原状。普通模态由用户直接下滑关闭，禁止下滑的模态使用应用自己的操作。根页保留在当前任务，使用 Android Home 离开。

RuntimeManager 启动普通 IPA 无需加载项目的导航动态库。CarPlay 按能力加载的桥和显式诊断探针独立管理。

## K70 验收与限制

在系统的 AndroidRuntime 权限管理中允许「桌面快捷方式」后，固定 RuntimeMulti、RuntimeServices 和高德地图。三者各有一个快捷方式和一个任务标识。高德地图使用包内 CgBI 图标。桌面冷启动进入地图，从最近任务切回 RuntimeMulti 后进程 15 和场景 main.13 保持，触控计数可更新。

面板在 Surface 销毁时解除显示绑定，让系统在暂停后仍可取得最后一帧。K70 能同时显示两张不同应用的预览。关闭登录页后立即切换时出现过一次黑色预览，再次打开任务能正常显示。划掉任务与 Guest 场景关闭的联动仍待实现。

K70 使用标准 Debug APK 和 UIKitProbe 1.1。通过 ADB 在屏幕两侧滑动，Android 分别回调 `edge=0` 与 `edge=1`，两次都从 Push 退回 Root。取消时触点在 48 毫秒内回到左缘，页面保留在 Push。左缘居中直通区只收到普通触控。Locked 覆盖 Push 时返回保持 Locked，点完成后仍是 Push。Present 下滑后回到 Push。

系统切换到经典导航键后，点按导航栏返回键收到 `interactive=false`，左缘侧滑耗时 241 毫秒。根页返回保留面板，Home 回到桌面。恢复全面屏手势后，TextProbe 的输入法优先收起。K70 开启了全屏手势二次确认，沉浸式显示时可能需要连续两次上滑才能回桌面。

## 目标用户行为

| 操作 | 预期结果 |
| --- | --- |
| 从桌面打开 A | 直接进入 A。冷启动期间显示 A 的名称和图标，自动准备运行环境。已有任务时恢复原页面 |
| 在 A 的详情页返回 | 由应用的原生左缘手势处理 |
| 键盘、菜单或模态窗口可见 | 系统优先收起输入法和弹窗。模态页遵守 UIKit 的交互关闭规则 |
| A 是根页 | 保留当前任务。通过 Home 离开，或通过最近任务切换 |
| 从最近任务切换 A、B | 独立标题、图标与画面，恢复各自场景。反复点击 A 的图标不会累积 A 的副本 |
| 上滑回桌面或切换应用 | 更新可见性。运行断言、音频与后台任务继续由 RuntimeBoard 判定 |
| 划掉 A 的任务卡片 | 关闭该任务绑定的场景。其他屏幕上的 A 和 B 保持运行 |
| 在管理页选择结束 A | 走 RuntimeManager 与 FrontBoard 的进程退出流程，清理 A 的所有任务和场景 |

返回手势与三键导航共用同一套决策。手势取消不得改变 Guest 页面、输入焦点或任务栈。返回不依赖当前界面上是否存在可见的返回按钮。

## Android 任务和场景

- 在现有 :app 内增加面向 IPA 的 Activity。共享面板的渲染、触控、输入法实现，与管理首页分开。通过 Android 文档任务机制为每个安装实例建立默认任务，用稳定的 Intent data 标识安装实例和窗口，不能只依靠 extras。优先恢复已有任务，避免重新启动根 Activity 时清空页面。
- 安装后提供「添加到桌面」，由用户确认固定快捷方式。首次点击直接启动目标 IPA。快捷方式与最近任务使用 IPA 的显示名和图标。升级保留安装实例标识，卸载时停用对应快捷方式并移除任务。旧入口不能误开重装后的新实例。
- 系统仍将所有 IPA 归入同一 Android 包、UID 和权限主体。默认桌面是否显示固定快捷方式由启动器和用户决定。应用抽屉中的独立安装包、独立系统权限页不在本方案范围内。
- RuntimeService 维护共享运行环境。Activity 根据可见性绑定和解绑 Display 呈现目标，失去焦点不等于不可见。仅建立多个 Activity 仍会共用当前前台画面，必须同步改造显示会话、输入路由和任务快照。切换时先解绑旧画面，等目标场景确认后再放行触控。不得把另一应用的最后一帧保存到任务卡片。
- RuntimeSceneHost 维护工作区、显示器、场景、进程代次与焦点。一个应用默认一个手机任务，显式新窗口才创建新场景。副屏和 CarPlay 使用各自会话，主屏返回不切换副屏。Android 重建 Activity 时重新查询绑定，Guest 进程已退出时按安装登记重新启动，不复用旧句柄。

## K70 验证方法

通过标准 APK 导入 UIKitProbe 导航样本，核对页面显示 `No Runtime injection`。打开 Push 后分别从 Android 左、右边缘返回。短滑回撤应留在 Push。打开 Present 后直接下滑关闭。在 Push 上打开 Locked，返回后再点完成，应仍在 Push。根页返回保留应用，Home 回桌面。

以 NativePanel 的 Back 回调和触控序列判断输入来源。仅收到普通触控时记录为 Guest 原生滑动。只有提交回调时记录为完整侧滑。三键模式需要看到系统导航栏并点按返回键，单独的 `adb shell input keyevent BACK` 只验证按键提交。
