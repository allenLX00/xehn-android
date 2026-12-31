# XEHN Android R15 — proxy-fix v2 源码说明

基线：XEHN Android R15（`2.0.0+32`，commit `234e9ba`）。
本包在 R15 上合入自定义出口（WARP 前置 → HTTP/SOCKS5 代理）的 proxy-fix v1 + v2，
UI 尚未改动，便于下一步替换 PopVPN 风格界面。

## 包含的修复

- 远端代理 IPv6 目标：TUN 桥在代理接受 CONNECT 后才向应用释放 SYN-ACK，
  代理拒绝时应用可回退 IPv4。
- 远端代理 DNS：Resolver 为远端 HTTP/SOCKS5 出口使用 12 秒 DNS 预算；
  经代理的 DoH 首次尝试 8 秒、备用 4 秒；TCP DNS 每候选 6 秒。
- Auto DNS：DoH 失败后回退到经出口的 TCP DNS（IPv4 解析器）；显式 DoH 保持 DoH-only。
- 缓存/诊断：相关测试与 `docs/CHAIN_PROXY.md` 同步更新。

## 版本与构建

- 应用版本 `2.0.0+32`，versionCode 32000，仅 arm64-v8a。
- 测试分支 `fix/android-r15-proxy-connect`，远端提交 `36da0d9`（本地 `17f90a5`）。
- GitHub Actions run `52954406013`：Clippy、28 项 DNS/CONNECT/TUN 回归测试、
  测试 APK 构建全部通过。
- 测试 APK：`XEHN-Android-r15-proxy-test-v2-arm64-v8a.apk`
  SHA-256 `1c7f6dc8a1b02e2d8c39c62b4d10a9fc17f8b754ae9c20a2641fda925b905b39`。
- 说明：本包是 R15 的修复版，不是基于上游 usque-app v0.4.1 的 R16 全量重构；
  真机自定义出口验收需在手机连接后完成。
