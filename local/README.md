# 本地输入

Gradle 从本机读取以下内容，并将运行时文件放进 Debug 和 Release APK。

| 目录或文件 | 用途 |
| --- | --- |
| `firmware/root/` | 已准备的 iOS 根目录，含共享缓存、launchd 服务目录、系统框架、应用和原生服务 |
| `apps/amap.ipa` | 可选的未加密高德预装样本 |
| `carplay/CarPlay.app`、`carplay/resources/System/` | 无线桌面应用及系统资源 |
| `carplay/configd`、`carplay/SystemConfiguration/`、`carplay/powerd.bundle/` | 网络配置和电源管理服务 |
| `gpu/driver/` | Android GPU 驱动 |

使用同一固件版本的组件。根目录应包含 `installd`、`iconservicesagent`、`wifid`、`airplayd`、`audiomxd` 和 `carkitd`，并保留可执行权限。GPU 源码默认放在 `tools/gpu/work/src`，版本和补丁由 `tools/gpu/gpu/sources.lock` 与 `tools/gpu/gpu/patches/` 管理。

执行 `python3 scripts/prepare-resources.py` 自动下载并准备 `firmware/root/` 与 `carplay/`，原始镜像保留在 `firmware/downloads/`。支持断点续传、已有 IPSW 和 `--replace` 更新，详见[苹果资源一键准备](../docs/build.md#苹果资源一键准备)。

以上本地输入不随源码分发。Android SDK 路径写入 `local.properties`。固件、官方库、IPA、APK 和本机配置留在本地。
