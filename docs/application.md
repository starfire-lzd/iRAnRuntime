# IPA 安装与应用目录

## Android 文件入口

首页安装按钮通过系统文件选择器（ACTION_OPEN_DOCUMENT）选择 IPA。文件管理器通过 ACTION_VIEW 将所选文件交给 AndroidRuntime。两条路径都由 ContentResolver 读取获准访问的 content:// URI，交给同一安装流程。文件提供方未列出可选应用时，用户仍可从首页选择文件。

安装前展示应用名称、版本和已有版本。确认后在应用私有目录准备新程序。解析或安装失败时保留原有应用及数据，向用户显示失败原因。安装完成后刷新首页和原生查询结果。分别验证从首页选取文件和从文件管理器直接打开文件。

## 设备内安装与启动

首页将所选 IPA 复制到应用缓存。Host 进程内的 IpaArchive 读取 Info.plist 和主程序架构，拒绝加密、模拟器及仅含 arm64e 的主程序。确认后，AppManager 在新的 UUID 程序目录解包，生成容器元数据，再替换目录记录。升级沿用数据容器，成功后回收旧程序。卸载同时删除程序与数据。

| 位置 | 内容 |
| --- | --- |
| Guest 的 `/private/var/tmp/runtime-users.json` | 用户应用标识、名称、版本、可执行文件、程序和数据路径 |
| Guest 的 `/private/var/tmp/runtime-removed.json` | 待同步的原生目录变更。空数组表示只登记安装或更新，非空时先撤销列出的标识。Host 收到成功响应后删除，失败时重连或下次启动重试 |

RuntimeManager 读取 `/private/var/tmp/runtime-users.json`，通过 Bundle ID 查找可执行路径及数据容器。RuntimeInstaller 以 mobile 身份读取同一目录，通过 LaunchServices 更新原生记录。无开发者能力声明的应用也参与登记。

APK 不携带用户应用或预装目录。

## 已知限制

升级和卸载前需要结束目标应用，包括已挂起或在副屏运行的实例。其他应用可继续运行。原生桌面依据应用能力筛选可见应用。文件管理器的打开方式取决于提供方传递的 MIME 类型。

## 安装授权

安装器从主应用 Info.plist 读取定位、蓝牙和运动用途声明。确认页列出缺少的 Android 权限。安装或升级成功并返回首页后，统一申请前台位置（大致和精确）、蓝牙连接和身体活动（NSMotionUsageDescription）。系统按权限组显示选择，已授予的权限直接复用。取消安装、安装失败、没有对应声明时不申请。

授权归 AndroidRuntime，多个 Guest 应用共享宿主授权。用户选择大致位置时，定位桥按实际精度提供数据。拒绝定位后应用仍可安装，定位桥返回拒绝状态。可在 Android 的应用权限设置中调整。后台定位、相机、麦克风等尚未接入的能力不在此流程申请。局域网访问声明不等同于 Wi-Fi 设备扫描，车载工作区在启用时申请其专用权限。

## 应用目录职责

[AppManager](../app/src/main/java/dev/iosruntime/ikernel/AppManager.java) 串行处理安装与卸载。[应用目录读取器](../guest/runtime-manager/catalog.m) 与 [RuntimeInstaller](../guest/runtime-manager/register-applications.m) 共用已提交的安装记录。

1. Android Host 负责安装、升级、卸载和容器管理，Guest 的 RuntimeInstaller 负责原生注册。离线变更在下次连接时同步。在线提交按 Bundle ID 发送 RuntimeControl 的 CONTROL_CATALOG 请求。RuntimeSceneHost 通过 RB_SYNC_CATALOG 通知 PID 1。PID 1 保留未变进程，等待 RuntimeInstaller 校验 LaunchServices 查询结果，再发布目录并按请求 ID 应答。Host 收到成功结果后回收旧目录，失败时恢复原记录并请求全量同步。指定首个应用时先按标识同步该应用，再以空标识核对完整目录。空工作区启动和断线重连直接核对完整目录。RuntimeInstaller 用 LaunchServices 查询标识、程序路径和版本，仅为缺失或变化的应用提交注册，最后核对原生记录与注销结果。
2. 以 Bundle ID（应用标识）索引持久化应用目录。记录版本、显示名、安装路径、可执行文件、数据容器、图标、能力声明、URL 协议、场景声明及扩展。无开发者能力声明的普通应用也进入目录。
3. 分开管理程序目录和用户数据目录。冷启动复用数据容器，升级替换程序并保留数据。卸载时同步移除安装记录和原生查询记录，按卸载操作处理用户数据。
4. 自研目录保存安装事实，原生 lsd 维护 LaunchServices 查询结果。安装变更后同步原生注册、应用变更通知和图标刷新。应用是否可见由原生桌面依据能力和设备状态判断。
5. 暂时保留原生 installd 和 containermanagerd（容器服务）。先接管安装和容器的实际管理工作，记录仍由原生服务处理的客户端请求，待 P5 验证后再精简进程。

验收条件见[实施路线图](runtime-roadmap.md)。
