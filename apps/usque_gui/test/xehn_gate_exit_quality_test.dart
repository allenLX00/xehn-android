import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/app_models.dart';

import 'm6r5_home_red_screen_test.dart' show M6R5HomeFixture, showM6R5Home;
import 'm6r5_snapshot_bool_coercion_test.dart' show deviceSnapshot;

EngineSnapshot _sample({
  String phase = 'connected',
  String stage = 'connected',
  String range = '1-10',
  int score = 3,
  String ip = '112.136.1.215',
}) {
  final map = deviceSnapshot();
  map['phase'] = phase;
  map['exit_ipv4'] = ip;
  map['exit_fraud_score'] = score;
  map['vpn_gate'] = <String, Object?>{
    'stage': stage,
    'generation': 17,
    'current_server': <String, Object?>{
      'ip': '112.136.1.215',
      'country_code': 'JP',
    },
    'exit_quality': <String, Object?>{
      'ipv4': '112.136.1.215',
      'ippure_score': score,
      'ping0_shared': range,
    },
  };
  return EngineSnapshot.fromMap(map);
}

void main() {
  test('only admitted results survive a gate snapshot', () {
    final gate = _sample().vpnGate;
    expect(gate.exitQuality?.ping0Shared, '1-10');
    expect(gate.exitQuality?.ippureScore, 3);
    expect(_sample(range: '1000-10000').vpnGate.exitQuality, isNull);
    expect(_sample(range: '10+').vpnGate.exitQuality, isNull);
    expect(_sample(score: 10).vpnGate.exitQuality, isNull);
    expect(_sample(stage: 'reconnecting').vpnGate.exitQuality, isNull);
    expect(_sample(score: 4).vpnGate, isNot(gate));
  });

  testWidgets(
    'phone shows exit quality without opening details and clears it on a switch',
    (tester) async {
      final fixture = M6R5HomeFixture();
      fixture.app.localePreference = LocalePreference.simplifiedChinese;
      fixture.app.snapshot = _sample();
      await showM6R5Home(tester, fixture, size: const Size(360, 800));
      final line = find.byKey(const ValueKey('home-gate-quality'));
      expect(line, findsOneWidget);
      expect(
        find.text('出口IP · IPPure 3% 低风险 · Ping0共享1-10(极好)'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      for (final next in [
        _sample(ip: '1.1.1.1'),
        _sample(stage: 'reconnecting'),
        _sample(phase: 'disconnected'),
      ]) {
        fixture.app.snapshot = next;
        fixture.app.notifyListeners();
        await tester.pumpAndSettle();
        expect(line, findsNothing);
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
