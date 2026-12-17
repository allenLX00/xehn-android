# XEHN 2.0 · Usque 0.3.5 家宽优选与本机延迟测试（M3）

## 版本与设计

以**用户提供的 usque-app-0.3.5** 完整源码为底座，保留 Usque 已有的 Rust MASQUE、Android VpnService 和 VPN Gate / OpenVPN 原生链式出口。结合 M2 的节点页面，追加 XEHN Windows 风格的“延迟测试 / 识别家宽 / 智能优选”。不重新引入旧 XEHN Go/mihomo 两套引擎。

### 已写入的功能

1. **国家硬限制**：原生 `listVpnGate(countryCode: XX)` 先筛国家，再分页读取最多 200 个该国节点。`_save` 复核用户选择，任何自动优选都不会自动换国家。单击节点行手动选择，点击原生“应用/保存”准备节点；最后使用 Usque 原生连接开关连接。
2. **测速端口来自经过验证的 OpenVPN 元数据**：`crates/usque-core/src/vpngate/mod.rs` 的 `ServerSummary.tcp_probe_port` 来自合法解析的 OpenVPN TCP profile；累计池 `pool.rs` 来自通过校验的 TCP probe target。Flutter `VpnGateServer.tcpPort` 接收序列化字段；无已验证端口时不猜默认端口。
3. **延迟测试**：`xehn_gate_diagnostics.dart` 在用户主动点击“延迟测试”后，通过本机 `Socket.connect` 对该节点真实 TCP 端口测 1.8 秒以内的建连时间。两条并发，每轮最多 12 条；结果按节点 ID 存到会话内并显示在节点下方。它是**TCP 建连 RTT，不是 OpenVPN TLS 握手或 512 KiB 下载实测**，不能保证经 WARP 链路也相同。
4. **家宽候选识别**：用户主动点击“识别家宽”后，通过 HTTPS 请求 `https://api.ipapi.is/?q=<IPv4>` 得到 IP 所属公司名称。对常见接入 ISP 标为**疑似家宽（ISP）**，云供应商标为**疑似机房**，其他标为**未知**。这不是针对某个 IP 的家宽真实性验证。匿名模式每天每公网出口 IP 最多约 30 次查询，页面每次最多 12 个 IP、429/403 立即停止当天本会话进一步尝试；无需第三方 API Key，没有明文 HTTP。
5. **智能优选**：遵循固定节点（用户明确点选时）、失败冷却、目录 TCP 可达性、ISP/机房候选、上次成功、历史速度、测得的 TCP RTT 等排序，自动选中节点到 Usque 的草稿；不会隐式启动 VPN，也不会绕过原生 `prepare` / `saveNetwork` 校验。
6. **保留 Usque 原有连接**：没有修改 Android VpnService 的隧道建立、Rust MASQUE 或 OpenVPN 的握手实现，避免再次使 WARP 首连被 VPN Gate 的下载或测试阻塞。

## 严格的能力边界

- 单击“延迟测试”并非 XEHN Windows 版的完整 OpenVPN 握手+下载速度测试。要实现等价功能，需要在 Rust OpenVPN 客户端上增加经过 WARP 的主动握手探测，并明确与现有活动连接隔离；本次没有伪装它已完成。
- ISP 公司名可能包含数据中心客户或业务租户。“疑似家宽”不是住宅宽带认证；无法确认一律标为“未知”。
- 上游的 VPN Gate 数据在免费公共网络环境可用性存在波动，原生目录可包含近期历史节点；客户端 TCP 通不代表可以成功完成 OpenVPN 连接。
- 当前不自动替用户完成国家 IP 实测与连接失败后原生自动重试，也没有实现家宽 IP 分类真值库。
- 测试结果只缓存于当前应用运行会话；连接功能仍依赖用户设备实际网络。

## 手机上操作

1. 在“链式代理/ VPN Gate”选择国家（如美国）。
2. 点「延迟测试」：对当前页最多 12 个节点测量本机 TCP RTT；未提供端口的节点显示不可测。
3. 点「识别家宽」：查当前页最多 12 个节点的公开 IP 所属运营商，显示「疑似家宽 / 疑似机房 / 未知」。注意第三方接口匿名配额。
4. 点「XEHN 智能优选」或直接点某个节点。点击页面已有「应用/保存」，然后点击首页的原有 Usque 连接开关。
5. 连接后用可信独立 IP/ASN 工具核查最终出口，确认国家及 ISP。若二级 VPN 不成功，不应把 WARP 直连视为完成家宽连接。

## 测试与打包

这份交付的 Rust 和 Dart/Flutter 代码已按源码结构完成静态接口检查，并附加测试，但**本环境未安装 cargo、flutter 或 Android SDK，未执行编译或手机实测，不是 APK**。请在你用于 Usque 官方 0.3.5 编译的原生环境中运行：

```powershell
# 在仓库根目录运行：
# Rust 的 usque-core 单元测试
cargo test -p usque-core xehn_
# 准备 Android Rust 库 (NDK 29 等按 Usque 原项目要求配置)
./tool/build_android_rust.ps1 -AbiFilter arm64-v8a -CargoAction build
cd apps/usque_gui
flutter pub get --enforce-lockfile
flutter analyze --no-pub
flutter test test/xehn_gate_policy_test.dart --no-pub
flutter test test/xehn_gate_diagnostics_test.dart --no-pub
$env:USQUE_ANDROID_APPLICATION_ID = 'com.xehn.client.v2'
flutter build apk --debug --target-platform android-arm64 --no-pub
```

注：GitHub / 包内可见的上游 `LICENSE.md`、`assets/licenses` 和第三方许可均保留。家宽查询的第三方数据政策以服务商实时条款为准；公开发行前还应审查调用额度、隐私告知和许可证。
