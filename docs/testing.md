# 测试入口和设备验收

## 选择验证方式

| 要确认的行为 | 入口 | 失败时检查 |
| --- | --- | --- |
| Gradle 任务与 Android 检查 | `./gradlew :app:check` | 首个失败任务、源码或配置 |
| 本机工具及 Guest 接口回归 | `python3 -m unittest discover -s tests/ikernel -p 'test_*.py'` | 对应用例与实现。单项变更可缩小文件模式 |
| Darwin ABI 对照 | `tests/abi/check.sh xnu` | macOS 观测与内核语义差异 |
| 客体探针构建 | `tests/abi/check.sh build` | iPhoneOS SDK、编译与签名产物 |
| 正式用户路径 | [Gradle 安装和 APK 操作](../README.md#构建和安装) | 资源释放、服务启动、面板和实际输入 |
| 车载交互 | 从 APK 进入无线桌面，操作真实接收端 | 分别核对连接、场景、视频帧和触控回传 |

## 设备脚本索引

以下工具在仓库根目录使用，依赖 macOS 工具链、ADB 和明确的 `ANDROID_SERIAL`。先停止占用同一设备的工作区，避免争用蓝牙、显示和端口。单台设备同时只运行一套专项环境。

| 脚本 | 输入与行为 | 用途或输出 |
| --- | --- | --- |
| [run-amap.sh](../scripts/run-amap.sh) | 本地固件和 IPA，默认构建安装并打开面板 | 高德专项复跑，捕获模式使用隔离环境 |
| [deploy-amap-launcher.sh](../scripts/deploy-amap-launcher.sh) | 已有 Debug APK，覆盖安装并打开面板 | 部署诊断 |
| [resume-amap.sh](../scripts/resume-amap.sh) | 既有运行目录或已安装面板 | 恢复高德专项环境 |
| [run-carplay.sh](../scripts/run-carplay.sh) | 准备设备基线或用 `--device-root` 复用已有基线，运行车载服务探针 | 服务就绪与设备日志 |
| [run-carplay-desktop.sh](../scripts/run-carplay-desktop.sh) | 已准备的设备基线、桌面资源及 GPU，支持虚拟显示或无线接收端 | 桌面、显示和协议诊断 |
| [test-backboard.sh](../guest/runtime-render/test-backboard.sh) | 专项脚本调用，组装隔离环境并启动 Guest | `build/runtime-render/` 下的运行记录、日志或捕获画面 |

构建脚本的调用关系见[构建说明](build.md)。专项探针会修改设备测试环境，不能用于证明 APK 在干净设备上能独立启动。

## 工程基础治理验收

用没有专项脚本部署目录的测试环境，从已声明的本地输入构建 APK。安装后从桌面图标进入，依次验证主页、应用启动、返回、恢复、停止和无线工作区启动。记录设备、构建变体及每项实际观察。确认 Debug 和 Release 的合并清单都只有一个桌面入口，并验证正式路径不依赖 Debug 组件。

编译、安装、主屏渲染、触控、无线显示和车载应用交互分别记录。把工作区启动与接收端地图可用分开验收。设备日志与截图保存在本地 `build/`。

## 历史设备记录

### 直显验证

小米 15（Adreno 830）使用系统 Vulkan 驱动，在 1170×2532 原始渲染分辨率下完成地图往返平移。
SurfaceFlinger 连续 127 帧的呈现记录为 59.98 FPS，帧间隔中位数 16.46 ms，P95 24.69 ms。
GPU host 以实际 flip 完成或复制确认归还缓冲区复用权限，50 ms 只作为慢提交日志阈值。
Android 面板保留最后一张 GPU 缓冲区，切换前后台后可恢复静止画面。

已知问题：地图部分地名文字未显示，首页透明区域仍可能出现重影；K70 的性能与动态画面尚待用同版 host 复测。

### K70 独立包

K70 独立包已完成隐私授权和使用期间定位授权，原生面板显示地图和中文首页，触摸可进入驾车路线输入页。定位探针收到 4 次真实定位和 2 次罗盘回调，未使用模拟位置。地图后台连续 60 秒捕获 88 帧并维持进程运行。首次授权状态保存在独立客体 Data 中。

平移缩放和导航全流程尚未完成独立项目验收。截图与设备日志保留在本机 `build/`，不进入 Git。
