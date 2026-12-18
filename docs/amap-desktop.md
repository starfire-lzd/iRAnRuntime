# 高德桌面入口

Debug APK 包含固件、苹果共享缓存、高德 IPA、客体服务、内核与 GPU 组件。安装后点击“高德地图（iOS）”即可启动，无需另行部署设备目录。

## 构建与安装

本机提供 `local/firmware/root`、`local/apps/amap.ipa` 和 `local/gpu/driver`。通过 `IDROID_GPU_SRC` 或 `local.properties` 的 `gpu.src.dir` 指定 reims-vgpu 与 metal2vulkan 源码的父目录。Gradle 编译 GPU host、运行库、shader 编译器和客体服务，并将匹配的驱动一起打包。

```sh
./gradlew :app:assembleDebug
adb -s "$ANDROID_SERIAL" install -r app/build/outputs/apk/debug/app-debug.apk
```

本地固件目录可通过 `-PruntimeFirmwareRoot=/path/to/root` 指定，IPA 可通过 `-PruntimeAmapIpa=/path/to/amap.ipa` 指定。苹果固件和 IPA 保留在 Git 忽略目录。

## 增量释放

`assets/runtime-manifest.json` 记录受管理文件的路径、类型、大小、修改时间、权限和符号链接目标。文件分别压缩保存。首次启动释放至 `files/amap/root`；以后根据随包清单、已安装清单和目标文件状态，只释放新增、变更或缺失文件。升级移除的受管理文件会删除，运行产生的用户数据保留。清单在本轮释放完成后更新。

覆盖安装后，正在运行的服务自动恢复并使用新 APK 中的内核与 GPU 程序。应用数据容器标识保持固定，后续覆盖安装继续使用同一份数据。卸载 APK 会删除应用私有数据。

日志复用 `files/amap/run/{guest,gpu}.log`。小米 15 使用系统 Vulkan；K70 的 SM8550 使用随包 Turnip。桌面入口、`scripts/run-amap.sh` 和 `scripts/resume-amap.sh` 的显示模式使用同一个前台服务，面板控制端口为 39784。按 Home 返回桌面后再次打开图标可恢复显示。

## 已知限制

当前固件准备目录含约 5.82 GiB dyld 共享缓存。压缩打包不等于最小依赖裁剪。桌面入口随 Debug APK 提供，客体画幅为 1170×2532。FP16 帧缓冲并关闭计算模糊与 backdrop compute，背景材质效果会有差异。定位权限需在手机上授予。
