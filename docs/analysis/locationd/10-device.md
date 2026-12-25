# CoreLocation 真机采集与字段对照

[LocationTrace](../../../tests/ikernel/location-trace/main.m) 是独立 UIKit 应用，使用系统 CLLocationManager。它记录客户端收到的 CLLocation 和管理器缓存。采集对象不包含 XPC 报文。正式 LocationService 的字段映射见[定位记录](../../../guest/runtime-services/location/README.md#定位记录)。

## 准备样本

- iPhone 在 Xcode 建立 Objective-C UIKit 应用目标，使用样本目录的 main.m 作为唯一源文件，链接 CoreLocation、UIKit、Foundation。关闭自动生成 Info.plist 和场景清单，指定同目录 Info.plist，产品名用 LocationTrace，按开发团队设置签名和一致的 Bundle ID。开启后台定位，关闭调试器的模拟定位，安装后从桌面启动。后台测试不附加调试器。
- K70 使用 [构建脚本](../../../tests/ikernel/location-trace/build.sh) 生成临时签名 IPA，通过 AndroidRuntime 首页导入。操作前协调设备窗口。使用同版标准 APK，不向工作区补推文件。
- 每轮记录平台、系统构建号、APK 与固件版本、场地代号、运动条件、定位开关、来源证据和权限操作时间。场景栏输入唯一标签，回车收起键盘。来源标签代表实验条件，独立的硬件或系统日志才能确认来源。保留来源未知的样本，单独分组。

每次启动向数据容器 `Documents/trace.jsonl` 追加 start。停止更新后，iPhone 由文件共享或 Xcode 导出，K70 按应用安装记录找到数据容器，在获准的 Debug 工作区只读导出。按轮次截取完整的 start 与后续事件，避免重复导入同一段。采集文件和报告含真实经纬度，仅保存在本机 `build/location-trace/`，不提交、不公开。

## 采集矩阵

| 场景 | 操作 | 核对项 |
| --- | --- | --- |
| GNSS 候选、网络候选 × 静止、移动 | 使用时授权并开启精确定位。开阔地和有网络的卫星遮挡区各采静止 60 秒、固定路线移动 120 秒。分轮点开始前台连续更新，停止后手动读缓存，再重订阅 | 各轮留首样本、连续样本、停止后缓存。与同时间系统来源记录对齐，不能用精度、场地或 type 反推来源 |
| 同地点精确、模糊、恢复精确 | 固定设备，保持授权 3 或 4。在系统设置切换精确位置，分别确认 accuracy 为 0、1、0，等待每组出现至少两条不同时间的新采样。进程重启后重新填写标签和订阅 | 对比公开与原始坐标、两组参考系、水平精度、缓存及采样时间。未观察到 1 或只有旧位置时继续列为缺样 |
| 使用期间、始终允许 × 后台撤权 | 两种授权各跑一轮，按实际 auth=4、3 分组。前台点开始后台连续更新，收到新定位后切走 60 秒，在系统设置撤权，记录时刻，继续观察 60 秒后返回，读取缓存，恢复权限并重新订阅、停止 | 保留授权、错误域与错误码、最后回调、后台和返回事件。进程被终止则分段，保留重启后的 start。另跑一轮不撤权作对照 |

K70 与 [RuntimeBoard](../../runtime-board.md#如何核对后台执行原因) 同轮按时间、PID 和代次关联 Android 权限、AppOps、硬件订阅、前台服务 location 类型、定位令牌申请和释放。切换面板和 Android Home 分开记录。设置撤权导致工作区重建与 AppOps 限制分开验收。恢复原权限后确认重新订阅和令牌状态。设备未提供某种授权时记录实际值，不能用操作意图补齐。iPhone 没有可见的系统订阅或断言日志时只报告客户端现象。

## 读取报告

在仓库根目录执行。第二条分析单轮事件，第三条只用于同一设备、同一地点、同一次静止实验的完整分组。

```sh
cd build/location-trace
python3 ../../tests/ikernel/location_trace.py gnss-moving.jsonl > moving-report.jsonl
python3 ../../tests/ikernel/location_trace.py --same-site full.jsonl reduced.jsonl > precision-report.jsonl
```

- `time` 是观察事件的 CF 秒，`fix.timestamp` 是采样 CF 秒，转 Unix 秒加 978307200。按文件、session、batch 读取。每批先取原管理器和新管理器缓存，再写出所有 callback、cache 和 new。手动读取独占一批。
- `fix` 保留公开字段，`fields` 按[156 字节](02-client-location.md)或[176 字节](09-simulator.md)解码。探针核对内部记录类型与跨度，未知布局仅保留公开字段。按名称核对 coordinate、rawCoordinate、course、rawCourse、referenceFrame、rawReferenceFrame、type、confidence、lifespan 和来源标记。跨设备分组看分布，禁止把两台设备的时间邻近当作同一次采样。
- 缓存与同批时间最近的回调比较。deltaSeconds 为缓存减回调，绝对值小于 1 毫秒才标 matched。unmatched 保留可用的近邻差异供排查，empty 表示无缓存。changes 与 publicChanges 分列内部和公开差异，时间单列。changes 为 null 表示无法解码。
- `--same-site` 只使用授权有效、来源标记明确且非模拟非配件、水平精度有效、时间差不超过 15 秒、未早于启动或最近授权事件的可解码回调。缺少任一精度组时退出失败。每条 precision 给出最近精确回调与模糊回调的水平精度，以及模糊公开位置、原始位置距精确公开位置的米数。若 raw 持续贴近精确位置而公开位置明显偏离，逐条复核时间、参考系、零值和缓存。reduced-raw-diff 仅提示差异，不能单独判定泄露。
- `background` 跟随场景事件。sinceDenied 和 sampleSinceDenied 分别为交付与采样距本段首次观察到 auth=2 的秒数。负采样差表示此前已采集。结合外部撤权时刻判断，日志中断本身不能证明硬件或断言已释放。

## 验证边界

宿主用独立偏移构造两种布局。历史模拟器 9 批回调的原管理器缓存均一致，新管理器有 2 批仅时间不同，7 批另有 lifespan 差异。尚无 iPhone 实机样本，K70 本轮未分配，来源枚举、模糊定位隐私及后台撤权仍待实测。
