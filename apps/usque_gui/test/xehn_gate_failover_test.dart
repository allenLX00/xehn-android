import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/vpngate_models.dart';
import 'package:usque/xehn_gate_failover.dart';
import 'package:usque/xehn_gate_policy.dart';

VpnGateServer node(
  String id,
  String ip, {
  String country = 'JP',
  int? tcpPort,
  int? pingMs,
  int? speedBps,
}) => VpnGateServer(
  id: id,
  ip: ip,
  hostname: '$id.vpngate.example',
  configSha256: 'sha-$id',
  countryCode: country,
  tcpPort: tcpPort,
  pingMs: pingMs,
  speedBps: speedBps,
);

void main() {
  group('XehnGateFailover.nextCandidate', () {
    test('picks the next lowest fresh RTT in the same country', () {
      final shortlist = [
        node('a', '203.0.113.1', tcpPort: 443),
        node('b', '203.0.113.2', tcpPort: 443),
        node('c', '203.0.113.3', tcpPort: 443),
      ];
      final next = XehnGateFailover.nextCandidate(
        shortlist: shortlist,
        failedId: 'a',
        countryCode: 'JP',
        localLatencyMs: {'a': 10, 'b': 90, 'c': 40},
        locallyUnreachable: const {},
      );
      expect(next?.id, 'c');
    });

    test(
      'never picks the failed node, unreachable nodes, or nodes without a fresh RTT',
      () {
        final shortlist = [
          node('a', '203.0.113.1', tcpPort: 443),
          node('b', '203.0.113.2', tcpPort: 443),
          node('c', '203.0.113.3', tcpPort: 443),
          node('d', '203.0.113.4', tcpPort: 443),
        ];
        final next = XehnGateFailover.nextCandidate(
          shortlist: shortlist,
          failedId: 'a',
          countryCode: 'JP',
          localLatencyMs: {'a': 10, 'b': 20, 'c': 30},
          locallyUnreachable: {'b'},
        );
        // b is unreachable on this device, d has no fresh RTT.
        expect(next?.id, 'c');
      },
    );

    test(
      'residential candidates outrank datacenter candidates at higher RTT',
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
          verifiedClasses: {
            '203.0.113.2': XehnIpClass.datacenter,
            '203.0.113.3': XehnIpClass.residential,
          },
          localLatencyMs: {'a': 10, 'b': 20, 'c': 80},
          locallyUnreachable: const {},
        );
        expect(next?.id, 'c');
      },
    );

    test(
      'does not cross a country border and ignores directory history fields',
      () {
        final shortlist = [
          node('a', '203.0.113.1', tcpPort: 443),
          // Fast in the directory (low pingMs / high speedBps) but US, and
          // with no fresh on-device RTT: must never be selected for JP.
          node(
            'us',
            '203.0.113.9',
            country: 'US',
            tcpPort: 443,
            pingMs: 1,
            speedBps: 999999999,
          ),
          node('b', '203.0.113.2', tcpPort: 443),
        ];
        final next = XehnGateFailover.nextCandidate(
          shortlist: shortlist,
          failedId: 'a',
          countryCode: 'JP',
          localLatencyMs: {'a': 10, 'b': 50},
          locallyUnreachable: const {},
        );
        expect(next?.id, 'b');
      },
    );

    test('returns null when no eligible node remains', () {
      final next = XehnGateFailover.nextCandidate(
        shortlist: [node('a', '203.0.113.1', tcpPort: 443)],
        failedId: 'a',
        countryCode: 'JP',
        localLatencyMs: {'a': 10},
        locallyUnreachable: const {},
      );
      expect(next, isNull);
    });

    test('returns null for an empty failed id or an invalid country', () {
      final shortlist = [node('a', '203.0.113.1', tcpPort: 443)];
      expect(
        XehnGateFailover.nextCandidate(
          shortlist: shortlist,
          failedId: '',
          countryCode: 'JP',
          localLatencyMs: {'a': 10},
          locallyUnreachable: const {},
        ),
        isNull,
      );
      expect(
        XehnGateFailover.nextCandidate(
          shortlist: shortlist,
          failedId: 'a',
          countryCode: 'JPN',
          localLatencyMs: {'a': 10},
          locallyUnreachable: const {},
        ),
        isNull,
      );
    });
  });

  group('XehnGateFailoverSession', () {
    test('allows at most three retries and never retries the same node', () {
      final session = XehnGateFailoverSession(
        countryCode: 'JP',
        accountId: 'acct-1',
        firstTriedId: 'a',
      );
      expect(session.canRetry, isTrue);
      expect(session.beginRetry('b'), isTrue);
      expect(session.beginRetry('b'), isFalse);
      expect(session.beginRetry('c'), isTrue);
      expect(session.beginRetry('d'), isTrue);
      expect(session.attempts, 3);
      expect(session.canRetry, isFalse);
      expect(session.beginRetry('e'), isFalse);
      expect(session.triedIds, {'a', 'b', 'c', 'd'});
    });

    test('end() stops further retries', () {
      final session = XehnGateFailoverSession(
        countryCode: 'JP',
        accountId: 'acct-1',
        firstTriedId: 'a',
      );
      session.end();
      expect(session.canRetry, isFalse);
      expect(session.beginRetry('b'), isFalse);
      expect(session.triedId, isNull);
    });
  });

  // M6-R9 speed gate: the trigger rule for _xehnMaybeSpeedSwitch.
  // Fail-before: with the observer not calling the switch, a slow exit is
  // only measured and marked, never rotated — this rule is the trigger
  // that closes that gap.
  group('shouldSpeedSwitch', () {
    bool decision({
      bool failoverActive = true,
      String? triedId = 'node-a',
      String? serverId = 'node-a',
      bool speedSlow = true,
      bool switchInProgress = false,
    }) => shouldSpeedSwitch(
      failoverActive: failoverActive,
      triedId: triedId,
      serverId: serverId,
      speedSlow: speedSlow,
      switchInProgress: switchInProgress,
    );

    test('fires only for the tried node of an active session', () {
      expect(decision(), isTrue);
      // No session (manual/pinned node) never switches on speed alone.
      expect(decision(failoverActive: false), isFalse);
      expect(decision(triedId: null), isFalse);
      // A different live server is not the tried node.
      expect(decision(serverId: 'node-b'), isFalse);
      // A fast-enough exit does not switch.
      expect(decision(speedSlow: false), isFalse);
      // A switch already in flight does not re-trigger.
      expect(decision(switchInProgress: true), isFalse);
    });
  });
}
