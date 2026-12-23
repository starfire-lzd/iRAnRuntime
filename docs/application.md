# IPA 安装与应用目录

## Android 文件入口

首页安装按钮通过系统文件选择器（ACTION_OPEN_DOCUMENT）选择 IPA。文件管理器通过 ACTION_VIEW 将所选文件交给 AndroidRuntime。两条路径都由 ContentResolver 读取获准访问的 content:// URI，交给同一安装流程。文件提供方未列出可选应用时，用户仍可从首页选择文件。

安装前展示应用名称、版本和已有版本。确认后在应用私有目录准备新程序。解析或安装失败时保留原有应用及数据，向用户显示失败原因。安装完成后刷新首页和原生查询结果。分别验证从首页选取文件和从文件管理器直接打开文件。

## P0 设计

现有 [IPA 工具](../tools/ikernel/ipa.py) 负责解包和容器创建，[启动器生成脚本](../scripts/generate-amap-launcher.py) 汇总附加应用信息，[RuntimeInstaller](../guest/runtime-manager/register-applications.m) 向原生 LaunchServices 注册。先统一这三处使用的应用记录。

1. 由 RuntimeInstaller 协调安装、升级和卸载。复用现有 IPA 解析和容器逻辑，为 Android 端导入 IPA 与预装应用提供相同的登记入口。
2. 以 Bundle ID（应用标识）索引持久化应用目录。记录版本、显示名、安装路径、可执行文件、数据容器、图标、能力声明、URL 协议、场景声明及扩展。无开发者能力声明的普通应用也进入目录。
3. 分开管理程序目录和用户数据目录。冷启动复用数据容器，升级替换程序并保留数据。卸载时同步移除安装记录和原生查询记录，按卸载操作处理用户数据。
4. 自研目录保存安装事实，原生 lsd 维护 LaunchServices 查询结果。安装变更后同步原生注册、应用变更通知和图标刷新。应用是否可见由原生桌面依据能力和设备状态判断。
5. 暂时保留原生 installd 和 containermanagerd（容器服务）。先接管安装和容器的实际管理工作，记录仍由原生服务处理的客户端请求，待 P5 验证后再精简进程。

验收条件见[实施路线图](runtime-roadmap.md)。
