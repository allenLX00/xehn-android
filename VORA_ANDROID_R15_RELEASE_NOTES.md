# VORA Android R15 — VORA 品牌与 UI 重构

基线：XEHN Android R15 proxy-fix v2（`2.0.0+32`，含自定义出口 IPv6 与远端 DNS 修复）。
本版按 `VORA_DSH_HANDOFF.md` 合入 VORA 品牌资产与 UI 改动，后端内核、协议栈、
配置目录、IPC/WebView 桥接、Android 包名 `io.github.georgexie2333.usque` 与
`pubspec.lock` 均保持不变。

## UI 与品牌改动

- `lib/core/usque_theme.dart`：VORA 双模式色板。深色 `#09090B` / `#111114` /
  `#27272A`，强调色珊瑚红 `#FF4D3D`、暖橙 `#FF8A00`、成功 `#22C55E`；
  浅色 `#FFFFFF` / `#F4F4F5` / `#E4E4E7`、珊瑚红 `#E63928`，跟随系统切换。
- `lib/widgets/xehn_mark.dart`：重写为纯矢量 `CustomPainter` 绘制的 VORA
  珊瑚红 Squircle `V` 标（保留 `XehnMark` 类名兼容调用方）。
- `lib/widgets/home/home_phone.dart`、`lib/screens/shell_screen.dart`、
  `lib/screens/about_screen.dart`：用户可见品牌名更新为 `VORA`。
- `android/app/src/main/AndroidManifest.xml`：`android:label="VORA"`，
  包名、Service/Intent 配置不变。
- `android/app/src/main/res/values/colors.xml`：自适应图标背景改为 `#FF4D3D`。
- 图标全量替换：`assets/branding/usque-ui-icon{,-dark}.png`、各密度
  `mipmap-*/ic_launcher_foreground.png`、`ic_launcher_monochrome.png`、
  `drawable-*/ic_stat_usque.png`。

## 同时包含的自定义出口修复（proxy-fix v2）

- 远端 HTTP/SOCKS5 出口的 IPv6 目标在代理接受后才释放 SYN-ACK，代理拒绝时可回退 IPv4。
- 远端代理 DNS 预算 12 秒；经代理 DoH 首次 8 秒/备用 4 秒；Auto 模式 DoH 失败回退
  TCP DNS（IPv4 解析器），显式 DoH 保持 DoH-only。
- 相关 `docs/CHAIN_PROXY.md` 与 Rust 回归测试同步更新。

## 版本与发布

- 应用版本：`2.0.0+33`（versionCode `33000`），仅 arm64-v8a。
- Release tag：`vora-r15`；标题：`VORA Android R15`。
- 包名仍为 `io.github.georgexie2333.usque`；APK 使用 CI 临时构建密钥签名，
  不是正式发布密钥，仅适合测试安装。由于签名与旧 R15 发布不同，安装前可能需卸载旧版。
- 本机未执行 Flutter/Gradle 编译，构建与 APK 校验由 GitHub Actions 完成。
