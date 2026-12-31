<p align="center">
  <img src="assets/branding/vora-logo.png" alt="VORA Logo" width="120">
</p>

<h1 align="center">VORA</h1>

<p align="center">
  <strong>Two hops, zero friction.</strong><br>
  纯净两跳，瞬息直达。
</p>

<p align="center">
  <a href="README.md">English</a> · 简体中文
</p>

<p align="center">
  <img alt="Release vora-r15" src="https://img.shields.io/badge/release-vora--r15-FF4D3D?style=for-the-badge">
  <img alt="Android arm64-v8a" src="https://img.shields.io/badge/platform-Android%20arm64--v8a-FF7A00?style=for-the-badge">
  <img alt="Version 2.0.0+33" src="https://img.shields.io/badge/version-2.0.0%2B33-09090B?style=for-the-badge">
  <a href="LICENSE.md"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-FF4D3D?style=for-the-badge"></a>
</p>

<p align="center">
  <sub>独立项目，与 Cloudflare, Inc. 无隶属、赞助或背书关系。</sub>
</p>

---

## VORA 是什么？

**VORA** 是面向 Android 的 VORA 两跳网络客户端：Android `VpnService` 内运行原生
Rust **MASQUE / WARP** 引擎，界面使用 Flutter，并把**自定义出口**作为一等能力：

```
Android 应用 → VpnService / TUN → WARP 前置（MASQUE H3/H2）→ HTTP / SOCKS5 自定义出口 → Internet
```

WARP 前置与最终出口是分开的两跳。VORA 在本机维护私有的 WARP 连接，再把流量转发到
你选择的远程出口，支持代理认证、TCP 转发验证、隧道内 DNS，以及远端代理拒绝 IPv6
目标时的 IPv4 回退。

当前版本基于 **R15 proxy-fix v2** 代码库，并加入 VORA 品牌与 UI 更新；底层沿用
usque-app 的原生 Rust 引擎与 Flutter 界面，保留原有包名和配置契约以保持兼容。

## 为什么叫 VORA？

这个名字并不是刻意编造的故事，而是从好念、好记以及软件本身的技术结构里长出来的：

1. **告别拗口，一秒读准。** XEHN 在中英文里都不太好直接念出口；**VORA**
   （读作 `/ˈvɔːrə/`）只有两个开音节 VO-RA，中英文都能一秒读准，也贴合 Linear、
   Raycast、Warp 这类现代独立工具的命名节奏，在 GitHub 开源生态和三端桌面上辨识度更高。

2. **名字里的两层产品隐喻。**
   - **V — Vector / Velocity**：矢量定向路由与极速直达，对应本客户端
     「本机 → WARP / AWG / MASQUE → 自定义落地」的两跳链路。
   - **ORA**：源自拉丁词根 *ōra*（彼岸、出口岸线）与 *aura*（纯净度），呼应首页世界地图
     高亮“彼岸落地国”以及 IPPure 出口纯净度检测的核心能力。
   - 合起来就是这句定位：**Two hops, zero friction.（纯净两跳，瞬息直达。）**

3. **珊瑚红 Squircle + 极简 V 的视觉逻辑。**
   一笔画出两跳拓扑：字母 **V** 的左斜杠下探到中继顶点（WARP 中继），再折向右上直抵
   终点（落地出口），形状本身就是软件的链路结构。高对比珊瑚红（`#FF4D3D → #FF7A00`）
   配深邃曜黑（`#09090B`），避开同类软件常见的“蓝紫绿盾牌”撞脸；缩到 16×16 托盘、
   菜单栏或 Android 桌面图标时也能一眼认出。

## 品牌色板

| Token | 深色 | 浅色 |
| --- | --- | --- |
| 画布 Canvas | `#09090B` | `#FFFFFF` |
| 表面 Surface | `#111114` | `#F4F4F5` |
| 分割线 Hairline | `#27272A` | `#E4E4E7` |
| 主强调色 Primary | `#FF4D3D`（珊瑚红） | `#E63928` |
| 暖强调色 Warm | `#FF7A00` | `#FF7A00` |
| 成功 Success | `#22C55E` | `#16A34A` |

Logo 为珊瑚红到暖橙渐变的 Squircle 圆角方形，中间是纯白几何 **V** 标；主题跟随系统
浅色/深色自动切换。

## 运行界面

<p align="center">
  <img src="assets/screenshots/vora-android-home.png" alt="VORA Android 首页" width="260">
  &nbsp;&nbsp;
  <img src="assets/screenshots/vora-android-chain.png" alt="VORA Android 链式代理 / 自定义出口" width="260">
  &nbsp;&nbsp;
  <img src="assets/screenshots/vora-android-settings.png" alt="VORA Android 设置" width="260">
</p>

<p align="center">
  <sub>VORA 主题运行界面：首页 · 链式代理 / 自定义出口 · 设置。基于 Android 实机布局渲染，流量与出口数据为示例数据。</sub>
</p>

| 界面 | 内容 |
| --- | --- |
| **首页** | 实时连接环、`WARP → HTTP` 链路卡片、出口国家/IP、实时吞吐图与四栏 Android 导航 |
| **自定义出口** | WARP 前置 → 远程 HTTP/SOCKS5 出口、`TCP 转发：已验证`、已保存配置、DNS 模式与重新连接 |
| **设置** | Kill Switch、始终开启 VPN 指引、高级网络设置、分流设置、分应用代理与诊断 |

## 核心特性

### 真正跑通的自定义出口

- **WARP 前置 + 远程 HTTP/SOCKS5 出口**：远端代理连接始终通过 WARP underlay 拨出，
  不存在本机网络直连远端代理的路径。
- **认证与验证**：支持 HTTP Basic 与 SOCKS5 用户名/密码认证，明确显示
  `TCP 转发：已验证`、出口 IP 与吞吐验证。
- **跨两跳仍然可靠的 DNS（proxy-fix v2）**：
  - 远端代理出口的 DNS 预算从 4 秒扩展到 **12 秒**；
  - 经代理的 DoH 首次尝试 **8 秒**、备用 4 秒；
  - `Auto` 模式下 DoH 失败自动回退到经出口的 **TCP DNS（IPv4 解析器 `1.1.1.1` / `1.0.0.1`）**；
  - 显式选择 `加密 DNS · Cloudflare` 时仍保持 DoH-only，不静默降级为明文。
- **IPv6 目标处理**：远端 HTTP/SOCKS5 出口下，TUN 桥等代理接受 IPv6 `CONNECT` 后才
  向应用释放本地 SYN-ACK；代理拒绝时应用可回退 IPv4，而不是卡死。
- **DNS 模式**：`自动`（DoH + TCP 回退）、`加密 DNS · Cloudflare`（仅 DoH）、
  `TCP DNS`（可自定义 IPv4 DNS 服务器）。
- **低速重试规划**：R15 保留 512 KiB 出口探测；384 KB/s 低速重试（最多 3 次、选最快
  WARP 前置）属于后续 R16 移植项，尚未在本版 UI 中提供。

### VPN Gate 智能选点

- 官方 VPN Gate 目录优先，目录 3 小时时效，按 IP/TCP 端口去重，候选池有界。
- 严格出口质量门禁：IPPure 住宅且非广播、IPPure 分数低于 10、FFRaud 分数不高于 10、
  IPure 明确风险否决、Ping0 共享上限不超过 10；缺测重试一次仍无法确认即拒绝，不做猜测。
- **150 KiB/s** 出口速度下限、慢速候选轮换、近期成功中继预留预筛名额。
- WARP 多流聚合吞吐估计（4 条并发流，单流中位数 × 流数），速度报告更接近真实容量。

### 不止一种出口

- **VPN Gate**（WARP underlay 上的 OpenVPN）、**HTTP / SOCKS5** 远程代理、**OpenVPN**、
  **WireGuard**、**Proton VPN**、**Psiphon** 与 WARP WireGuard 配置。
- **链式代理**页面选择经 WARP 到达的最终出口；保存的配置使用 Android Keystore
  绑定的加密存储。
- 本地 **SOCKS5（127.0.0.1:1080）** 与 **HTTP（127.0.0.1:8080）** 前端与 VPN 共用
  同一会话；直连规则、分应用代理继续生效。

### 路由、DNS 与隐私

- 针对域名、CIDR、国家/地区的 DIRECT / REJECT / PROXY 规则、Ads 规则与分应用代理。
- WARP 与直连规则均支持加密 DNS（DoH / DoT），隧道内私有 DNS。
- Kill Switch、始终开启 VPN 指引；无统计上报，诊断仅在本地生成并脱敏。
- 支持 Android 快捷设置磁贴、电视/遥控器导航；21 种语言，跟随系统浅色/深色主题。

## 下载安装

GitHub Release：

**https://github.com/allenLX00/xehn-android/releases/tag/vora-r15**

- APK：`VORA-Android-vora-r15-arm64-v8a.apk`（以 Release 页面实际资产名为准），仅支持 `arm64-v8a`。
- 版本：`2.0.0+33`（versionCode `33000`）。
- 包名：`io.github.georgexie2333.usque`（保持兼容）。
- APK 使用 **CI 临时构建密钥**签名，不是正式发布密钥；如已安装使用不同签名的旧版本，
  需要先卸载旧版再安装 VORA。

## 从源码构建

依赖：Flutter `3.44.7`（固定 commit）、Rust `1.97.1`、Java 17、Android SDK 36、
build-tools `36.0.0`、NDK `29.0.14206865`、CMake `3.22.1`。

```bash
cd apps/usque_gui
flutter pub get --enforce-lockfile
flutter build apk --release --target-platform android-arm64 --no-pub
```

Android Gradle 配置通过 `ndk.abiFilters` 固定了 `arm64-v8a`，**不要**再加
`--split-per-abi`（AGP 会因 splits 与 `ndk.abiFilters` 冲突而失败）。单目标构建产出
`app-release.apk`，versionCode 为 `33 * 1000 = 33000`。

仓库内的 `.github/workflows/android-release.yml` 会在推送到 `main` 时自动完成构建、
校验（ABI、`libusque_android.so`、无调试产物/`.debug_info`、`apksigner` v2）并发布
`vora-r15` Release 与 `SHA256SUMS.txt`。

## 使用自定义出口

1. 打开 **代理 → 链式代理**，开启 **启用链式代理**。
2. 在 **出口来源** 选择 **HTTP** 或 **SOCKS5**。
3. 点击 **添加代理**，填写：
   - **名称**：任意标签，例如 `us-exit`
   - **服务器 / 端口**：远端代理地址，例如 `204.143.92.11` / `6093`
   - **用户名 / 密码**：需要认证时打开开关并填写
   - **DNS**：`自动`（DoH + TCP 回退）、`加密 DNS · Cloudflare`（仅 DoH），或
     `TCP DNS`（可填写 `1.1.1.1` 等 IPv4 DNS）
4. 点击 **保存并选用**，再点击 **应用并重新连接**。
5. 等待页面显示 **TCP 转发：已验证**，首页出现出口 IP 即表示链路建立。

> 远端代理始终经 WARP 前置拨出，两跳都必须可达；如果远端代理本身无响应或超时，
> 客户端无法修复该代理服务器。

## 仓库结构

```
apps/usque_gui/              Flutter 界面、Android/Kotlin 宿主、图标与资源
crates/usque-core/           共享配置、VPN Gate 目录、测速门禁
crates/usque-transport/      MASQUE/WARP、代理出口、DNS、TUN 桥
crates/usque-android/        Android JNI 运行时、VPN Gate 选点、链式出口
crates/usque-engine/         桌面/CLI 引擎（共享核心）
assets/branding/             VORA Logo 与图标
assets/screenshots/          VORA 运行界面预览
docs/                        链式代理、路由、验证与发布文档
tool/                        构建与 APK 校验脚本
.github/workflows/           云端构建与代理回归测试工作流
```

## 相关文档

- [VORA Android R15 发布说明](VORA_ANDROID_R15_RELEASE_NOTES.md)
- [R15 proxy-fix v2 说明](XEHN_ANDROID_R15_PROXY_FIX_V2_NOTES.md)
- [链式代理设计与 DNS 时序](docs/CHAIN_PROXY.md)
- [R15 基线发布说明](XEHN_ANDROID_R15_RELEASE_NOTES.md)

## 隐私与边界

- 无统计、无遥测上报；诊断仅保存在本地并脱敏。
- VPN Gate 是志愿者网络，可用性、速度与出口质量随时间、地区变化；当测量源（如 Ping0）
  不可用时，严格门禁可能拒绝全部候选。
- HTTP 代理出口仅支持 TCP，UDP 在该出口下显示为不可用。
- 自定义出口的可靠性取决于远端代理本身，正式使用前请先实测。

## 致谢与许可

VORA Android 基于 GeorgeXie2333 及贡献者的开源 **usque-app** 引擎与界面谱系，叠加
XEHN Android R15 增强（VPN Gate 质量门禁、官方目录、WARP 速度记忆、proxy-fix）以及
VORA 品牌与 UI 重构。项目采用 MIT License，见 [LICENSE.md](LICENSE.md)。
Cloudflare、WARP 及相关商标归 Cloudflare, Inc. 所有；本项目独立，与 Cloudflare 无隶属或背书关系。
