# AndroidRuntime 网络设备与路径

Android 负责无线关联、地址配置与实际发包。ikernel 把宿主状态映射为 Darwin 接口和路由，客体的 wifid 处理 Apple80211 请求，configd 管理 SystemConfiguration。

## 接口与默认路径

`WifiNetworks` 按 Android Network 保存 Wi-Fi 的 LinkProperties 和 WifiInfo。应用请求的网络由对应回调确认，系统默认网络单独跟踪。一次 IDWN 报告同时携带无线状态和默认 IPv4 路径。ikernel 在共享内存中一起更新两者。

| 客体接口 | 索引 | 数据来源 |
| --- | --- | --- |
| lo0 | 1 | 客体回环 |
| en0 | 4 | Wi-Fi 桥接报告 |
| pdp_ip0、utun0 或 en1 | 5 | 与 en0 不同的活动 IPv4 默认路径，分别对应蜂窝、VPN 或其他网络 |

`network_snapshot()` 提供接口枚举、地址 ioctl、路由表和 NECP 所需的路径。未启动桥接的运行环境沿用宿主出口探测。Wi-Fi 只有直连前缀时，en0 仍有地址和直连路由。未限定接口的远端连接使用宿主默认路径。指定接口的连接使用 Darwin 和 Android 接口索引映射。局域网 UDP 发送按报文选择出口，避免把下一次发送固定在同一张网卡上。

### 套接字的 Android Network 归属

Darwin `IP_BOUND_IF`、`IPV6_BOUND_IF` 和显式 IPv4/IPv6 源地址绑定同时选择 Android Network。非默认 Wi-Fi 直连前缀上的连接也选择对应网络。AndroidWifiBridge 的无线端点在 `hl-wifi.bind` 监听同 UID 请求，ikernel 通过 IPC 描述符传递将原套接字交给 Host。Host 按 LinkProperties 的接口索引选择 Network，在宿主共享库调用 `android_setsocknetwork`；接口索引为零时解除选择。关闭无线端点会结束监听并释放已接入会话。ikernel 保持静态可执行文件。

需要在指定接口接收回调的服务通过服务声明设置 `RUNTIME_LISTENER_INTERFACE=en0`。每次 exec 清除前一映像的配置，再读取本次环境。该配置只为未指定接口和源地址的 IPv4、IPv6 通配地址 bind 选择网络，保留原套接字族、双栈选项和端口。明确的接口或源地址优先；en0 未关联时返回网络不可用，Host 拒绝或断开绑定请求时向调用方返回错误。普通服务保持原有默认网络，UDP 的局域网逐报文出口选择保持独立。

Android 应用专用 Wi-Fi 可以拥有自己的 DHCP 网关，同时由另一张网卡承担默认出口。en0 保留 LinkProperties 的网关，非默认路径的网关路由携带 RTF_IFSCOPE。路由表查询和 PF_ROUTE 事件使用同样的标志。idroid-dns 将 Router 写入服务 IPv4 字典，在服务根键同步设置 PrimaryRank 为 Scoped。切回默认 Wi-Fi 时清除该限制。

原生 wifid 的 `__WiFiDeviceCheckForIPV4ParamsChange` 将地址和网关变化交给 `__WiFiManagerIPv4Callback`。在 K70 的 WPA2 驻留场景中，丢失网关会触发该回调主动发出 DISASSOCIATE reason 8。客户端主动离开也会使用相同原因码。判断意外断开需要同时核对客户端 release 时点和 Host 链路变化。

## 网络代理（Network Agent）

`com.apple.net.netagent` 使用 PF_SYSTEM 控制套接字。注册、更新和注销支持套接字选项和传统消息应答。会话模式允许一个套接字注册多个 UUID，支持按 UUID 注销、批量注销和读写使用计数。关闭套接字或回收进程时清除所属注册及接口绑定。

接口 UUID 由 SIOCAIFAGENTID、SIOCDIFAGENTID 和 SIOCGIFAGENTIDS64 管理。SIOCGIFAGENTLIST64 和 SIOCGIFAGENTDATA64 供其他进程分两次读取列表和记录，先获取大小，再读取数据。探针对照 en0 的绑定查询注册记录，并用独立套接字验证更新、使用计数和清理。

## 系统服务

独立启动目录由 `fwprep wifi` 初始化当前网络配置集及 `dev.idroid.en0` 服务。客体的 `/Library/Preferences/SystemConfiguration` 和 `/private/var/preferences/SystemConfiguration` 共享一份设置。

`idroid-dns` 根据 getifaddrs 和路由表向 SCDynamicStore 发布 en0 的 IPv4 状态。DNS 监听就绪后再发布解析器。地址撤销时保留 Setup，撤销 State 中的地址和 DNS。PF_ROUTE、NECP 变化及定期同步负责刷新状态。

同一 Android UID 下可以启动多个客体。每个运行实例用启动进程的 Host PID 和 UID 区分低端口 UDP 回环及 DNS-SD 的 Linux 抽象套接字。实例内的子进程共享该命名空间，客体仍使用 127.0.0.1:53 和 /var/run/mDNSResponder。

## Bonjour 服务发现

原生 DNSServiceBrowse 经 /var/run/mDNSResponder 将服务类型交给 idroid-dns。内核按类型合并订阅，首个订阅和最后一次取消分别通过 IDWC 启停 Android NsdManager。桥接重连时重放仍在使用的类型。Host 解析出的 IPv4 地址、名称和端口通过 IDWD 返回。客体按浏览上下文分发新增和移除事件，DNSServiceResolve 从同一份记录读取端口与主机名。

## 独立验证

准备好设备上的 iOS 根目录、configd 插件和 wifid 后，从仓库根目录执行。手机需已连接有 IPv4 地址的 Wi-Fi。

```sh
./gradlew :app:buildIkernel :app:buildRuntimeDns
scripts/build-fwprep.sh android
ANDROID_SERIAL=DEVICE \
IOSRUNTIME_DEVICE_ROOT=/data/local/tmp/iosruntime-androidruntime-carplay \
IKERNEL="$PWD/app/build/ikernel/ikernel" \
guest/runtime-render/test-backboard.sh --network
```

该入口单独启动 configd、wifid、idroid-dns 和 network-probe。默认测试桥读取设备 wlan0，在客体侧撤销并恢复报告，手机的无线连接保持不变。探针比较 Setup、getifaddrs、IPv4 地址和掩码、DNS，并要求日志出现 `NetworkProbe withdrawn` 和 `NetworkProbe restored`。指定 `IOSRUNTIME_WIFI_PORT` 时由外部桥接端提供真实报告，只检查初始配置。

## Darwin 接口事件

接口枚举、SIOCGIFFLAGS 和 PF_ROUTE 使用同一份链路快照。en0 电源开启时设置 IFF_UP，关联后设置 IFF_RUNNING。地址变化先撤销旧路由和地址，发布接口变化，再增加新地址与路由。PF_ROUTE 与 PF_SYSTEM 通过共享事件队列分发。接口顺序、IPv6 默认接口索引、网络签名、QoS 和受限标志在客体进程间共享。

## Apple80211 与 Android 网络请求

Android 的 NetworkCallback、WifiInfo 和 LinkProperties 决定链路、地址与默认路径。idroid-dns 监听 PF_ROUTE 更新 en0 的租约，NECP 负责通知 DNS 变化。

- 扫描使用 Android ScanResultsCallback。Android 拒绝启动扫描或超时时读取带观测时间的缓存。IDWT 沿用命令序号，已取消的扫描不能完成后续请求。5 GHz 扫描列表按 20 MHz 主信道枚举。
- 加入使用 WifiNetworkSpecifier。请求匹配已有 Apple80211 扫描结果的 SSID 和可选 BSSID，把观测频率作为优先扫描提示；同一 SSID 对应多个频率且未限定 BSSID 时不选频率。Android 14 及以上通过 `setPreferredChannelsFrequenciesMhz` 提交提示，其他频段仍由系统扫描，未知频率不推断为 6 GHz。IDWJ 返回请求序号和 Android 回调结果，IDWN 返回实际网络。成功要求目标 SSID、可选的 BSSID、认证类型、关联状态和 IPv4 地址匹配。onUnavailable、请求超时或桥断开结束等待。
- 断开释放应用持有的 NetworkRequest。系统保存的网络可继续保持连接或自动重连，en0 随实际回调更新。应用网络释放和物理无线电关闭是两个独立事件。
- 对于原生 wifid 提交的 WPA2 二进制 PSK，宿主可通过 `--wifi-profile-fd FD` 提供一条本次运行授权的配置。输入为两行，分别是 SSID 和口令，读取后关闭描述符。配置只用于同 SSID 的 WPA2 请求。未配置时等待 Android 自己建立匹配的连接。

## Android 真机回归

使用已经部署固件的 Android 13 及以上设备。主机需要 Android SDK 35、build-tools 35.0.1 和 Android 调试签名。手机连接 Wi-Fi，主机 IPv4 地址需能从手机访问 UDP 45938。使用独立测试包运行项目的 AndroidWifiBridge、WifiNetworks 和 WifiScanIes。

```sh
export ANDROID_SERIAL=DEVICE
export IOSRUNTIME_DEVICE_ROOT=/data/local/tmp/iosruntime-androidruntime-carplay
export IOSRUNTIME_NETWORK_ECHO=HOST_LAN_IPV4
# 初次安装或桥接代码变更时更新，保留已有数据
apk=$(tests/ikernel/android-network/build.sh)
adb install -r -g --no-incremental "$apk"
tests/ikernel/android-network/test.sh
```

探针用同一个 CoreWiFi CWFInterface 读取 en0、供电状态、当前关联结果和 RSSI。测试重启桥接进程，要求 configd 保留 Setup 并撤销、恢复 IPv4 和 DNS，PF_ROUTE 收到链路上下线、地址增删和路由增删。前后两次 UDP 回包都必须通过 IP_BOUND_IF 和 en0 源地址比对。测试期间手机保持原有 Wi-Fi 关联。

数据面测试在桥接恢复后通过 posix_spawn 启动第二个 iOS 进程。子进程加入 239.255.42.19，检查父进程发出的报文及源地址，再独立绑定 en0 与 Mac 的 TCP 45938 端口交换数据。该组播回环证明本机跨进程传输。Android 探针发布 RuntimeHost，客体通过原生 DNSServiceBrowse 和 DNSServiceResolve 验证 _rtprobe._tcp 和端口 45939。

跨设备检查分开记录组播方向、原始 mDNS 查询和系统服务发现。Mac 和 Android 应在允许设备互通的同一局域网。

- `mac_multicast=1` 表示 Mac 收到 en0 发往 239.255.42.19:45939 的消息。Mac 向 239.255.42.20 回复，客体用 45940 接收并检查源地址，成功时输出 `reverse_multicast=1`。Android 原生套接字用 45941 接收同组消息和单播对照包，日志标签为 NetworkProbe。
- `tests/ikernel/android-network/test.sh raw-mdns` 要求临时端口发往 224.0.0.251:5353 的 PTR 查询收到匹配 Mac 地址、事务 ID 和实例名的单播回复。该结果不代表反向组播可达。
- `tests/ikernel/android-network/test.sh mdns` 要求双向组播和原生 DNSServiceBrowse、DNSServiceResolve 发现 Mac 用 dns-sd 发布的 RuntimeProbe 服务，端口为 45938。Android 桥在客体有活跃订阅时持有 Wi-Fi 组播锁，最后一个订阅结束或桥断开时释放。
- 默认运行保留上述观测，要求跨进程组播、TCP、UDP 及 Android 本机 RuntimeHost 浏览和解析成功。

主动加入测试使用 `tests/ikernel/android-network/test.sh join`。手机需要先连接其他网络，允许测试包使用精确位置和附近设备，并保持在前台。按提示输入附近 WPA2 热点的 SSID 和口令，首次连接时在 Android 系统弹窗确认。探针连续两次调用 CoreWiFi 扫描、选择、关联和断开，核对 en0 与 SystemConfiguration 地址。测试包保留在设备上。

驻留测试使用 `tests/ikernel/android-network/test.sh hold`。每次关联后连续 30 秒每秒核对目标网络和 en0 地址，要求 getifaddrs 和 SystemConfiguration 一致。两轮都应出现 `held=1`，随后由客户端发出 release 并等待 Host 恢复其他网络。对有网关的非默认热点，同时检查 `router=1 scoped=1 primary_en0=0`。

## 已知限制

- Network Agent 尚未覆盖 Nexus 分配、令牌和内核发起的客户端触发消息。
- 企业网络需要有效的 EAP 配置。部分 Apple80211 查询（如类型 423）、跨 AP 漫游和无线电开关仍需单独验证。
- 当前快照覆盖 en0 和一条独立的默认 IPv4 路径。第二条路径的完整 SystemConfiguration 服务、IPv6 默认路由和多条并发 VPN 尚未覆盖。
- TCP 诊断桥没有描述符通道，只能验证接口选择。跨 UID 的 Android Network 授权以及真实设备的媒体回调仍需专项验收。
- 地址事件与 SCDynamicStore 发布异步完成，切换期间两者可能短暂不一致。
