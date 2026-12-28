# XEHN Android R15 — 对齐 Windows v4.6.14

基线：XEHN Android R14（`cb0c9e5`）。本版把 Windows v4.6.10–v4.6.14 中
可移植到 Android 原生 Rust/Flutter 架构的改动落到 Android，并保持 R14 的
严格出口质量门禁（IPPure / FFRaud / IPure / Ping0）不变。

## 1. WARP 多流聚合测速口径（Windows v4.6.14）

- 纯 WARP（不含 VPN Gate / Psiphon 链、不含自定义出口）连接建立后，
  退出探测改为 **4 条并发 HTTPS 下载**，每条 256 KiB、总预算 20 秒，
  都走同一条隧道 BoringSSL 路径。
- 取各流实测字节率的**中位数**，再乘以并发流数，得到聚合吞吐估计，
  写入 `exit_measured_bps` 并以 `WARP 聚合下行实测 ≈ x.x Mbps` 记录日志。
  单流样本不再被当成整条 WARP 链路的容量。
- 任何一条流失败、超短或超时，整次测量记为未知，不静默按更少流数报值。
- 该数值只用于报告和诊断（慢速标记以 `WARP_MIN_BPS` 为参考），不会因为
  测速值主动断开隧道；隧道健康仍由原生健康监视器负责。

## 2. 近期成功中继预留预筛名额（Windows v4.6.10）

- `vpngate_admission.json` 新增 `successes`（节点 → 最近一次成功时间，
  2 小时 TTL、最多 500 条，旧文件缺字段按空加载）。
- 预筛每批 20 个名额中，在“最近成功节点”和“实测速度达标的前 5 个”之外，
  额外为近 2 小时在本机成功过的中继预留最多 3 个实测名额，即使其缓存速度
  低于 150 KiB/s 或属于机房类提示。
- 预留只决定先测谁；实时 TCP、FFraud/IPPure 预筛、OpenVPN 握手、完整数据面
  和严格出口质量门禁仍逐项执行。失败会从 `successes` 移除。

## 3. 缓存写入失败不再静默（Windows v4.6.14）

- `vpngate_admission.json` 写入、重命名、编码失败，以及
  `vpngate_speed_cache.json` 写入失败，现在都会记录 `tracing::warn!` 日志，
  便于判断是目录权限、占用还是存储异常。
- Android 侧缓存仍位于应用传入的 `cache_dir`；本机无 `WARP_CLIENT_HOME`
  概念，不引入 Windows 的便携目录环境变量。

## 4. Android 已有的对应能力（本次未重复实现）

- WARP 前置 + 自定义 HTTP/SOCKS5 代理出口：链代理（chain proxy）已支持，
  由 `proxy_exit.rs` 保证远端代理连接全部经 WARP underlay。
- 官方 VPN Gate 目录优先、3 小时目录时效、IP/TCP 端口去重：R13 已具备。
- 150 KiB/s 出口测速下限、慢速候选轮换与严格质量门禁：R14 已具备。
- Windows 托盘图标、Explorer/TEMP 目录兜底属于 Windows 平台专属逻辑，
  Android 由 VpnService 与应用缓存目录承担，不适用。

## 5. 版本与构建

- 应用版本：`2.0.0+32`（versionCode `32 * 1000 = 32000`，仅 arm64-v8a）。
- Release tag：`r15`；标题：`XEHN Android R15`。
- 仍需由 GitHub Actions 云端构建验证；本机不安装构建依赖、不执行编译型测试。
