/// M6-R7 widget tests for the per-node pre-screen score label in the VPN
/// Gate server list.
///
/// Kept in its own file on purpose: testWidgets installs the widget
/// binding, which makes every HttpClient in the same file return 400.
/// The local-server fetch tests live in m6r7_ffraud_prescreen_test.dart
/// and must run under the default binding.
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:usque/widgets/xehn_prescreen_score_label.dart';
import 'package:usque/xehn_ffraud_prescreen.dart';
import 'package:usque/xehn_gate_preferences.dart';

void main() {
  group('XehnPrescreenScoreLabel widget (M6-R7)', () {
    Future<void> pumpLabel(
      WidgetTester tester, {
      required int? ffraudScore,
      required IpureLevel? ipureLevel,
      required bool shortlistShowing,
      required bool prescreenRan,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: XehnPrescreenScoreLabel(
              ffraudScore: ffraudScore,
              ipureLevel: ipureLevel,
              shortlistShowing: shortlistShowing,
              prescreenRan: prescreenRan,
            ),
          ),
        ),
      );
    }

    testWidgets('a fresh score renders in the row', (tester) async {
      await pumpLabel(
        tester,
        ffraudScore: 5,
        ipureLevel: null,
        shortlistShowing: true,
        prescreenRan: true,
      );
      expect(find.text('FFraud 5'), findsOneWidget);
      expect(find.text('未测'), findsNothing);
    });

    testWidgets('a contributing IPure level renders beside the score',
        (tester) async {
      await pumpLabel(
        tester,
        ffraudScore: 5,
        ipureLevel: IpureLevel.clean,
        shortlistShowing: true,
        prescreenRan: true,
      );
      expect(find.text('FFraud 5 · IPure clean'), findsOneWidget);
    });

    testWidgets('an unmeasured shortlist node renders 未测', (tester) async {
      await pumpLabel(
        tester,
        ffraudScore: null,
        ipureLevel: null,
        shortlistShowing: true,
        prescreenRan: true,
      );
      expect(find.text('未测'), findsOneWidget);
    });

    testWidgets('an unmeasured node renders nothing in the full directory',
        (tester) async {
      await pumpLabel(
        tester,
        ffraudScore: null,
        ipureLevel: null,
        shortlistShowing: false,
        prescreenRan: true,
      );
      expect(find.byType(Text), findsNothing);
    });

    testWidgets('an expired cache renders as unmeasured', (tester) async {
      // The score was measured 8 days ago: the cache reads it as
      // unmeasured, so the row must show 未测, never the stale score.
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final pref = await XehnGatePreferences.load();
      await pref.rememberFfraud(
        '203.0.113.1',
        5,
        now: DateTime.now().subtract(const Duration(days: 8)),
      );
      expect(pref.ffraudScoreFor('203.0.113.1'), isNull);
      await pumpLabel(
        tester,
        ffraudScore: pref.ffraudScoreFor('203.0.113.1'),
        ipureLevel: null,
        shortlistShowing: true,
        prescreenRan: true,
      );
      expect(find.text('未测'), findsOneWidget);
      expect(find.text('FFraud 5'), findsNothing);
    });
  });
}
