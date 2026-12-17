# XEHN 2.0 M5 — 安卓多协议连接（可落地部分）

## 目标

仅安卓手机，保留 M4 中日本家宽优先、VPN Gate 国家硬限制、节点上限 200 条、手机实测及 ISP/ASN 分类。新增连接模式入口。

## 已接通的基础隧道

1. **自动优选**：`TransportPolicy.automatic`，Usque 原生 HTTP/3 与 HTTP/2 自动回退。支持时使用 Usque 的自动候选端点竞争机制，不承诺全局绝对最低 RTT。
2. **MASQUE H3**：`TransportPolicy.http3`，QUIC/UDP。
3. **MASQUE H2**：`TransportPolicy.http2`，TCP/TLS 备用。

手机首页的 `XehnMobileTransportPicker` 使用 `AppController.saveNetwork` 真实保存配置，拒绝连接中直接变更，保持现有 VPN Gate 出口、国家、DNS、Kill Switch、分流和链式配置；选择自动优选时只在引擎支持、非 Zero Trust、非预设地区等条件下自动选择接入点。

## 不可误报为已经接通的模式

- **WireGuard 基础隧道**：Usque 内部支持的是 **WARP via WireGuard 链式二级出口**，并不是独立基础隧道。新版入口可导航至原生链式出口页面，但不会伪装成 WireGuard 基础隧道。
- **AWG 基础隧道**：M4 基础不含 AmneziaWG 数据路径，需 Android WARP 账号凭据、native runtime、VPN Service 所有权、安全接入与真实协议测试。
- **GOOL**：嵌套 WireGuard，不是独立的 Usque MASQUE 传输选项。需先完成基础 WG 引擎并整合链路及故障回退。
- **MASQUE-MM**：需先核实 XEHN Windows 使用的具体实现/参数；不根据字符串虚构协议支持。

## 后续真正实现全协议的必要工程工作

- 共享 `VpnService` 独占生命周期：不能让 XEHN 和 Usque 两个内核同时持有同一 TUN。
- 后端抽象统一 `connect/disconnect/status/probe`, 后端 capability 清单，失败阻断、超时取消、状态回读。
- 无凭据泄露：独立 WARP WG 与 AWG 注册材料只存在加密私有存储。
- 候选端点经过协议级真实握手和出口 IP 验证后，才能参与协议间自动选择；不要将 TCP connect RTT 作为 UDP/QUIC 的连接质量替身。
- 对现有 M4 的 VPN Gate 链式出口保留原生连接链路与 kill switch，重连时不能静默回退至 WARP 直连或改变国家。

## 验证范围

源码已写入真实原生模式的保存路径；仅做静态检查。构建环境无 Flutter / Dart / Rust 工具链，尚无 APK、设备测试或完整 6 模式的真正接通验证。
