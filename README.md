<p align="center">
  <img src="assets/branding/vora-logo.png" alt="VORA logo" width="120">
</p>

<h1 align="center">VORA</h1>

<p align="center">
  <strong>Two hops, zero friction.</strong><br>
  纯净两跳，瞬息直达。
</p>

<p align="center">
  English · <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <img alt="Release vora-r15" src="https://img.shields.io/badge/release-vora--r15-FF4D3D?style=for-the-badge">
  <img alt="Android arm64-v8a" src="https://img.shields.io/badge/platform-Android%20arm64--v8a-FF7A00?style=for-the-badge">
  <img alt="Version 2.0.0+33" src="https://img.shields.io/badge/version-2.0.0%2B33-09090B?style=for-the-badge">
  <a href="LICENSE.md"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-FF4D3D?style=for-the-badge"></a>
</p>

<p align="center">
  <sub>Independent project. Not affiliated with, sponsored by, or endorsed by Cloudflare, Inc.</sub>
</p>

---

## What is VORA?

**VORA** is the Android client for the VORA two-hop network architecture:
a native Rust **MASQUE / WARP** engine inside an Android `VpnService`, with a
Flutter interface and a first-class **custom exit** path:

```
Android app → VpnService / TUN → WARP front (MASQUE H3/H2) → HTTP / SOCKS5 custom exit → Internet
```

The WARP front and the final exit are separate hops. VORA keeps the WARP
connection local and private, then forwards traffic through the remote exit
you choose — with proxy authentication, TCP verification, in-tunnel DNS and
IPv4 fallback when a remote proxy rejects IPv6 targets.

The current release is based on the **R15 proxy-fix v2** codebase and adds the
VORA brand and UI refresh. It is built from the usque-app lineage (native Rust
engine + Flutter UI); the upstream package identifiers and configuration
contracts are preserved for compatibility.

## Why the name VORA?

The name was not invented as a backstory — it grew out of how the product is
pronounced, remembered and built:

1. **Say it in one second.** XEHN is awkward to pronounce in both Chinese and
   English. **VORA** (`/ˈvɔːrə/`) has two open syllables, VO-RA, and reads
   naturally in both languages. It sits alongside modern independent tools such
   as Linear, Raycast and Warp, and is easy to recognise across GitHub, desktop
   and mobile surfaces.

2. **Two layers inside the name.**
   - **V — Vector / Velocity**: vector-directed routing and direct high speed.
     It maps to the two-hop route: local device → WARP / AWG / MASQUE → custom
     exit.
   - **ORA — Latin *ōra* (shore, haven, the far bank) and *aura* (purity)**:
     the world map highlights the landing country on the far shore, while the
     IPPure check measures exit purity. Together: **Two hops, zero friction.**

3. **The coral-red squircle and the minimal V.**
   One stroke draws the two-hop topology: the left stroke of the **V** descends
   to the relay vertex (the WARP relay), then turns up-right to the landing
   exit. The shape is the route. High-contrast coral red (`#FF4D3D → #FF7A00`)
   on deep obsidian (`#09090B`) avoids the blue-purple-green shield look of
   most VPN apps and stays recognisable from a 16×16 tray icon to an Android
   home screen icon.

## Brand tokens

| Token | Dark | Light |
| --- | --- | --- |
| Canvas | `#09090B` | `#FFFFFF` |
| Surface | `#111114` | `#F4F4F5` |
| Hairline | `#27272A` | `#E4E4E7` |
| Primary accent | `#FF4D3D` (coral red) | `#E63928` |
| Warm accent | `#FF7A00` | `#FF7A00` |
| Success | `#22C55E` | `#16A34A` |

The logo is a coral-to-orange gradient squircle with a pure white geometric
**V** mark. The theme follows the system light/dark setting.

## Running UI

<p align="center">
  <img src="assets/screenshots/vora-android-home.png" alt="VORA Android home" width="260">
  &nbsp;&nbsp;
  <img src="assets/screenshots/vora-android-chain.png" alt="VORA Android custom exit" width="260">
  &nbsp;&nbsp;
  <img src="assets/screenshots/vora-android-settings.png" alt="VORA Android settings" width="260">
</p>

<p align="center">
  <sub>VORA 主题运行界面：首页 · 链式代理 / 自定义出口 · 设置。基于 Android 实机布局渲染，流量与出口数据为示例数据。</sub>
</p>

| Screen | What it shows |
| --- | --- |
| **Home** | Live connection ring, WARP → HTTP exit card, exit country/IP, throughput chart and the four-tab Android navigation |
| **Custom exit** | WARP front → remote HTTP/SOCKS5 exit, verified TCP forwarding, saved profiles, DNS mode and automatic reconnect |
| **Settings** | Kill Switch, Always-on VPN shortcut, advanced network settings, split routing, per-app proxy and diagnostics |

## Highlights

### Custom exit that actually works

- **WARP front + remote HTTP/SOCKS5 exit** — the remote proxy connection is
  dialled through the WARP underlay; there is no direct path from the local
  network to the exit.
- **Authentication and verification** — HTTP Basic and SOCKS5 username/password
  auth, explicit `TCP 转发: 已验证` status, exit IP probe and throughput check.
- **DNS that survives the double hop (proxy-fix v2)** — remote-proxy DNS gets
  a **12 second** budget instead of the original 4 seconds; DoH via a remote
  proxy gets an **8 second first attempt** with a 4 second backup; `Auto` mode
  falls back to **TCP DNS to IPv4 resolvers** (`1.1.1.1`, `1.0.0.1`) when DoH
  is too slow. Explicit `加密 DNS · Cloudflare` remains DoH-only, with no
  silent plaintext downgrade.
- **IPv6 target handling** — for a remote HTTP/SOCKS5 exit, the TUN bridge
  waits until the proxy accepts an IPv6 `CONNECT` before releasing the local
  SYN-ACK. If the proxy refuses IPv6, the app can fall back to IPv4 instead of
  stalling.
- **Proxy DNS modes** — `Auto` (DoH with TCP fallback), `加密 DNS · Cloudflare`
  (DoH only), or `TCP DNS` with custom IPv4 servers.
- **Low-speed retry roadmap** — R15 keeps the 512 KiB exit probe; the 384 KB/s
  low-speed retry policy (up to 3 attempts, choose the fastest WARP front) is
  planned for the R16 port and is not yet available in this build.

### VPN Gate intelligence

- Official VPN Gate directory first, with 3-hour directory freshness,
  IP/TCP-port deduplication and a bounded candidate pool.
- Strict exit quality checks: IPPure residential / non-broadcast, IPPure score
  below 10, FFRaud score ≤ 10, IPure risk veto, Ping0 sharing upper bound ≤ 10;
  missing measurements retry once and are rejected rather than guessed.
- **150 KiB/s** minimum exit speed, slow-candidate rotation and recent-success
  reservation for probes.
- Multi-stream WARP throughput estimate (4 concurrent streams, median
  per-stream rate scaled by stream count) for accurate WARP capacity reporting.

### More than one exit

- **VPN Gate** (OpenVPN over the WARP underlay), **HTTP / SOCKS5** remote
  proxies, **OpenVPN**, **WireGuard**, **Proton VPN**, **Psiphon** and WARP
  WireGuard profiles.
- **Chain proxy** page: choose the final exit reached through WARP; saved
  profiles are sealed with Android Keystore-bound storage.
- Local **SOCKS5 (127.0.0.1:1080)** and **HTTP (127.0.0.1:8080)** frontends
  share the same VPN session; per-app proxy and bypass rules continue to apply.

### Routing, DNS and privacy

- DIRECT / REJECT / PROXY rules for domains, CIDRs and countries; Ads rules
  and per-app proxy selection.
- Encrypted DNS (DoH/DoT) for WARP and direct rules; private in-tunnel DNS.
- Kill Switch, Always-on VPN guidance, no analytics, redacted local
  diagnostics.
- Android Quick Settings tile and TV/remote navigation support; 21 languages,
  system light/dark theme.

## Install

Download the latest Android release from GitHub:

**https://github.com/allenLX00/xehn-android/releases/tag/vora-r15**

- APK: `VORA-Android-vora-r15-arm64-v8a.apk` (or the release asset name shown
  on the release page) — arm64-v8a only.
- Version: `2.0.0+33` (versionCode `33000`).
- Package: `io.github.georgexie2333.usque` (preserved for compatibility).
- APK is signed with an **ephemeral CI build key**, not a production release
  key. If an older release with a different signature is installed, uninstall
  it before installing VORA.

## Build from source

Requirements: Flutter `3.44.7` (pinned commit), Rust `1.97.1`, Java 17,
Android SDK 36, build-tools `36.0.0`, NDK `29.0.14206865`, CMake `3.22.1`.

```bash
cd apps/usque_gui
flutter pub get --enforce-lockfile
flutter build apk --release --target-platform android-arm64 --no-pub
```

The Android Gradle config fixes `ndk.abiFilters` to `arm64-v8a`; do **not**
add `--split-per-abi` (AGP rejects splits alongside `ndk.abiFilters`). The
single-target build produces `app-release.apk` with versionCode `33 * 1000 =
33000`.

The repository also ships `.github/workflows/android-release.yml`, which
builds, verifies (ABI, `libusque_android.so`, no debug artifacts/`.debug_info`,
`apksigner` v2) and publishes the APK plus `SHA256SUMS.txt` on a `vora-r15`
tag when `main` is pushed.

## Using a custom exit

1. Open **代理 → 链式代理**, enable **启用链式代理**.
2. Under **出口来源** choose **HTTP** or **SOCKS5**.
3. Tap **添加代理** and fill in:
   - **名称**: any label, e.g. `us-exit`
   - **服务器 / 端口**: the remote proxy address, e.g. `204.143.92.11` / `6093`
   - **用户名 / 密码**: enable the toggle and enter credentials if required
   - **DNS**: `自动` (DoH with TCP fallback), `加密 DNS · Cloudflare` (DoH only),
     or `TCP DNS` with IPv4 resolvers such as `1.1.1.1`
4. Tap **保存并选用**, then **应用并重新连接**.
5. Wait for **TCP 转发: 已验证** and the exit IP on the home screen.

> The remote proxy is always dialled through the WARP underlay. Both hops must
> be reachable; a dead remote proxy (empty reply / timeout) cannot be fixed by
> the client.

## Repository layout

```
apps/usque_gui/              Flutter UI, Android/Kotlin host, assets, icons
crates/usque-core/           Shared profile, VPN Gate catalogue, speed gate
crates/usque-transport/      MASQUE/WARP, proxy exit, DNS, TUN bridge
crates/usque-android/        Android JNI runtime, VPN Gate picker, chain exit
crates/usque-engine/         Desktop/CLI engine (shared core)
assets/branding/             VORA logo and icons
assets/screenshots/          VORA running-UI previews
docs/                        Chain proxy, routing, validation and release docs
tool/                        Build and APK verification scripts
.github/workflows/           Cloud build and proxy regression workflows
```

## Documentation

- [VORA Android R15 release notes](VORA_ANDROID_R15_RELEASE_NOTES.md)
- [R15 proxy-fix v2 notes](XEHN_ANDROID_R15_PROXY_FIX_V2_NOTES.md)
- [Chain proxy design and DNS timing](docs/CHAIN_PROXY.md)
- [R15 release notes (XEHN baseline)](XEHN_ANDROID_R15_RELEASE_NOTES.md)

## Privacy and limits

- No analytics, no telemetry upload; diagnostics stay local and redacted.
- VPN Gate is a volunteer network: availability, speed and exit quality vary
  by time and region. Quality checks can reject all candidates when a
  measurement source (e.g. Ping0) is unavailable.
- HTTP proxy exits are TCP-only; UDP is reported as unavailable for that exit.
- A custom exit is only as reliable as the remote proxy; test it before relying
  on it for production traffic.

## Credits and license

VORA Android is built on the open-source **usque-app** engine and UI lineage by
GeorgeXie2333 and contributors, with the XEHN Android R15 enhancements (VPN Gate
quality gate, official directory, WARP speed memory, proxy-fix) and the VORA
brand/UI refresh. Licensed under the MIT License; see [LICENSE.md](LICENSE.md).
Cloudflare, WARP and related marks belong to Cloudflare, Inc. This project is
independent and not affiliated with or endorsed by Cloudflare.
