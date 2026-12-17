// M6-R7 BLOCKER-01 (GPTPLUS review P0 #2), Dart half.
//
// After the Rust HotVpnGate switch clears the three purity fields, the
// home UI and the pick cache must never resurrect node A's values for
// node B:
//
// - Home: node B connected with an IPv4 exit, probe pending/failed so no
//   score yet -> purity row shows "unknown", never node A's "risk 3%".
// - Pick cache: node A's FFraud score and IPure level are cached under
//   node A's IP; a lookup for node B's IP returns null (unmeasured),
//   never A's values.
//
// The Rust half of P0 #2 (the switch itself clearing the fields) is in
// crates/usque-android/src/lib.rs: hot_vpn_gate_switch_clears_stale_
// purity_score. Together they prove the stale score cannot reach the
// user through either path.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:usque/models/app_models.dart';
import 'package:usque/xehn_ffraud_prescreen.dart';
import 'package:usque/xehn_gate_preferences.dart';

import 'm6r5_home_red_screen_test.dart';
import 'm6r5_snapshot_bool_coercion_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('M6-R7 BLOCKER-01: stale purity after HotVpnGate switch (Dart)', () {
    Future<void> expandDetails(WidgetTester tester, M6R5HomeFixture fixture) async {
      final details = find.text(
        fixture.app.strings.get('connection_details'),
      );
      await tester.ensureVisible(details);
      await tester.pumpAndSettle();
      await tester.tap(details);
      await tester.pumpAndSettle();
    }

    testWidgets(
      'home shows unknown, not node A risk, after switch',
      (tester) async {
        final fixture = M6R5HomeFixture();
        // Node A connected with a measured score: the row shows it.
        fixture.app.snapshot = EngineSnapshot.fromMap(deviceSnapshot());
        await showM6R5Home(tester, fixture);
        await expandDetails(tester, fixture);
        expect(find.byKey(const ValueKey('home-exit-purity')), findsOneWidget);
        expect(find.text('risk 3%'), findsOneWidget);

        // Switch to node B: connected, IPv4 exit present, probe pending or
        // failed — the engine now reports no score at all (Rust clears the
        // three fields on the switch; a failed probe never re-fills them).
        final switched = deviceSnapshot();
        switched['exit_ipv4'] = '119.244.114.221';
        switched['exit_city'] = 'Osaka';
        switched['exit_fraud_score'] = null;
        switched['exit_purity_residential'] = null;
        switched['exit_purity_broadcast'] = null;
        fixture.app.snapshot = EngineSnapshot.fromMap(switched);
        // The engine pushes the new snapshot with a notification; the
        // setter alone does not rebuild listeners.
        fixture.app.notifyListeners();
        await tester.pumpAndSettle();
        expect(find.text('risk 3%'), findsNothing);
        expect(
          find.text(fixture.app.strings.get('exit_purity_unknown')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        expect(find.byType(ErrorWidget), findsNothing);
      },
      // The home details tile only exists on Android (home_screen.dart).
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    test('pick cache never returns node A values for node B', () async {
      SharedPreferences.setMockInitialValues(const <String, Object>{});
      final pref = await XehnGatePreferences.load();
      // Node A measured: FFraud 3, IPure clean.
      await pref.rememberFfraud('219.100.37.127', 3);
      await pref.rememberIpure('219.100.37.127', IpureLevel.clean);
      expect(pref.ffraudScoreByIp['219.100.37.127'], 3);
      expect(pref.ipureLevelByIp['219.100.37.127'], IpureLevel.clean);
      // Node B was never measured: both lookups are unmeasured, never A's.
      expect(pref.ffraudScoreByIp['119.244.114.221'], isNull);
      expect(pref.ipureLevelByIp['119.244.114.221'], isNull);
    });
  });
}
