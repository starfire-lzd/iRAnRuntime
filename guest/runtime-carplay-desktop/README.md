# CarPlay 桌面

桌面保留固件默认入口，并从已安装应用的 `Info.plist` 添加声明
`CPTemplateApplicationSceneSessionRoleApplication` 的应用。名称读取
`CFBundleDisplayName` 或 `CFBundleName`，图标读取应用资源；仪表盘和仪表组支持读取场景声明。

## 地图数据源

Today 地图使用 XYZ / Web Mercator 瓦片。数据源配置位于客体路径
`/private/var/mobile/Library/Preferences/dev.iosruntime.carplay-map.plist`：

- `TileURLTemplate`：瓦片 URL 模板，`{x}`、`{y}`、`{z}` 分别替换为横坐标、纵坐标和缩放级别。
- `Attribution`：地图署名，显示在地图左下角。

未配置数据源时显示地图背景和当前位置，不发起瓦片请求。
[独立样本配置](samples/map-source.plist) 可用于验证瓦片显示，不随 Runtime 默认启用。
