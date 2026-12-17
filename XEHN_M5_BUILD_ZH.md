# XEHN 2.0 M5-R2 安卓编译交接文档

**交接对象：本地 AI / 开发机。** 以本 ZIP 内完整工程为唯一编译输入。基于 Usque 0.3.5 的 M5-R2 自动优选修正版，不再合并 M1–M4 或旧 Kotlin/Go XEHN。先取得可安装的 ARM64 debug APK，再按需要签名发布。不要声称尚未运行的测试通过。另读 `XEHN_M5_R2_AUTO_PICK_ZH.md` 与 `XEHN_M5_R2_TEST_LOG.txt`；原 R1 报告为历史记录。

## 1. 工程位置与不可改变的要求

- 根目录：解压后的 `usque-app-0.3.5/`，其中有 `Cargo.toml`、`Cargo.lock`、`tool/`、`third_party/`。Flutter 工程 `apps/usque_gui/`，安卓 Gradle 工程 `apps/usque_gui/android/`。
- JNI 构建入口：`tool/build_android_rust.ps1`，Gradle 会自动调用，生成 `apps/usque_gui/android/app/src/main/jniLibs/arm64-v8a/libusque_android.so`。不需要旧 XEHN 的 Go、mihomo、tun2socks，也不要执行旧版打包脚本。
- 保留 Usque 原生 Auto/H3/H2 传输和 VPN Gate OpenVPN 链路；WG/AWG/GOOL 基础隧道目前未接入，不能假装可用。日本默认是节点页默认筛选，**不是首次安装自动启用 VPN Gate**。选择节点后必须应用配置再连接。
- 节点先按国家筛选再取最多 200 条；自动优选默认最多 16 个不同 TCP 端点（政策允许上限 20），手机 TCP 实测 8 并发/3 秒；手动按钮每次最多 12 条；自动对实测可达节点中最多 12 个不同 IP 进行 ISP 查询（4 并发）；优选页仅展示本轮实测可达结果，自动选中第一名，仍需点击应用再连接；同一失败冷却与 IP 分类优先级内按实时延迟升序，历史成功仅为同延迟时参考；不以目录历史 RTT/速度作为手机实测排序依据。目录上游仍可能按自身分数排列候选；未扫描所有 200 条。家宽分类沿用 XEHN 的候选启发式，不是 IP 纯净度证明。
- 保留原生 VPN 配置、Kill Switch、原生签名校验和锁文件。不可为通过编译而屏蔽错误、删除测试、伪造 JNI 库、禁用签名校验、把未实现模式映射到 MASQUE 或静默切换国家。

## 2. 准备环境（Windows x64 优先，Linux x64 可按同样步骤）

依据本包 `.github/workflows/build.yml`、`CONTRIBUTING.md`、`rust-toolchain.toml`、Gradle wrapper 和 `pubspec.yaml` 锁定以下工具版本：

| 工具 | 版本/要求 |
|---|---|
| Flutter | 3.44.7；commit `84fc5cbb223bc12f83d65b647ff8a56caf779ffd` |
| Dart | 使用该 Flutter 内置版本，pubspec 要求 `^3.12.2` |
| Rust | 1.97.1；rustfmt、clippy；Android 目标 `aarch64-linux-android` |
| Java | JDK 17（上游 CI 使用 Temurin） |
| Android SDK | platform-tools，platforms;android-36，build-tools;36.0.0 |
| Android NDK | 29.0.14206865 |
| Android CMake | 3.22.1（含 Ninja） |
| Gradle / AGP / Kotlin | wrapper 9.5.1 / 9.1.1 / 2.4.21；不要另装或降级替代 |
| 其他 | Git、Python 3、PowerShell 7；Windows 安装 Visual Studio C++ Build Tools + Windows SDK（主机 Rust 编译） |

建议工程解压到短路径（例如 `D:\xehn-m5`），预留足够磁盘空间（SDK、Rust/Gradle 缓存可能数十 GB）。首次构建需要联网访问 Flutter、crates.io、Google Maven、Gradle、pub.dev 等依赖源；ZIP 不是离线 SDK 包。若锁定版本下载失败，记录错误并核实上游版本/网络，不要擅自换版本或删除 `Cargo.lock` / `pubspec.lock` / Gradle 锁文件。

PowerShell 7 示例（替换 Flutter、SDK、JDK 实际路径）：

```powershell
$env:JAVA_HOME = 'C:\Path\To\jdk-17'
$env:ANDROID_SDK_ROOT = 'C:\Path\To\Android\Sdk'
$env:ANDROID_HOME = $env:ANDROID_SDK_ROOT
$env:Path = "C:\Path\To\flutter\bin;$env:JAVA_HOME\bin;$env:ANDROID_SDK_ROOT\platform-tools;$env:Path"
flutter --version
flutter doctor -v
java -version
rustup toolchain install 1.97.1 --profile minimal --component clippy --component rustfmt
rustup target add --toolchain 1.97.1 aarch64-linux-android
$env:RUSTUP_TOOLCHAIN = '1.97.1'
$env:USQUE_ANDROID_ABI = 'arm64-v8a'
$env:USQUE_ANDROID_APPLICATION_ID = 'com.xehn.client.m5'
$sdkmanager = Join-Path $env:ANDROID_SDK_ROOT 'cmdline-tools\latest\bin\sdkmanager.bat'
& $sdkmanager --licenses
& $sdkmanager 'platform-tools' 'platforms;android-36' 'build-tools;36.0.0' 'ndk;29.0.14206865' 'cmake;3.22.1'
```

Flutter 可由官方仓库固定 tag 安装，随后必须确认 `git -C <Flutter SDK目录> rev-parse HEAD` 等于上述 commit。Linux 使用 sdkmanager（无 `.bat`）、`export` 或 `pwsh` 设置等价变量。`local.properties` 由 Flutter 的 config-only 步骤生成；若缺失，用正确的 `sdk.dir`、`flutter.sdk` 本机路径（Windows 建议正斜杠）创建，禁止提交该文件。

## 3. 优先使用一键构建辅助脚本

在工程根目录运行（不是旧 XEHN 根目录）：

```powershell
pwsh -NoProfile -File tool/build_xehn_android.ps1 -Format
```

`-Format` 使用锁定 Dart 格式化工具处理源码；审查格式化 diff，不能改业务。脚本逐项执行静态检查、主机 Rust VPN Gate 单测、Android arm64 Rust Clippy、Flutter 依赖/格式/analyze/专项与全量非 golden 测试、Gradle Kotlin/lint、最后编译 debug APK；任何失败立即停止。脚本在交付环境未运行，因为缺工具链。Windows Gradle 原生子进程调用 `powershell.exe`，Linux 调用 `pwsh`；两者需要可用。

## 4. 手动分阶段构建（供本地 AI 排错）

所有命令必须检查退出码。先根目录：

```powershell
python tool/check_openvpn_sources.py
python -m unittest discover -s tool -p test_verify_android_apk.py -v
python -m unittest discover -s tool -p test_android_symbol_reuse.py -v
python -m unittest discover -s tool -p test_check_openvpn_sources.py -v
cargo test -p usque-core --locked vpngate
& ./tool/build_android_rust.ps1 -AbiFilter arm64-v8a -CargoAction clippy
```

然后：

```powershell
cd apps/usque_gui
flutter pub get --enforce-lockfile
dart format lib test
dart format --output=none --set-exit-if-changed lib test
flutter analyze --no-pub
flutter test --no-pub test/xehn_gate_policy_test.dart test/xehn_gate_diagnostics_test.dart test/xehn_isp_classifier_test.dart test/xehn_transport_modes_test.dart
flutter test --no-pub --exclude-tags golden
flutter build apk --debug --config-only --no-pub --target-platform android-arm64
cd android
.\gradlew.bat --no-daemon :app:ktlintCheck
.\gradlew.bat --no-daemon :app:testDebugUnitTest :app:lintDebug
cd ..
flutter build apk --debug --no-pub --target-platform android-arm64
```

Linux 将 `.\gradlew.bat` 换为 `./gradlew`。如果 Gradle 报 ktlint，先看具体文件，再按原工程格式修正；可以用 `:app:ktlintFormat` 并复核 diff。原版 golden 截图是 Usque UI，M5 品牌及手机页面已变动，预期可能出现差异；单独运行 `flutter test --no-pub --tags golden`，人工审阅截图后才可更新有意变更的基线，不允许把所有差异直接接受或删掉断言。测试中若有旧品牌或默认国家断言，只修改与明确产品变更冲突的断言，保留行为验证。这里的 debug APK 是验证用，不作为正式发布。

输出：`apps/usque_gui/build/app/outputs/flutter-apk/app-debug.apk`；需确认 APK 内有 arm64-v8a 的 `libusque_android.so`、`libflutter.so`、`libapp.so`（debug 模式可不含 AOT libapp.so）。不要通过复制旧 APK 的 so 假造结果。

## 5. 可选 Release（先通过第 3/4 节）

使用自己的测试/发布签名，绝不可使用 Usque 官方签名或把密码、keystore 放到源码包。首次内部测试可由本机生成专用长期测试 keystore（保存于工程外，后续升级使用同一密钥）；由用户在本地安全输入密码。

```powershell
# 在本地安全设置以下 4 个环境变量，切勿把实际密码写入日志或交接文档。
# USQUE_ANDROID_KEYSTORE：绝对路径；USQUE_ANDROID_KEY_ALIAS：别名
# USQUE_ANDROID_STORE_PASSWORD / USQUE_ANDROID_KEY_PASSWORD：对应密码
pwsh -NoProfile -File tool/build_xehn_android.ps1 -Release -Format
```

脚本不生成、不传送签名密钥。Release 输出 `apps/usque_gui/build/app/outputs/flutter-apk/app-arm64-v8a-release.apk`；当前 pubspec `0.3.5+31`，split 版本号 31002（31×1000+2），不能把 31 当作最终 manifest versionCode。校验：原生 `tool/verify_android_apk.py`、SDK `apksigner verify --verbose --print-certs` 与 SHA-256。脚本固定隔离包名 `com.xehn.client.m5`，不会覆盖 Usque 官方包名或旧 XEHN；升级包名和签名须保持一致。若需要改版本号，应同步更新校验预期并记录理由。

## 6. 手机验收（必须人工批准，用专用测试设备）

1. 安装 debug 包，与原版 Usque 对照，同一手机、同一网络，分别测冷启动、首次账户注册、断开重连、Wi-Fi/5G 切换。记录从点击连接到实际访问成功的耗时；30 秒是参考目标，不是保证。
2. 不启用 VPN Gate，分别连接 Auto、H3、H2。验证日志和真实传输状态一致；WG/AWG/GOOL 不可选择为基础连接。
3. 打开 VPN Gate 出口，默认日本。刷新后点延迟测试，确认有效 TCP 端口字段能够从 Rust → Kotlin → Flutter，实测有数值、超时或未测，不显示目录历史延迟作为实测。切换国家/后台再返回，按钮不应卡死或显示旧结果。每国分页不超过 200 条。
4. 点击识别家宽，验证 SoftBank 等 ISP 分类、未知和机房候选；分类 API 失败/配额不足要正确显示，不允许虚构家宽身份。实测可能经当前活动 VPN，不保证是裸网直连；切换网络后主动重测。
5. 日本一键实测优选（自动抽测最多16条、两批8并发、每条3秒TCP超时；ISP查询另计） → 确认优选页只展示可达结果、自动选中同优先级最低延迟节点 → 应用 → 连接；检查可展开完整目录，切换国家或后台恢复清空优选列表；测试真实 OpenVPN 出口是否工作，核对实际公网出口 IP、国家和 ASN。切换 US 重做；不得悄悄切回 JP 或 WARP 直连。当前国家约束是节点选择层，不是已实现的实际出口地理强校验；IP/国家不符需判为验收失败并修复。
6. 测试失败节点、断开、后台、系统 VPN 撤销、DNS、IPv6、断网保护。Android 进程被杀后的保护需要系统“始终开启 VPN”+“阻止未使用 VPN 的连接”。不得因测试而泄露凭据或敏感流量。

注意：本版本未实现完整 OpenVPN 握手并发测速/真实下载测速；TCP 建连不是完整链路可用证明。失败记忆仅接入准备失败/节点页观察到的成功，并非全局自动重试状态机。用户确认可用后，再迭代这些功能。

## 7. 本地 AI 的最终交付物

返回实际编译出的 APK、SHA-256、签名验证结果、Flutter/Rust/Gradle 测试日志及通过/失败统计、手机验收记录和源码补丁。遇到错误先保存完整首个错误、工具版本、命令、文件行号；不跳过构建门槛，不输出不存在的 APK。参见 `XEHN_M5_REVIEW_ZH.md` 查看本轮实际通过项目和未执行项目。
