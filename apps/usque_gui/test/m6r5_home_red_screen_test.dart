import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/app_models.dart';
import 'package:usque/state/app_controller.dart';
import 'package:usque/state/network_quality_controller.dart';

import 'm6r5_snapshot_bool_coercion_test.dart' show deviceSnapshot;
import 'quality_test_support.dart';
import 'ui_workflow_test.dart' show workflowHost;

/// M6-R5 widget tests: the device red screen.
///
/// On a real phone with M6-R4, expanding the transport section while
/// connected to a VPN Gate exit red-screened the home page with
/// "type 'double' is not a subtype of type 'bool?' in type cast". The
/// snapshot below carries the same wire-type mismatch the engine sends
/// (booleans as JSON numbers, as M6-R4 item 5 proved for a candidate's
/// `ipv6`): before the M6-R5 fix, parsing it threw and the page could not
/// even be built; after the fix the home screen expands the transport
/// picker and the connection details without any ErrorWidget.
class M6R5HomeFixture {
  M6R5HomeFixture() {
    quality = NetworkQualityController(engine, now: () => now, autoTick: false);
    app = AppController(engine, qualityController: quality)
      ..localePreference = LocalePreference.english
      ..engineCapabilities = const EngineCapabilities(networkQuality: true);
  }

  final engine = QualityEngineStub();
  DateTime now = DateTime.utc(2026, 9, 2, 12);
  late final NetworkQualityController quality;
  late final AppController app;
}

Future<void> showM6R5Home(
  WidgetTester tester,
  M6R5HomeFixture fixture, {
  Size size = const Size(424, 924),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(fixture.app.dispose);
  await tester.pumpWidget(workflowHost(fixture.app));
  await tester.pumpAndSettle();
}

EngineSnapshot doubleSnapshot({
  String? ipv4,
  String? ipv6,
  Object? fraudScore,
}) {
  final map = deviceSnapshot(
    overrideKey: 'platform_lockdown',
    overrideValue: 1.0,
  );
  map['always_on'] = 0.0;
  map['exit_purity_residential'] = 1.0;
  map['exit_purity_broadcast'] = 0.0;
  map['error_retryable'] = 1.0;
  map['failure'] = <String, Object?>{
    'code': 'CONNECT_FAILED',
    'stage': 'connect',
    'retryable': 1.0,
  };
  map['exit_ipv4'] = ipv4;
  map['exit_ipv6'] = ipv6;
  map['exit_fraud_score'] = fraudScore;
  return EngineSnapshot.fromMap(map);
}

void main() {
  Future<void> expandDetails(
    WidgetTester tester,
    M6R5HomeFixture fixture,
  ) async {
    final details = find.text(fixture.app.strings.get('connection_details'));
    await tester.ensureVisible(details);
    await tester.pumpAndSettle();
    await tester.tap(details);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'connected home survives engine booleans sent as numbers',
    (tester) async {
      final fixture = M6R5HomeFixture();
      fixture.app.snapshot = doubleSnapshot(
        ipv4: '219.100.37.9',
        ipv6: null,
        fraudScore: 3,
      );
      await showM6R5Home(tester, fixture);
      expect(tester.takeException(), isNull);
      expect(find.byType(ErrorWidget), findsNothing);

      // The exact device trigger: expand the transport section while
      // connected (tap the collapsed "连接模式 · WARP 基础隧道" summary row,
      // then the "更多备用协议" tile).
      final summary = find.byKey(const ValueKey('xehn-transport-summary'));
      await tester.ensureVisible(summary);
      await tester.pumpAndSettle();
      await tester.tap(summary);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(ErrorWidget), findsNothing);
      final extra = find.byKey(
        const PageStorageKey<String>('xehn-extra-transport-modes'),
      );
      await tester.ensureVisible(extra);
      await tester.pumpAndSettle();
      await tester.tap(extra);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(ErrorWidget), findsNothing);

      // The purity row is wired to the live snapshot and shows the score.
      await expandDetails(tester, fixture);
      expect(tester.takeException(), isNull);
      expect(find.byType(ErrorWidget), findsNothing);
      expect(find.byKey(const ValueKey('home-exit-purity')), findsOneWidget);
      expect(find.text('risk 3%'), findsOneWidget);
    },
    // The transport picker only exists on Android (home_screen.dart).
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('purity row shows when connected with an IPv6-only exit', (
    tester,
  ) async {
    final fixture = M6R5HomeFixture();
    fixture.app.snapshot = doubleSnapshot(
      ipv4: null,
      ipv6: '2001:db8::1',
      fraudScore: null,
    );
    await showM6R5Home(tester, fixture);
    await expandDetails(tester, fixture);
    expect(tester.takeException(), isNull);
    expect(find.byType(ErrorWidget), findsNothing);
    expect(find.byKey(const ValueKey('home-exit-purity')), findsOneWidget);
    // M6-R5: never hidden, never invented — "unknown" with the reason.
    expect(find.text('unknown (IPv6-only exit)'), findsOneWidget);
  });

  testWidgets('purity row is hidden while disconnected', (tester) async {
    final fixture = M6R5HomeFixture();
    fixture.app.snapshot = const EngineSnapshot();
    await showM6R5Home(tester, fixture);
    await expandDetails(tester, fixture);
    expect(find.byKey(const ValueKey('home-exit-purity')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
