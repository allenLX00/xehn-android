# XEHN 2.0 M6 开发候选版 — Muse 编译及继续开发交接

## 0. 基线与诚实状态（先读）
本包是完整 Usque 0.3.5 工程，以 `XEHN2_M5_R2_Auto_Pick_Build_Package.zip` 为基线，应用此前 `XEHN_M5_R3_Official_Live_R2.patch` 后进行 M6 修改。用户本地已经编译过的 R3 工程没有上传，故本包不含其独有的编译修正。若本地有该工程，可先比较两边差异并移植必要编译修正，不能无审查覆盖稳定代码。原 M5 文档是历史参考，以本文为准。

本包是完整源码树，**不是已编译/实机验证的 M6 正式版**。已写入官方实时 API、WARP 路径 TCP 探测及节点页优选并应用；首页全自动连接、失败后自动轮换、强制最终出口国家验证及长期守护仍须完成。详见 `XEHN_M6_STATUS_ZH.md`。本次无 cargo/rustc/flutter/dart/Gradle/Android SDK 工具链，未运行 Rust、Flutter、Kotlin 测试，也无 APK。新增 Rust/Dart/Kotlin 测试需要在 Muse 实际执行。

## 1. Muse 上传限制
把 `XEHN_M6_Muse_Part1.zip` 和 `XEHN_M6_Muse_Part2.zip` 上传到同一工作会话，两个均为独立标准 ZIP，解压到同一目录，最终得到 `usque-app-0.3.5/`。二者文件路径不重复。亦可使用未拆分的完整 ZIP（若平台允许）。不要把两个 ZIP 二进制拼接。

Linux 示例：
```bash
mkdir -p ~/xehn-m6
unzip -q XEHN_M6_Muse_Part1.zip -d ~/xehn-m6
unzip -q XEHN_M6_Muse_Part2.zip -d ~/xehn-m6
cd ~/xehn-m6/usque-app-0.3.5
python3 tool/check_openvpn_sources.py
```
所有命令在终端实际运行，保留退出码和日志。禁止只输出计划、伪造 APK、使用旧 so、删除失败测试或绕开安全校验。

## 2. 环境准备
以本工程实际锁文件、CI 和 `XEHN_M5_BUILD_ZH.md` 工具链章节为准：Flutter 3.44.7（commit `84fc5cbb223bc12f83d65b647ff8a56caf779ffd`）、Rust 1.97.1、JDK 17、Android SDK 36 / build-tools 36.0.0、NDK 29.0.14206865、CMake 3.22.1、Gradle wrapper 9.5.1 / AGP 9.1.1 / Kotlin 2.4.21；这些是工程锁定值，不代表当前执行环境已有它们。需要联网安装依赖、Git、Python 3、PowerShell 7（Gradle 使用原生 Rust 构建脚本）。建议 x86_64 Linux 或 Windows 开发机，16GB 内存、至少 50GB 可用盘。若 Muse 只能操作 Android 本机而无完整工具链，则使用其远程 Linux/SSH 环境，不要尝试以 ARM 手机直接替代 Android SDK 主机构建。

Linux 准备好 Flutter、JDK、Android command line tools、rustup、pwsh 后：
```bash
export ANDROID_SDK_ROOT="$HOME/Android/Sdk"  # 修改成实际安装路径
export ANDROID_HOME="$ANDROID_SDK_ROOT"
export PATH="$ANDROID_SDK_ROOT/cmdline-tools/latest/bin:$ANDROID_SDK_ROOT/platform-tools:$PATH"
flutter --version --machine
flutter doctor -v
java -version
pwsh --version
rustup toolchain install 1.97.1 --profile minimal --component rustfmt --component clippy
rustup target add --toolchain 1.97.1 aarch64-linux-android
sdkmanager --licenses
sdkmanager 'platform-tools' 'platforms;android-36' 'build-tools;36.0.0' 'ndk;29.0.14206865' 'cmake;3.22.1'
export RUSTUP_TOOLCHAIN=1.97.1
export USQUE_ANDROID_ABI=arm64-v8a
export USQUE_ANDROID_APPLICATION_ID=com.xehn.client.m5
```
若工具路径不符，使用实际路径；若 pin 版本不可下载，保留错误并核对项目 CI，不能擅自删除锁文件。包名暂保留 com.xehn.client.m5 以尽量延续本地测试版；是否能覆盖安装还取决于本地 R3 的真实包名、versionCode 和签名。上游版本号仍保留 0.3.5+31；M6 是开发交付标识，不是已更改的 APK versionName。

## 3. 先做完整编译回归
必须先读 `XEHN_M6_STATUS_ZH.md`，重点检查已修改跨语言接口。执行：
```bash
python3 tool/check_openvpn_sources.py
python3 -m unittest discover -s tool -p test_verify_android_apk.py -v
python3 -m unittest discover -s tool -p test_android_symbol_reuse.py -v
python3 -m unittest discover -s tool -p test_check_openvpn_sources.py -v
cargo fmt --all -- --check
cargo test -p usque-core --locked vpngate
# 若当前主机支持该 crate 的 host tests：
cargo test -p usque-android --locked m6_probe_tests
pwsh -NoProfile -File tool/build_xehn_android.ps1 -Format
```
新代码尚未经真实格式化工具运行。若格式检查失败，先运行 `cargo fmt --all`，审阅差异；不得误以为静态检查通过。若 Linux `python` 命令缺失，用系统正常的 Python 3 别名/解释器或修订脚本，记录更改。Rust 新代码必须满足 Android arm64 clippy/编译检查。若脚本失败，按旧编译文档的手动命令分阶段执行：
```bash
pwsh -NoProfile -File tool/build_android_rust.ps1 -AbiFilter arm64-v8a -CargoAction clippy
cd apps/usque_gui
flutter pub get --enforce-lockfile
dart format lib test
flutter analyze --no-pub
flutter test --no-pub test/xehn_gate_policy_test.dart test/xehn_gate_diagnostics_test.dart test/xehn_isp_classifier_test.dart test/xehn_transport_modes_test.dart
flutter test --no-pub --exclude-tags golden
flutter build apk --debug --config-only --no-pub --target-platform android-arm64
cd android
chmod +x gradlew
./gradlew --no-daemon :app:ktlintCheck
./gradlew --no-daemon :app:testDebugUnitTest :app:lintDebug
cd ..
flutter build apk --debug --no-pub --target-platform android-arm64
sha256sum build/app/outputs/flutter-apk/app-debug.apk
```
Windows 使用 `gradlew.bat` 和原 PowerShell 脚本。golden 单独运行并人工审阅有意变化，不得批量接受全部差异。实际 Debug APK 输出 `apps/usque_gui/build/app/outputs/flutter-apk/app-debug.apk`。先验证 ARM64 的 libusque_android.so、libflutter.so 等实际产物和 APK 签名，debug 无 AOT libapp.so 可能正常。Release 只在本地掌握签名条件时生成，不上传正式签名私钥到 Muse。

## 4. 第一优先验收：官方节点列表
1. 使用此前验证可用的原版 Usque 同一手机、同一网络作对照。XEHN 不开启二级出口，先连接 Auto/H3/H2 WARP，确认实际可访问 HTTPS。
2. 节点页选择日本，点击刷新。检查 `adb logcat -s XEHN-VPNGate`，Rust 日志与 UI 目录诊断。应请求 `https://www.vpngate.net/api/iphone/` 经 WARP 控制路径；禁止物理 HTTP 直连，禁止自动下载 GitHub 镜像。若暂未连接且平台策略允许，使用原生 headless WARP；禁止绕过 Android lockdown。若 headless 未就绪，提示先连接 WARP。
3. 列表应显示真实抓取时间、国家数与节点数；官方返回的瞬时在线状态不保证每个节点当前可用。若抓取失败，保留缓存并标记旧数据，绝不能伪造采集时间或把镜像当实时数据。手动刷新必须重新请求官方。30 秒 UI 预算、约 28 秒 native 取消预算；解析/文件 I/O/清理还需实测边界。无无限加载。
4. 官方 CSV 含无效/UDP-only/不兼容条目时，逐条校验；仅原生 OpenVPN 安全校验通过的 TCP profile 进入候选。严禁为增加节点量而放松证书校验、执行任意 OpenVPN 指令或信任任意远端地址。当前原生 TCP-only 是已知兼容性限制。验证完整 HTTP 200、CSV header、结束标记、Base64 profile、IP 与真实端口。记录失败原因，不记录私钥、原始配置或认证秘密。
5. 先国家筛选，最多 200；JP 默认，US 单独验证。若原版可取而本版不能取，先定位 DNS/TLS/HTTP/CSV 校验/IPC，而不是继续扩展协议。注意官方查询时间不是节点上线时间。

## 5. 第二优先验收：真实路线优选和连接
1. WARP 已连接后，进入节点页并刷新近期官方目录（自动优选要求抓取时间不超过 5 分钟，拒绝 failed/cancelled 或镜像）。一键实测优选最多 16 个唯一 TCP 端点，分两批 8 路，单节点 3 秒。Rust 从官方目录根据 ID/hash 重新校验，使用 `InternalNetwork` 的基础 WARP handle，不通过最终 OpenVPN 或物理网络。测试切换国家、退出页面、目录变化，旧结果不可污染新结果。
2. 测速只是 TCP 建连耗时，既非 ICMP ping，亦非 OpenVPN 握手、完整数据面 RTT 或下载速度。ISP/ASN 查询为独立可选步骤（第三方服务可限额），只标识疑似家宽；未识别为未知，机房候补。16 条中只展示本次测到的真实可达项，不凑数；同一类别和失败优先级下低延迟优先。
3. 点击“一键实测优选”只选节点；点击新增“优选并应用”自动进入原生 prepare/save 热应用路径，前提是 WARP 已连接。原生 HotVpnGate 正常替换可复用 WARP；替换失败原实现会清理整条连接。不能承诺在失败时一定保留 WARP。检查真实 OpenVPN 握手和出口 IP，确认国家一致；现有 UI 仅显示匹配/不匹配，不是最终国家强制阻断。
4. 实测数据记录：WARP 到 ready、官方目录、TCP 并发、ISP、OpenVPN 握手、真实 HTTPS/DNS、出口 IP/国家、下载速度。当前尚未实现首页无条件一键完成全部流程、自动握手重试、下载测速与后台守护；不得报告已完成。禁止把 TCP 可达误当成 VPN 已连接。

## 6. 接着实现 M6-R2/R3（不能只写建议）
在第一优先验收通过后，以本源码为基础完成以下缺口。不能在列表仍失败的情况下继续叠加功能。若 Muse 没有实体手机，完成编译与可运行的测试并标明实机待测。
- 连接调度器由 Android 服务/native 持有而非页面临时状态：先验证 WARP，刷新官方，按国家选 16 条，测 TCP，再按排序验证少量候选的真实握手、DNS、HTTPS、最终出口。使用单一 connection intent/epoch 和绝对 deadline（完整流程目标 90–120 秒），取消时清理资源。
- 原生 `replace_gate_before` 可复用基础隧道，但 Android 失败路径 `fail_gate` 取消整个连接。不要通过忽略该失败或直接置 connected 达到假轮换。先验证候选级失败隔离能力；若安全地维持 WARP 不可行，则调用已支持的原生重连路径。避免并行创建多个 VpnService；若原生允许无前端隔离验证，则可小并发（最多 2–3）；否则限时串行，AUTH_FAILED 立即跳过，配置/证书问题不要重试。
- 国家硬限制必须延伸至最终真实公网出口、IPv4/IPv6 与 DNS 防泄漏验证；核实 Usque 内部 exit probe 是否在流量放行之前可执行，必要时增加明确的 native admission gate。保持 WARP 控制流量与用户最终流量分离。无符合节点时 fail closed，不允许用户流量自动从 WARP 或物理网络出站。国家验证失败不能只显示 UI 警告就算完成。
- 分离 WARP 端点失败与 relay 失败记录；短暂网络故障不直接记为节点失败。快速重连只复用已验证的组合/配置，并重新验证；不把旧缓存显示为实时数据。连接后轻量吞吐验证，后台定时检查、连续失败才恢复；Wi-Fi/5G 切换重新验证路径，限制电量/流量开销。
- 不增加 WG/AWG/GOOL/MASQUE-MM 基础模式，保留已存在的 Auto/H3/H2 与原生安全机制；不得修改正式签名。

## 7. 最终交付
交付实际编译出的 ARM64 Debug APK、完整修复源码（Muse 上传/下载有大小限制可拆包）、SHA256、实际执行的测试与编译日志、手机验收结果、修改记录和未实现清单。若无实体手机明确说明；若无法完成编译保留错误、工具版本和已修复源码，不得虚构成功。
