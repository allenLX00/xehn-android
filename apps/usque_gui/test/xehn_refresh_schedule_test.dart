import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/vpngate_models.dart';
import 'package:usque/xehn_refresh_schedule.dart';

void main() {
  test('refresh backoff, early requests and manual recovery', () {
    final schedule = XehnRefreshSchedule();
    final now = DateTime.utc(2026, 1, 1);
    for (final minutes in [2, 4, 8, 15, 15]) {
      expect(schedule.failed(now), minutes == 2);
      expect(schedule.retryAt, now.add(Duration(minutes: minutes)));
      expect(schedule.due(now, connected: true, early: true), isFalse);
    }
    schedule.succeeded(now);
    expect(schedule.failures, 0);
    expect(schedule.due(now, connected: true, early: true), isTrue);
    final ten = now.add(const Duration(minutes: 10));
    expect(schedule.due(ten, connected: true, early: false), isTrue);
    expect(schedule.due(ten, connected: false, early: false), isFalse);
    expect(
      schedule.due(
        now.add(const Duration(minutes: 15)),
        connected: false,
        early: false,
      ),
      isTrue,
    );
  });

  test('region selection survives round trip; explicit pin clears auto', () {
    const gate = VpnGateSettings(
      enabled: true,
      automatic: true,
      serverId: 'node',
      configSha256: 'hash',
    );
    expect(VpnGateSettings.fromMap(gate.toMap()), gate);
    expect(gate.copyWith(enabled: false).automatic, isTrue);
    const node = VpnGateServer(
      id: 'node',
      hostname: 'node',
      ip: '1.1.1.1',
      configSha256: 'hash',
    );
    expect(gate.copyWith(server: node).automatic, isFalse);
    expect(const VpnGateSettings().automatic, isFalse);
  });
}
