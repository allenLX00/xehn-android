# M5-R1 复核及测试记录

## 结论

本包基于用户提供的 `XEHN2_Usque_0.3.5_M5_Android_Transport_Source.zip` 原样展开后复核修改。保留 Usque 0.3.5 连接内核、全部依赖锁文件和 vendored 原生源码。R1 是编译前修正版，**不是已编译或已通过真机测试的发布版**。

## 本次修正

| 项目 | 修改内容 |
|---|---|
| Android 桥接 | `VpnGateFields.kt` 原字段过滤丢掉 Rust `tcp_probe_port`，导致 Flutter 不能取得节点测速端口。现显式放行 1–65535 的整数端口，不开放配置/证书等秘密字段。Flutter 解析同步严格校验。新增 Kotlin 与 Dart 回归测试。 |
| Dart 条件语法 | 将节点 ISP 展示中的布尔判断与 if-case 模式拆开，避免字符串被当成布尔值；明确列表索引类型及 Map 泛型。 |
| 测速竞态 | 防止自动优选与手动测速同时运行；国家/列表范围切换、后台恢复及控制器更换时结束旧任务状态并重置 TCP 结果；旧 TCP 异步回调不得污染新一轮。自动选择过程中核对账户、连接意图及国家。 |
| 测速边界 | 手动 TCP 探测实际使用 8 并发，跳过无有效端口的候选；IP 查询保持小批量；非正数延迟不参与实测优选；对废弃 192.88.99.0/24 网段拒绝探测。 |
| 国家与分页 | 默认日本；切换收藏不重置所选国家；保存时优先核对当前指定国家；安卓列表分页最多显示 200 条；自动排序按国家过滤。 |
| UI 范围 | M5 新增传输选择卡仅在安卓紧凑首页展示；基础协议不伪装成已实现的 WG/AWG/GOOL。 |
| 旧测试断言 | 原 app widget 测试仍要求旧 Usque 字样和旧图标，调整为源码已经实现的 XEHN 品牌和对应 XehnMark；保留原有布局及异常检查。旧 golden 仍需实机/本地人工审阅。 |
| 交付 | 新增中文编译交接文档、可分阶段停止的 PowerShell 7 构建辅助脚本及本报告。 |

## 实际执行且通过

| 检查/命令 | 结果 |
|---|---|
| `python -m unittest discover -s tool -p test_verify_android_apk.py -v` | 10/10 通过；验证 APK 校验器自身的合成测试，不是实际 APK |
| `python -m unittest discover -s tool -p test_android_symbol_reuse.py -v` | 3/3 通过；模拟编译器脚本测试 |
| `python -m unittest discover -s tool -p test_check_openvpn_sources.py -v` | 2/2 通过 |
| `python tool/check_openvpn_sources.py` | 通过：5 个原生源码锁及许可证声明 |
| Android XML | 34 个文件解析通过 |
| Cargo.toml / Cargo.lock / rust-toolchain.toml | 3 个 TOML 文件解析通过 |
| pubspec.yaml / pubspec.lock | YAML 解析通过；21 项声明资源/字体路径存在 |
| Rust → Kotlin → Dart 端口字段 | 静态接口一致性检查通过，不代表 JNI 运行通过 |
| 原 M5 ZIP | CRC 检查通过；全部原文件保留 |

以上 15 项 Python 单测实际执行并通过。原始输出收录于 `XEHN_M5_LOCAL_TEST_LOG.txt`。没有将静态检查或 Python 构建工具测试计作 Flutter/Rust/Kotlin 单测。

## 当前环境未执行

缺 Flutter、Dart、Rust/Cargo、Android SDK/NDK 和 PowerShell，只有 JDK 21（上游使用 17）等通用工具。因此未运行 Dart format、Flutter analyze、Flutter 单元/widget/golden 测试、Rust 编译/单测/Clippy、Kotlin/Gradle 单测/ktlint/lint、辅助脚本本身、APK 编译与签名、手机 VPN 测试。不能保证编译无错误；本地 AI 必须按 `XEHN_M5_BUILD_ZH.md` 逐项通过后交付。无 APK 附件。

## 产品限制与风险

- Auto/H3/H2 为真正可选择的 MASQUE 传输；WG/AWG/GOOL 基础连接尚未实现。默认日本仅指节点页，VPN Gate 仍须应用并启用。不是全协议自动回退。
- 仅手机 TCP 连接延迟，不是 OpenVPN 握手、下载测速，也不保证测速必经将来同一路径。当前系统已有 VPN 时，Socket 可能经它转发。没有接入系统网络变化监听；界面恢复/主动重测可清除旧结果，仍需实际切网测试。
- 家宽分类是 ISP/ASN 候选判断，可能误判；外部 API 有配额，节点 IP 会发给服务商。没有验证纯净度。实际出口国家/ASN 的强校验与全局失败自动重试未完成。国家限制目前是节点选择层。
- 200 条是当前筛选/分页上限，不等于全部都实测；自动选取至多 24 条，手动每次最多 12 条。目录本身的原始分数排序仍可能影响候选入围。真实端口只用于 TCP 候选；Usque 0.3.5 的 VPN Gate 基础支持以 TCP 为准，UDP 不保证可手动连通。
- 本地 AI 若修正编译错误，须记录具体修改，保留原生安全检查及锁文件，不通过删除测试或跳过签名来制造通过结果。所有升级使用同一专用包名和签名，避免覆盖原版 Usque。
