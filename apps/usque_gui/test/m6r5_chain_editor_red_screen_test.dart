import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/app_models.dart';
import 'package:usque/widgets/vpn_gate_server_row.dart';

import 'm6r5_snapshot_bool_coercion_test.dart' show deviceSnapshot;
import 'vpn_gate_server_row_test.dart' show observationServer;
import 'vpngate_test.dart' show GateEngine, host;

/// M6-R5 regression tests: the chain-editor "可选服务器" page red screen.
///
/// The M6-R4 item-5 fix targeted the wrong field (a candidate's `ipv6` in
/// the chain-profile JSON, proven only against a synthetic map) and the
/// server-list page still red-screened on the real device with the
/// identical message as the home page. The real culprit is the shared
/// snapshot parser: [EngineSnapshot.fromMap] used plain `as bool?` casts
/// for `platform_lockdown` / `always_on` / `error_retryable` (and the
/// M6-R4 purity fields), while the engine sends those as JSON numbers
/// (1.0 / 0.0 doubles). The chain editor reads `_controller.snapshot` on
/// every rebuild, so one throw in the parse red-screens whichever page is
/// building. The VPN Gate list models themselves are clean (all booleans
/// via `== true`, numbers via `as num?`) — the list data was never the
/// problem.
///
/// This test fails on the M6-R4 tree (the parse throws before the page can
/// even build) and passes after the M6-R5 `_asBool` coercion.
void main() {
  testWidgets('chain editor builds with engine booleans sent as numbers', (
    tester,
  ) async {
    final engine = GateEngine()
      ..nodes = List.generate(5, (i) => observationServer(id: 'node-$i'));
    final app = await host(tester, engine, size: const Size(390, 844));

    // A device-shaped connected snapshot: the engine sends the snapshot
    // booleans as JSON numbers. On the M6-R4 tree this parse throws
    // "type 'double' is not a subtype of type 'bool?' in type cast".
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
    app.snapshot = EngineSnapshot.fromMap(map);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(ErrorWidget), findsNothing);
    // The "可选服务器" list renders from the directory.
    expect(find.byType(VpnGateServerRow, skipOffstage: false), findsWidgets);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('vpn-gate-node-node-0')),
      600,
      scrollable: find.byType(Scrollable).first,
      maxScrolls: 60,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('vpn-gate-node-node-0')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
