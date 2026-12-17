import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/vpngate_models.dart';
import 'package:usque/screens/vpn_gate_chain_editor.dart'
    show xehnRefreshFailureBanner, xehnRefreshModeLabel;

import 'vpngate_test.dart' show GateEngine, host;

/// M6-R6 regression tests: intermittent VPN Gate refresh timeout.
///
/// On M6-R5 a refresh that timed out showed only the generic
/// "无法刷新服务器列表" text: the stage, the elapsed ms and the refresh
/// mode never reached the banner. A WarpRaw fetch timeout was even
/// swallowed into Unavailable at the top level, so the visible error did
/// not say "timeout" at all; and there was no retry — Rust made one open +
/// one fetch attempt and Dart never re-issued it. The device-shaped
/// failure below is the exact shape the engine now sends: a WarpRaw
/// timeout after 15012 ms on a headless (fresh temporary WARP session)
/// refresh.
///
/// The pure-function tests fail on the M6-R5 tree (the helpers do not
/// exist there, so the file does not compile); the widget test fails
/// because the banner carries no mode line.
void main() {
  test('refresh failure banner carries stage, elapsed ms and mode', () {
    const directory = VpnGateDirectory(
      refreshStage: 'failed',
      refreshMode: 'headless',
      failures: [
        'WarpRaw: https://www.vpngate.net/api/iphone/: VPN Gate directory request timed out (15012 ms)',
      ],
    );
    final text = xehnRefreshFailureBanner(
      genericError: '无法刷新服务器列表',
      directory: directory,
    );
    expect(text, contains('无法刷新服务器列表'));
    expect(text, contains('WarpRaw'));
    expect(text, contains('15012 ms'));
    expect(text, contains('临时 WARP 会话'));
  });

  test('banner omits the mode line when the engine reports none', () {
    const directory = VpnGateDirectory(
      refreshStage: 'failed',
      failures: [
        'WarpRaw: https://www.vpngate.net/api/iphone/: VPN Gate directory request timed out (15012 ms)',
      ],
    );
    final text = xehnRefreshFailureBanner(
      genericError: '无法刷新服务器列表',
      directory: directory,
    );
    expect(text, contains('WarpRaw'));
    expect(text, contains('15012 ms'));
    expect(text, isNot(contains('刷新方式')));
  });

  test('mode labels cover live, headless and fast-fail', () {
    expect(xehnRefreshModeLabel('live'), '已连接 WARP 会话');
    expect(xehnRefreshModeLabel('headless'), '临时 WARP 会话');
    expect(xehnRefreshModeLabel('fast_fail'), '快速失败（WARP 未连接）');
    expect(xehnRefreshModeLabel(null), isNull);
    expect(xehnRefreshModeLabel('bogus'), isNull);
  });

  test('directory parses the refresh mode from the engine map', () {
    final directory = VpnGateDirectory.fromMap(const <Object?, Object?>{
      'refresh_stage': 'failed',
      'refresh_mode': 'headless',
      'refresh_failures': <Object?>[
        'WarpRaw: https://www.vpngate.net/api/iphone/: VPN Gate directory request timed out (15012 ms)',
      ],
    });
    expect(directory.refreshStage, 'failed');
    expect(directory.refreshMode, 'headless');
    expect(directory.failures, hasLength(1));
    expect(directory.failures.first, contains('15012 ms'));
  });

  testWidgets(
    'chain editor banner shows stage, ms and mode on a failed refresh',
    (tester) async {
      final engine = GateEngine()
        ..refreshStage = 'failed'
        ..refreshMode = 'headless'
        ..failures = const [
          'WarpRaw: https://www.vpngate.net/api/iphone/: VPN Gate directory request timed out (15012 ms)',
        ];
      await host(tester, engine, size: const Size(390, 844));
      await tester.pumpAndSettle();

      expect(find.textContaining('WarpRaw'), findsWidgets);
      expect(find.textContaining('15012 ms'), findsWidgets);
      expect(find.textContaining('临时 WARP 会话'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );
}
