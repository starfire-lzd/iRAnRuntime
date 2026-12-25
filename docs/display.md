# 显示设备与多屏场景

## 场景所有权

手机工作区由 RuntimeSceneHost 协调，外接工作区由实际提供端发布场景定义和连接端点。客户端连接所需服务，服务提供方声明自己拥有的域。物理显示、虚拟显示和外部接收端共用设备模型，仪表屏等可选角色按实际协商结果创建。

当前独立 RuntimeDisplay 的主屏查询职责见[客体组件](guest.md)。原生 BackBoard 显示路径与本地虚拟屏测试见[车载专项说明](carplay-runtime.md)。

## P2 设计

由 Host 发布显示器接入、参数变化和断开事件。[RuntimeSceneHost](../guest/runtime-scene-host/main.m) 协调显示器、工作区、场景和进程之间的关系。

- 显示设备记录包含显示标识、像素尺寸、逻辑尺寸、缩放、方向、安全区域和输入能力。各屏分别管理图层输出和输入焦点。
- 以工作区标识和场景标识定位窗口，PID 关联所属进程。保留按进程查找全部场景的能力，避免同一进程的第二个窗口覆盖第一个窗口。
- 工作区创建方提供场景定义和服务端点。普通应用以客户端身份连接。系统主屏与外接工作区分别维护自己的场景，按设备实际支持的角色创建辅助场景。
- 显示断开时释放该屏的输入路由、图层和场景。其他屏仍在使用的进程及窗口继续运行。

验收条件见[实施路线图](runtime-roadmap.md)。

## Android 显示连接

DisplayLink 对接 `app/src/main/cpp/display/display.c`，由显示模块独占抽象 UDS `@androidruntime-display`。GPU 侧的 display-relay 通过 SOCK_SEQPACKET 传递 AHardwareBuffer 句柄与同步栅栏。显示模块将缓冲区提交给 SurfaceControl，沿用原有释放回调和帧时序。HostLink 的电源与刷新率事件由面板转交给显示模块，不承载正式界面的像素数据。

暂时离开面板时分离 Surface，保留当前会话。工作区退出时停止接入、唤醒阻塞读取、回收本次会话的缓冲区及性能提示会话。再次启动时重新监听。

## 手机任务切换与场景输出

每个 IPA 文档任务单独创建面板，主屏由 BackBoard 合成。切换目标应用时，DisplayLink 隐藏旧缓冲区，继续遵守原有释放栅栏。场景宿主在同一笔无动画事务中隐藏旧图层并显示目标图层。手机启动请求收到目标 PID、代次、内容上下文匹配的渲染确认后才完成，Android 同时要求前台快照。返回已处于前台的静态场景时，先挂接 Surface 再重新提交场景。

面板暂停后保留最后一次有效几何。交接时，支持独立释放回调的设备在旧窗口上用单独的 SurfaceControl 持有当前可见缓冲区，沿用原裁剪和 acquire fence。旧 Surface 销毁或 Activity 销毁时解除引用。主屏、副屏和任务预览共用一条帧回执，所有读者释放后合并栅栏归还。预览不会跟随新任务更新。

### 独立场景输出的验证边界

K70 上的 BackBoard 会话中，UIKitProbe 与 TextProbe 有各自的窗口 CAContext。以 1170×2532 BGRA IOSurface 为目标，分别用父上下文与应用图层、子上下文与应用图层、父上下文与根图层调用 CARenderServerRenderLayerWithTransform，均返回失败。CARenderServerRenderDisplay 对 LCD 返回成功，但两个应用前台时采样均为不透明黑色，屏幕上的实际页面有白底、文字和控件。当前未取得独立的原生场景像素输出。正式呈现沿用共享合成帧，保留已有 GPU 零拷贝通道。

[RuntimeRender 虚拟显示探针](../guest/runtime-render/README.md)能枚举显示 ID 3，远端上下文的 displayId 为 0，帧计数为 0，两种测试色的有效像素均为 0/76800。当前 IOMobileFramebufferShim 的 SwapEnd 向 GPU 提交合成帧，DisplayLink 的 IDFR 只携带缓冲区标识、序号与标志。独立输出验收需要两路可区分的原生帧，分别记录来源、提交序号与释放回执，延迟一路释放时另一路仍应持续更新。

## 手机与虚拟副屏

首页通过 RuntimeControl 发送副屏应用标识和尺寸。RuntimeSceneHost 为副屏分配独立的显示标识、工作区和场景，按 PID 与进程代次关联可见性。同一应用调整副屏尺寸时，更新现有场景的窗口尺寸和图层边界，保留场景标识和输入状态。关闭副屏只移除对应的场景和可见性引用。

两屏共享一张 Guest 合成缓冲区。主、副图层各缩放一半，分别置于左右半区并垂直居中。Android 将左右裁剪区分别提交给主屏和虚拟屏的 Surface，合并两路释放栅栏后归还缓冲区。触控按目标屏映射回合成区域。两路共享源帧分辨率和回收时机。
