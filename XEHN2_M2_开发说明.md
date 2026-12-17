# XEHN Android 2.0 · Usque 0.3.5 源码改造 M2

**输入版本**：用户提供的 `usque-app-0.3.5.zip`，仓库标注版本 `0.3.5`。
**交付类型**：完整上游源码副本 + 已实际修改的 Flutter 层/Android 资源；不是已验证的 APK。
**底层连接**：继续使用 Usque Rust MASQUE / 现有 VPN Gate OpenVPN 链路和 Android VpnService，没有迁回旧 Go/mihomo。

## 已经写入的功能

- `apps/usque_gui/lib/xehn_gate_policy.dart`：按国家严格筛选；筛选后最多采纳 200 条；选择顺序：显式固定节点、失败冷却、最近成功、池中 TCP 可达性、IP 分类（仅在可信分类存在时）、速度、延迟、评分。
- `apps/usque_gui/lib/xehn_gate_preferences.dart`：仅保存非敏感的国家筛选、最近成功 ID、10 分钟失败记忆。
- `apps/usque_gui/lib/screens/vpn_gate_chain_editor.dart`：在现有 VPN Gate 链式代理编辑页新增 **XEHN 智能优选** 按钮。读取 Usque 的真实原生节点列表：先传入 `countryCode`，以 100+100 两次分页最多获取 200 条。选择结果进入已有 Usque 配置草稿；用户仍须点击原来的 **应用/保存**，由 Usque 原生节点准备与配置路径实际处理。保存时再校验节点国家。
- `apps/usque_gui/lib/widgets/xehn_mark.dart` 与安卓资源：简易 XEHN 文字标识、XEHN 2.0 应用名称、通知品牌文字。此标识并非截图里的正式品牌矢量图。
- `apps/usque_gui/test/xehn_gate_policy_test.dart`：国家过滤、200 限制、跨国固定节点、失败冷却、可达性排序、家宽分类扩展点的 Dart 单元测试源码。

## 本轮没有冒充已完成的部分

1. **住宅/机房 IP 验证未接数据源**：Usque 0.3.5 的 `VpnGateServer` 不带可靠 ASN/ISP 住宅属性，`XehnGatePolicy.ipClass()` 默认返回 `unknown`。接口接受可信 `verifiedClasses` 以后可以接分类数据，不会把未知 IP 当作住宅宽带。当前优选依靠活跃度、速度和延迟。
2. **自动失败轮换尚未写入原生 VPN 连接状态机**：失败记忆可在节点配置准备失败时降权，下次手动选择时生效；连接中的自动切换/真正出口 IP 的国家验证尚待与 Android Rust 状态机一同实现。
3. **国家硬限制目前作用在此页面的节点选择/保存**：Usque 本身对选中的 OpenVPN 服务器采用精确的 `server_id` + 配置 hash 固定，并不会按国家自动换出站；但仍需在真机上验证实际公网出口地理位置，不可将目录 `countryCode` 视作独立 IP 定位证据。
4. 由于未运行 Rust/Flutter 编译或 Android 实机回归，不保证本轮能直接产出可以连接的 APK。

## 建议开发环境与构建

上游 `Cargo.toml` 声明 Rust **1.97.1**；Flutter `pubspec.yaml` 声明 Dart **^3.12.2**；官方 CI 使用 Android NDK **29.0.14206865**。检查开发电脑实际 Flutter/SDK 版本与上游 `.github/workflows/build.yml` 一致。

参考上游脚本，在配置好 Android SDK、NDK、Rust、Flutter 后，使用 Windows PowerShell 运行：

```powershell
# 仓库根目录，按 upstream 0.3.5 的编译方式先得到 Android JNI 动态库
./tool/build_android_rust.ps1 -AbiFilter arm64-v8a -CargoAction build

cd apps/usque_gui
flutter pub get --enforce-lockfile
flutter analyze --no-pub
flutter test test/xehn_gate_policy_test.dart --no-pub

# 与旧版 XEHN 和官方 Usque 并存，不覆盖它们已安装的签名版本
$env:USQUE_ANDROID_APPLICATION_ID = 'com.xehn.client.v2'
flutter build apk --debug --target-platform android-arm64 --no-pub
```

如需发行版，必须沿用上游 Release 签名/`--split-debug-info` 构建策略及 Android APK 验证脚本，并使用你自己的签名证书。不要把 CI 的临时调试证书当作正式发行签名。

## 手机验收清单

- 5G、Wi-Fi 分别测 Usque 官方原版与 XEHN 2.0 的 WARP 连接时间，比较首连和二次连接。
- 选择美国，在 VPN Gate 页点击 **XEHN 智能优选**，确认加载最多 200 条美国节点，不应混入 JP；应用后再连接。
- 连接后使用独立 IP/ASN 检查实际出口的国家和住宅/机房类型；无证据时不能标为家宽。
- 中继连接失败、隧道重连、手机切网、后台运行、屏幕锁定后重连，检查是否有直连泄漏。需要严密阻断时启用 Android 系统始终开启 VPN + 阻止不使用 VPN 的连接。
- 测试账号与会话持久化；对比连续连接时延、DNS 解析与流量状态。用户的 XEHN Windows 截图显示 WireGuard 已连接、约 11ms 延迟，但这不是 Android 首连耗时的测量值。

## 许可和来源

上游 `LICENSE.md` 为 MIT；原有第三方组件及 `assets/licenses/` 已保留。
XEHN 自定义节点规则作为新增代码；公开发布时仍必须保留上游署名、许可通知以及各第三方声明。
