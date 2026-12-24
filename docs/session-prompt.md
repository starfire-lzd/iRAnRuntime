# 历史交接：AndroidRuntime 新会话任务书

请接手 AndroidRuntime，按仓库现有规范直接开展工程整改。首个交付目标是完成 **P0 之前的工程基础治理**，让用户通过标准 Gradle 构建和安装一份 APK，从 Android 桌面进入统一首页，分别启动高德地图和无线 CarPlay。完成治理验收后，继续按路线图推进 P0。

## 先确认工作区和事实

项目根目录为 `/Users/lizhengda/Documents/ChatGPT/AndroidRuntime/`。请在这个仓库操作。先阅读 [AGENTS.md](../AGENTS.md)、[README.md](../README.md)、[系统架构](architecture.md) 和 [实施路线图](runtime-roadmap.md)。按改动阅读[构建](build.md)、[依赖](dependencies.md)、[首页](android-app.md)、[服务目录](services.md)、[运行流程](runtime.md)、[测试说明](testing.md)及相关组件 README。

按当前工作树确认已完成的工作。这里有其他会话留下的未提交修改和未跟踪文件。保留现有成果、私有固件、IPA、设备数据和本机配置。若另一会话仍在修改同一文件或占用测试机，先推进互不冲突的部分。不要清空工作树、删除应用数据、擅自提交或推送。

先给我简短说明实际缺口和准备从哪里动手，然后直接改代码、构建和验证。已有能力复用即可。遇到局部阻塞时继续推进独立工作，涉及不可逆操作或关键方向选择再询问。

## 第一阶段：工程基础治理

沿着“Gradle 构建 → APK 资源 → Android 桌面入口 → 运行服务 → Guest 服务注册 → 应用或车载工作区 → 返回与停止”追踪一次真实调用链。优先交付一条可运行的完整路径。

1. **统一构建。** 以 Gradle Wrapper 的 `:app` 为正式入口。核对内核、GPU、Guest 服务、固件与资源打包的任务依赖、输入输出和安装位置。构建不应读取手机文件或依赖先前执行过的测试脚本。检查 GPU 源码路径和固件根目录是否一致，缺失项要明确指出来源和准备方式。
2. **正式首页。** 对照 `app/src/main/AndroidManifest.xml`、`app/src/debug/AndroidManifest.xml` 和合并清单。交接时已有 Debug 测试首页 RuntimeHomeActivity、NativePanelActivity、AmapRuntimeService 和 RuntimeAssets。核实最新实现后，将正式功能及必要的服务、权限和资源纳入主源集。Debug 和 Release 均保留唯一正常桌面入口。首页展示环境状态、高德、无线 CarPlay、返回当前会话和停止操作。返回首页保留会话，停止后允许切换。诊断工具留在 Debug。
3. **统一启动。** 复用现有 RuntimeManager、RuntimeBoard、RuntimeSceneHost。由正式代码负责资源准备、硬件桥、服务依赖、启动顺序、失败清理和退出。首页和自动化调用同一运行接口。工作区差异由启动目标、显示需求及实际设备能力表达。
4. **收敛脚本。** 核对 `scripts/package-runtime-assets.py`、`scripts/generate-amap-launcher.py`、`scripts/run-*.sh` 和 `guest/runtime-render/test-backboard.sh`。区分构建期资源生成、设备运行逻辑与专项诊断。将只有脚本才具备的正式职责迁回产品代码，保留有明确用途的构建工具和独立探针。同步更新脚本索引及服务依赖说明。
5. **验收。** 在已声明的本地输入下运行 `./gradlew :app:assembleDebug`、`./gradlew :app:assembleRelease`，核对两个变体的入口与打包内容。使用 `./gradlew :app:installDebug` 在目标设备安装。优先使用已连接的 K70，先确认设备身份。通过桌面图标验证首次打开、资源准备、高德主屏、返回、恢复、停止、切换到无线工作区和再次启动。正常操作不依赖 ADB 补文件、手动启动宿主进程或测试脚本。无法在干净环境验证时单独标明，保留现有用户数据。

治理阶段可以使用已有预装样本。正式首页能启动无线工作区与 MacPlay 实际显示可交互的车载地图是两项独立结果。不要让无线专项问题阻塞普通 APK 的工程治理。

## 后续顺序

- **P0 应用安装与目录。** 按[应用管理设计](application.md)，支持首页选择 IPA 和 Android 文件管理器直接打开 IPA。两条路径共用设备内安装流程，支持 content URI、应用登记、动态列表、升级保留数据和卸载。解除用户 IPA 与 APK 构建的绑定。保留原生 lsd 的查询能力。
- **P1 进程与生命周期。** 按应用标识管理多个进程，消除固定附加应用槽位，完善断言、端点、状态订阅、退出和重启。
- **P1.1 统一 Guest 启动与系统服务。** 按[专项设计](runtime-manager.md)先取消启动器生成，统一 RuntimeManager，底层不区分手机和 CarPlay。采用三个模块、两个核心进程。RuntimeManager 担任 PID 1，全部可合并的自研服务进入独立 RuntimeServices 进程。两端链接独立 XPC 静态库，保留苹果原生 XPC 和独立服务接口。
- **P2 多屏与场景。** 按[显示设计](display.md)管理工作区、场景和输入焦点。先用普通应用和虚拟屏独立验证双屏交互。
- **P3 无线 CarPlay 真机联调。** 从 APK 首页启动，在原版 MacPlay 接收端点击高德，验证地图交互、返回、切换和重连。保留已有配对与网络配置。历史探针结果不能代替当前 APK 的接收端验收。
- **P4 桌面体验。** 完善壁纸、布局、图标、状态栏、仪表盘和音频。
- **P5 系统精简与性能优化。** 根据实际调用关系迁移服务职责，在同设备上比较资源占用和稳定性。

## 技术边界与交付

Android Host 提供真实硬件能力。目标应用内优先使用原生 iOS 依赖库。已有自研服务继续完善，禁止改用 iOS 原生服务替代或兜底。保留苹果原生 XPC 通信。仅对尚无自研实现的新增服务，简单服务优先自研，复杂跨进程服务优先复用原生实现。不为高德、CarPlay 或 MacPlay 添加专用系统补丁，不修改接收端。需要操作电脑界面时默认使用 Codex 原生 Computer Use，只有我明确指定时才使用 Orca。

按实际改动补充针对性回归测试。文档统一用中文。交付时说明改动文件、验证设备、构建与安装结果、用户可见行为、未通过的验收项及下一步。编译成功、进程拉起、主屏渲染、外接屏显示、触控可用分别报告。
