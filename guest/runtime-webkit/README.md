# 原生网页组件

网页由固件中的 WebKit、WebContent、Networking 和 GPU 组件执行。RuntimeManager 按原生扩展身份创建独立进程，RuntimeBoard 提供启动端点及执行断言。

固件提取包含 CFNetwork.framework 的框架元数据和 `DafsaData.bin` 公共后缀数据，供原生网络库和 WebKit 判定主域及同站关系。网页子资源的 Cookie 接收和回传依赖该判定。

`package-runtime-assets.py` 为裁剪固件补齐 BrowserEngineKit 的框架元数据，从固件内置网页引擎扩展的 `EXAppExtensionAttributes` 生成扩展点声明。已有原生框架元数据时直接使用原文件。框架执行代码来自共享缓存，平台声明沿用固件组件的原始字段，扩展点声明供普通容器应用查询。

Runtime 恢复和重连时先完成一次全量目录同步，再报告就绪并启动目标应用。RuntimeInstaller 在全量同步中通过 LaunchServices 注册框架扩展点和系统扩展，并查询 `LSApplicationExtensionRecord` 确认记录可发现，再同步应用目录。目标应用启动后不再追加另一轮全量登记。注册接口成功但记录不可查询时，目录同步失败，避免应用进入等待网页回调的状态。

Cryptex 实体内容位于 `/private/preboot/Cryptexes/OS`，`/System/Cryptexes/OS` 保留指向该目录的相对链接。打包时将旧固件中的实体目录映射到 preboot 布局，保留已有正确布局，不修改源固件。原生 LaunchServices 依据文件系统归属识别系统内容，注册后验证记录的 `eligibleForRedaction`。普通容器应用通过裁剪记录查询这些扩展；记录不满足该属性时，目录同步失败。

验证使用普通容器应用打开 WKWebView，并核对三个扩展独立启动、网页渲染、JavaScript 回调和输入。在线身份验证必须通过页面原有流程完成。
