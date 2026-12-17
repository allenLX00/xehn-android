import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/app_models.dart';
import 'package:usque/models/diagnostics_models.dart';
import 'package:usque/models/network_settings.dart';
import 'package:usque/models/scenarios.dart';

/// M6-R5 regression tests for the home-screen red screen
/// ("type 'double' is not a subtype of type 'bool?' in type cast").
///
/// The engine evidently sends some booleans as JSON numbers (M6-R4 item 5
/// proved it for a chain candidate's `ipv6`, which arrived as a `double` on
/// a real phone). Before this fix, feeding [EngineSnapshot.fromMap] a
/// realistic connected snapshot with ONE bool field replaced by a JSON
/// number threw the exact device message; after the fix the parse coerces
/// numbers/strings the same way M6-R4 item 5 did (num != 0 is true,
/// "true"/"1"/"yes" is true, null stays null) and the home screen parses
/// cleanly. The same wire-type mismatch is hardened in the failure info,
/// network settings, chain-profile ints and the other engine-data parsers.
Map<String, Object?> deviceSnapshot({
  Object? overrideKey,
  Object? overrideValue,
}) {
  final map = <String, Object?>{
    'phase': 'connected',
    'data_plane': 'connectIp',
    'transport': 'HTTP/3',
    'address_family': 'IPv4',
    'connected_at': '2026-11-27T04:54:00.000Z',
    'download_bytes_per_second': 576,
    'upload_bytes_per_second': 380,
    'downloaded_bytes': 123456,
    'uploaded_bytes': 65432,
    'reconnect_count': 0,
    'active_listeners': <Object?>['tun'],
    'active_frontends': <Object?>['tun'],
    'kill_switch_state': 'active',
    'platform_lockdown': false,
    'always_on': false,
    'exit_city': 'Osaka',
    'exit_country': 'Japan',
    'exit_country_code': 'JP',
    'exit_ipv4': '219.100.37.9',
    'exit_ipv6': null,
    'exit_fraud_score': 3,
    'exit_purity_residential': true,
    'exit_purity_broadcast': false,
    'vpn_gate': <String, Object?>{
      'stage': 'connected',
      'generation': 2,
      'current_server': <String, Object?>{
        'host': '219.100.37.9',
        'port': 1194,
        'country_code': 'JP',
      },
      'warp_stage': 'connected',
    },
    'chain_exit': <String, Object?>{
      'stage': 'connected',
      'generation': 2,
      'tcp_connect_verified': true,
      'current_profile': <String, Object?>{
        'id': 'p1',
        'revision': 'r1',
        'name': 'JP node',
        'protocol': 'openvpn',
        'endpoint': {'host': '219.100.37.9', 'port': 1194},
        'candidates': [
          {
            'endpoint': {'host': '219.100.37.9', 'port': 1194},
            'ipv6': false,
          },
        ],
      },
    },
  };
  if (overrideKey != null) map[overrideKey as String] = overrideValue;
  return map;
}

void main() {
  test('baseline device map parses cleanly', () {
    final snap = EngineSnapshot.fromMap(deviceSnapshot());
    expect(snap.isConnected, isTrue);
    expect(snap.exit.fraudScore, 3);
    expect(snap.exit.purityResidential, isTrue);
    expect(snap.exit.purityBroadcast, isFalse);
  });

  group('snapshot bool fields sent as JSON numbers (device red screen)', () {
    test('platform_lockdown 1.0 / 0.0', () {
      expect(
        EngineSnapshot.fromMap(
          deviceSnapshot(overrideKey: 'platform_lockdown', overrideValue: 1.0),
        ).platformLockdown,
        isTrue,
      );
      expect(
        EngineSnapshot.fromMap(
          deviceSnapshot(overrideKey: 'platform_lockdown', overrideValue: 0.0),
        ).platformLockdown,
        isFalse,
      );
    });

    test('always_on 1.0 / 0.0', () {
      expect(
        EngineSnapshot.fromMap(
          deviceSnapshot(overrideKey: 'always_on', overrideValue: 1.0),
        ).alwaysOn,
        isTrue,
      );
      expect(
        EngineSnapshot.fromMap(
          deviceSnapshot(overrideKey: 'always_on', overrideValue: 0.0),
        ).alwaysOn,
        isFalse,
      );
    });

    test('exit_purity_residential / exit_purity_broadcast as numbers', () {
      final snap = EngineSnapshot.fromMap(
        deviceSnapshot(
          overrideKey: 'exit_purity_residential',
          overrideValue: 1.0,
        ),
      );
      expect(snap.exit.purityResidential, isTrue);
      final snap2 = EngineSnapshot.fromMap(
        deviceSnapshot(
          overrideKey: 'exit_purity_broadcast',
          overrideValue: 1.0,
        ),
      );
      expect(snap2.exit.purityBroadcast, isTrue);
    });

    test('error_retryable 1.0 / 0.0', () {
      expect(
        EngineSnapshot.fromMap(
          deviceSnapshot(overrideKey: 'error_retryable', overrideValue: 1.0),
        ).errorRetryable,
        isTrue,
      );
      expect(
        EngineSnapshot.fromMap(
          deviceSnapshot(overrideKey: 'error_retryable', overrideValue: 0.0),
        ).errorRetryable,
        isFalse,
      );
    });

    test('failure retryable / fallback_allowed as numbers', () {
      final map = deviceSnapshot();
      map['failure'] = <String, Object?>{
        'code': 'CONNECT_FAILED',
        'stage': 'connect',
        'retryable': 1.0,
        'fallback_allowed': 0.0,
      };
      final snap = EngineSnapshot.fromMap(map);
      expect(snap.failure, isNotNull);
      expect(snap.failure!.retryable, isTrue);
      expect(snap.failure!.fallbackAllowed, isFalse);
    });

    test('string booleans coerce, unknown stays unknown', () {
      final snap = EngineSnapshot.fromMap(
        deviceSnapshot(overrideKey: 'platform_lockdown', overrideValue: 'yes'),
      );
      expect(snap.platformLockdown, isTrue);
      final snap2 = EngineSnapshot.fromMap(
        deviceSnapshot(
          overrideKey: 'exit_purity_residential',
          overrideValue: 'false',
        ),
      );
      expect(snap2.exit.purityResidential, isFalse);
      final snap3 = EngineSnapshot.fromMap(
        deviceSnapshot(
          overrideKey: 'exit_purity_residential',
          overrideValue: 'maybe',
        ),
      );
      expect(snap3.exit.purityResidential, isNull);
    });
  });

  group('other engine-data parsers on the same wire', () {
    test('NetworkSettingsState persisted as number', () {
      final state = NetworkSettingsState.fromMap(<String, Object?>{
        'source_epoch': 'test',
        'sequence': 1,
        'persisted': 1.0,
      });
      expect(state.persisted, isTrue);
      final state2 = NetworkSettingsState.fromMap(<String, Object?>{
        'source_epoch': 'test',
        'sequence': 1,
        'persisted': 0.0,
      });
      expect(state2.persisted, isFalse);
    });

    test('chain profile ints sent as JSON floats', () {
      final map = deviceSnapshot();
      final chain = map['chain_exit'] as Map<String, Object?>;
      chain['generation'] = 2.0;
      chain['attempt_count'] = 1.0;
      chain['candidate_count'] = 8.0;
      final profile = chain['current_profile'] as Map<String, Object?>;
      profile['mtu'] = 1420.0;
      (profile['endpoint'] as Map)['port'] = 1194.0;
      final snap = EngineSnapshot.fromMap(map);
      expect(snap.chainExit.generation, 2);
      expect(snap.chainExit.attemptCount, 1);
      expect(snap.chainExit.candidateCount, 8);
      expect(snap.chainExit.currentProfile?.mtu, 1420);
      expect(snap.chainExit.currentProfile?.port, 1194);
    });

    test('TransportFailureInfo parsed standalone with number booleans', () {
      final info = TransportFailureInfo.fromMap(<String, Object?>{
        'code': 'CONNECT_FAILED',
        'stage': 'connect',
        'retryable': 1.0,
        'fallback_allowed': 'yes',
      });
      expect(info.retryable, isTrue);
      expect(info.fallbackAllowed, isTrue);
    });

    test('update / per-app / platform prefs booleans as numbers', () {
      expect(
        UpdateCheckResult.fromMap(<String, Object?>{
          'available': 1.0,
        }).available,
        isTrue,
      );
      expect(
        PerAppProxySettings.fromMap(<String, Object?>{'enabled': 0.0}).enabled,
        isFalse,
      );
      final app = InstalledAppInfo.fromMap(<String, Object?>{
        'package_name': 'com.example',
        'is_system': 1.0,
        'has_internet': 0.0,
      });
      expect(app.isSystem, isTrue);
      expect(app.hasInternet, isFalse);
      final prefs = PlatformPreferences.fromMap(<String, Object?>{
        'start_on_boot': 1.0,
        'close_to_tray': 'false',
      });
      expect(prefs.startOnBoot, isTrue);
      expect(prefs.closeToTray, isFalse);
    });

    test('scenario applied_matches as number', () {
      final state = ScenarioCatalog.fromMap(<String, Object?>{
        'runtime_observed': true,
        'observation_session_id': 's1',
        'source_epoch': 'e1',
        'state': <String, Object?>{'applied_matches': 1.0},
      });
      expect(state.appliedMatches, isTrue);
    });
  });
}
