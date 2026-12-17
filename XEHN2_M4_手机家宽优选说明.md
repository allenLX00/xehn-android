# XEHN 2.0 M4 · Android 日本家宽优先（移植 XEHN 选路规则）

基于用户上传的 Usque 0.3.5 和前一版 M3 修改源码，**仅修改 Flutter Android 端候选排序 / 测试 UI**，底层 Rust MASQUE、OpenVPN 和 Android VpnService 未改动。

## 此轮优先复用 XEHN Windows 规则

- **默认日本 JP**；可手工改国家，国家硬限制，按国家筛选后取最多 200 条候选。
- **延迟测试来自手机当前网络**：针对 Usque 已验证的真实 TCP profile 端口发起 TCP connect；采用原 XEHN `vpnGateProbeJobs=8`、`vpnGateProbeTimeout=3 秒` 的思路。只在用户点击诊断或自动优选时测；记录 2 分钟有效。**不读取 VPN Gate 历史 ping / 远程探测 / speed 字段选节点。** UDP-only 节点不具备 TCP 测试端口，可手动选择。
- **ISP/ASN 分类移植 XEHN**：`public-vpn` 主机名机房优先、硬机房 ASN 列表、hosting/cloud 服务商关键词、SoftBank/KDDI/NTT/JCOM 等家用 ISP 品牌。保留 XEHN 对未发现机房信号的志愿节点归为“家宽候选”的偏好，但 UI 不将其称为“已验证家宽”。
- 通过 `https://api.ipapi.is` 取得匿名 ISP、ASN；不直接使用原 XEHN 的 `http://ip-api.com/batch`，避免明文请求和 Android 明文限制。免费无 Key 数据可能不含 hosting 标志，分类能力不等于 XEHN 付费/批量 ASN 结果。ISP 查询每次最多 12 个 IP，达到配额立即停止。
- **一键选路**：在选中国家中抽取最多 24 个 TCP 候选，8 并发本机探测，优先对可达节点做 ISP/ASN 查询，按失败冷却、XEHN 家宽优先、上次成功、实测 TCP RTT 排序；只选中草稿，仍需用户在 Usque 原生界面点击应用并连接。
- 连接后需用真实 IP/ASN 检测确认出口国家和线路。TCP RTT 不等于完整 OpenVPN 握手、下载速度或 IP 纯净度。截图 SoftBank AS17676 属于识别测试用例，不是本工具已测得的出口。

## 编译与验证

解压 ZIP 到工作目录后：

```bash
cd usque-app-0.3.5/apps/usque_gui
flutter pub get
flutter test test/xehn_gate_policy_test.dart test/xehn_gate_diagnostics_test.dart test/xehn_isp_classifier_test.dart
flutter analyze
# Rust/Android 原生库按 Usque 0.3.5 原项目文档构建后
flutter build apk --debug --target-platform android-arm64
```

**此环境没有 Flutter / Dart / Rust / Android SDK，因此未执行编译及手机网络实测。本版为完整修改源码，不是可安装 APK。**
