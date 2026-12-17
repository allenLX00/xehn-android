import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:usque/models/vpngate_models.dart';
import 'package:usque/xehn_gate_failover.dart';
import 'package:usque/xehn_gate_policy.dart';
import 'package:usque/xehn_gate_preferences.dart';

VpnGateServer node(String id, String ip, {int? tcpPort}) => VpnGateServer(
  id: id,
  ip: ip,
  hostname: '$id.vpngate.example',
  configSha256: 'sha-$id',
  countryCode: 'JP',
  tcpPort: tcpPort,
);

void main() {
  group('XehnGatePolicy.rank purity preference (M6-R4 item 3)', () {
    test('cached clean beats unmeasured beats cached impure, same tier', () {
      final nodes = [
        node('impure', '203.0.113.1', tcpPort: 443),
        node('unmeasured', '203.0.113.2', tcpPort: 443),
        node('clean', '203.0.113.3', tcpPort: 443),
      ];
      final ranked = XehnGatePolicy.rank(
        servers: nodes,
        countryCode: 'JP',
        localLatencyMs: {'impure': 50, 'unmeasured': 50, 'clean': 50},
        purityScores: {'203.0.113.1': 40, '203.0.113.3': 3},
      );
      expect(ranked.map((node) => node.id).toList(), [
        'clean',
        'unmeasured',
        'impure',
      ]);
    });

    test('score 9 is clean, score 10 is impure', () {
      final nodes = [
        node('nine', '203.0.113.1', tcpPort: 443),
        node('ten', '203.0.113.2', tcpPort: 443),
      ];
      final ranked = XehnGatePolicy.rank(
        servers: nodes,
        countryCode: 'JP',
        localLatencyMs: {'nine': 50, 'ten': 50},
        purityScores: {'203.0.113.1': 9, '203.0.113.2': 10},
      );
      expect(ranked.first.id, 'nine');
      expect(ranked.last.id, 'ten');
    });

    test('purity never overrides the residential IP-class tier', () {
      final nodes = [
        node('dc-clean', '203.0.113.1', tcpPort: 443),
        node('res-impure', '203.0.113.2', tcpPort: 443),
      ];
      final ranked = XehnGatePolicy.rank(
        servers: nodes,
        countryCode: 'JP',
        verifiedClasses: {
          '203.0.113.1': XehnIpClass.datacenter,
          '203.0.113.2': XehnIpClass.residential,
        },
        localLatencyMs: {'dc-clean': 50, 'res-impure': 50},
        purityScores: {'203.0.113.1': 3, '203.0.113.2': 40},
      );
      expect(ranked.first.id, 'res-impure');
    });

    test('fresh RTT still decides within one purity tier', () {
      final nodes = [
        node('slow-clean', '203.0.113.1', tcpPort: 443),
        node('fast-clean', '203.0.113.2', tcpPort: 443),
      ];
      final ranked = XehnGatePolicy.rank(
        servers: nodes,
        countryCode: 'JP',
        localLatencyMs: {'slow-clean': 200, 'fast-clean': 20},
        purityScores: {'203.0.113.1': 3, '203.0.113.2': 5},
      );
      expect(ranked.first.id, 'fast-clean');
    });

    test('an impure node is demoted, never excluded', () {
      final ranked = XehnGatePolicy.rank(
        servers: [node('only', '203.0.113.1', tcpPort: 443)],
        countryCode: 'JP',
        localLatencyMs: {'only': 50},
        purityScores: {'203.0.113.1': 99},
      );
      expect(ranked.map((node) => node.id), ['only']);
    });
  });

  group('XehnGateFailover.nextCandidate purity switch (M6-R4 item 3)', () {
    test(
      'purity switch prefers a measured-clean node over a faster unknown',
      () {
        final shortlist = [
          node('a', '203.0.113.1', tcpPort: 443),
          node('b', '203.0.113.2', tcpPort: 443),
          node('c', '203.0.113.3', tcpPort: 443),
        ];
        final next = XehnGateFailover.nextCandidate(
          shortlist: shortlist,
          failedId: 'a',
          countryCode: 'JP',
          localLatencyMs: {'a': 10, 'b': 20, 'c': 80},
          locallyUnreachable: const {},
          purityScores: {'203.0.113.1': 40, '203.0.113.3': 3},
        );
        expect(next?.id, 'c');
      },
    );

    test('the impure node itself is never re-selected', () {
      final shortlist = [
        node('a', '203.0.113.1', tcpPort: 443),
        node('b', '203.0.113.2', tcpPort: 443),
      ];
      final next = XehnGateFailover.nextCandidate(
        shortlist: shortlist,
        failedId: 'a',
        countryCode: 'JP',
        localLatencyMs: {'a': 10, 'b': 90},
        locallyUnreachable: const {},
        purityScores: {'203.0.113.1': 40},
      );
      expect(next?.id, 'b');
    });
  });

  group('XehnGatePreferences purity cache (M6-R4 item 3)', () {
    test('measured scores round-trip per exit IP', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final pref = await XehnGatePreferences.load();
      await pref.rememberPurity('221.103.116.184', 3);
      await pref.rememberPurity('119.244.114.221', 42);
      expect(pref.purityScoreFor('221.103.116.184'), 3);
      expect(pref.purityScoreFor('119.244.114.221'), 42);
      expect(pref.purityScoreFor('203.0.113.9'), isNull);
    });

    test('out-of-range scores and empty IPs are never stored', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final pref = await XehnGatePreferences.load();
      await pref.rememberPurity('203.0.113.1', 101);
      await pref.rememberPurity('203.0.113.2', -1);
      await pref.rememberPurity('', 3);
      expect(pref.purityScores, isEmpty);
    });

    test('entries older than 7 days read as unmeasured', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final pref = await XehnGatePreferences.load();
      await pref.rememberPurity(
        '203.0.113.1',
        3,
        now: DateTime.now().subtract(const Duration(days: 8)),
      );
      await pref.rememberPurity(
        '203.0.113.2',
        5,
        now: DateTime.now().subtract(const Duration(days: 6)),
      );
      expect(pref.purityScoreFor('203.0.113.1'), isNull);
      expect(pref.purityScoreFor('203.0.113.2'), 5);
    });
  });
}
