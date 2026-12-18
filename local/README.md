# 本地输入

此目录保存运行所需的本机数据，除本文件外全部由 Git 忽略。

- `firmware/`：IPSW、解包固件、苹果官方库、dyld 共享缓存及准备后的运行数据。
- `apps/`：IPA、解包应用及本机应用数据。

这些文件由使用者自行准备，不随源码分发。构建脚本的输出位于仓库的 `build/` 或 `app/build/`；Android SDK 路径写入被忽略的 `local.properties`。不要将固件、官方库、APK 或本机配置加入版本控制。
