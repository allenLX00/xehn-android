import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/vpngate_models.dart';
import 'package:usque/xehn_gate_policy.dart';

VpnGateServer node(
  String id,
  String country, {
  int speed = 100,
  int ping = 50,
  String tcp = 'unknown',
  String ip = '198.51.100.1',
  int? tcpPort,
}) => VpnGateServer(
  id: id,
  ip: ip,
  hostname: '$id.example',
  configSha256: 'a' * 64,
  countryCode: country,
  speedBps: speed,
  pingMs: ping,
  tcpPort: tcpPort,
  pool: VpnGatePoolMetadata(tcpStatus: tcp),
);

void main() {
  test('M6 samples healthy unknown before cooldown and datacenter', () {
    final now = DateTime.utc(2026, 11, 26);
    final nodes = [
      node('bad', 'JP', ip: '8.8.8.1', tcpPort: 443),
      node('dc', 'JP', ip: '8.8.8.2', tcpPort: 443),
      node('fresh', 'JP', ip: '8.8.8.3', tcpPort: 443),
    ];
    final result = XehnGatePolicy.sampleForDeviceProbe(
      nodes,
      countryCode: 'JP',
      limit: 1,
      lastGoodId: 'bad',
      failedAt: {'bad': now},
      now: now,
      ipClasses: {'8.8.8.2': XehnIpClass.datacenter},
    );
    expect(result.single.id, 'fresh');
  });
  test('country filtering precedes the 200 cap', () {
    final jp = List.generate(230, (i) => node('jp$i', 'JP'));
    final us = List.generate(220, (i) => node('us$i', 'US'));
    final output = XehnGatePolicy.rank(
      servers: [...jp, ...us],
      countryCode: 'US',
    );
    expect(output.length, 200);
    expect(output.every((s) => s.countryCode == 'US'), isTrue);
  });

  test('foreign fixed and last-good nodes cannot escape the country lock', () {
    final us = node('us', 'US');
    final result = XehnGatePolicy.rank(
      servers: [node('jp', 'JP'), us],
      countryCode: 'US',
      pinnedId: 'jp',
      lastGoodId: 'jp',
    );
    expect(result.map((e) => e.id).toList(), ['us']);
  });

  test('temporary failures are demoted but remain a last resort', () {
    final now = DateTime.utc(2026, 11, 25);
    final ranked = XehnGatePolicy.rank(
      servers: [node('bad', 'US', speed: 999), node('good', 'US', speed: 1)],
      countryCode: 'US',
      now: now,
      failedAt: {'bad': now.subtract(const Duration(minutes: 1))},
    );
    expect(ranked.map((e) => e.id).toList(), ['good', 'bad']);
    final only = XehnGatePolicy.rank(
      servers: [node('bad', 'US')],
      countryCode: 'US',
      now: now,
      failedAt: {'bad': now},
    );
    expect(only.single.id, 'bad');
  });

  test(
    'Android live-only ranking does not read historical directory probes',
    () {
      final ranked = XehnGatePolicy.rank(
        countryCode: 'US',
        servers: [
          node('historical', 'US', tcp: 'reachable', speed: 900, ping: 1),
          node('actual', 'US', tcp: 'unreachable', speed: 1, ping: 800),
        ],
        localLatencyMs: const {'actual': 48},
        requireDeviceMeasurement: true,
      );
      expect(ranked.map((e) => e.id).toList(), ['actual']);
    },
  );

  test('access ISP candidates outrank a prior successful datacenter', () {
    final ranked = XehnGatePolicy.rank(
      countryCode: 'US',
      servers: [
        node('data', 'US', speed: 900, ip: '198.51.100.2'),
        node('home', 'US', speed: 1, ip: '198.51.100.1'),
      ],
      // Synthetic ISP hints; not a verified residential endpoint.
      lastGoodId: 'data',
      verifiedClasses: const {
        '198.51.100.1': XehnIpClass.residential,
        '198.51.100.2': XehnIpClass.datacenter,
      },
    );
    expect(ranked.first.id, 'home');
  });

  test('local latency wins without using historical speed or ping', () {
    final ranked = XehnGatePolicy.rank(
      countryCode: 'US',
      servers: [node('slow', 'US'), node('fast', 'US')],
      localLatencyMs: const {'slow': 250, 'fast': 35},
    );
    expect(ranked.first.id, 'fast');
  });

  test('XEHN local probe sampler respects 200 and includes last-good', () {
    final jp = List.generate(
      250,
      (i) => node('jp$i', 'JP', tcpPort: 443, ip: '8.8.8.${i + 1}'),
    );
    final sampled = XehnGatePolicy.sampleForDeviceProbe(
      jp,
      countryCode: 'JP',
      lastGoodId: 'jp150',
    );
    expect(sampled.length, 16);
    expect(sampled.first.id, 'jp150');
    expect(sampled.every((n) => n.countryCode == 'JP'), isTrue);
    expect(sampled.any((n) => n.id == 'jp249'), isFalse);
  });

  test(
    'sampler filters country and deduplicates endpoints before the probe cap',
    () {
      final us = List.generate(
        200,
        (i) => node('us$i', 'US', tcpPort: 443, ip: '9.9.9.${i + 1}'),
      );
      final jp = List.generate(
        30,
        (i) => node('jp$i', 'JP', tcpPort: 443, ip: '8.8.8.${i + 1}'),
      );
      final sampled = XehnGatePolicy.sampleForDeviceProbe(
        [...us, node('duplicate', 'JP', tcpPort: 443, ip: '8.8.8.1'), ...jp],
        countryCode: 'JP',
        limit: 200,
      );
      expect(sampled.length, 20);
      expect(sampled.every((n) => n.countryCode == 'JP'), isTrue);
      expect(
        sampled.map((n) => (n.ip, n.tcpPort)).toSet().length,
        sampled.length,
      );
    },
  );

  test('small pools do not invent candidates or accept invalid ports', () {
    final sampled = XehnGatePolicy.sampleForDeviceProbe([
      node('a', 'JP', tcpPort: 443, ip: '8.8.8.1'),
      node('missing', 'JP', ip: '8.8.8.2'),
      node('bad', 'JP', tcpPort: 65536, ip: '8.8.8.3'),
      node('foreign', 'US', tcpPort: 443, ip: '8.8.8.4'),
    ], countryCode: 'JP');
    expect(sampled.map((n) => n.id), ['a']);
  });

  test('fresh faster relay beats last good within the same IP class', () {
    final ranked = XehnGatePolicy.rank(
      countryCode: 'JP',
      servers: [node('slow', 'JP'), node('fast', 'JP')],
      lastGoodId: 'slow',
      localLatencyMs: const {'slow': 90, 'fast': 12},
      requireDeviceMeasurement: true,
    );
    expect(ranked.first.id, 'fast');
  });

  test('prefer reachable home, then lowest latency within home tier', () {
    final ranked = XehnGatePolicy.rank(
      countryCode: 'JP',
      servers: [
        node('homeSlow', 'JP', ip: '8.8.8.1'),
        node('homeFast', 'JP', ip: '8.8.8.2'),
        node('data', 'JP', ip: '8.8.8.3'),
        node('unreachable', 'JP', ip: '8.8.8.4'),
      ],
      verifiedClasses: const {
        '8.8.8.1': XehnIpClass.residential,
        '8.8.8.2': XehnIpClass.residential,
        '8.8.8.3': XehnIpClass.datacenter,
        '8.8.8.4': XehnIpClass.residential,
      },
      localLatencyMs: const {'homeSlow': 80, 'homeFast': 30, 'data': 5},
      requireDeviceMeasurement: true,
    );
    expect(ranked.map((n) => n.id), ['homeFast', 'homeSlow', 'data']);
  });

  test('XEHN local only returns empty when no fresh samples', () {
    expect(
      XehnGatePolicy.rank(
        countryCode: 'JP',
        servers: [node('jp', 'JP', ping: 1, speed: 900)],
        requireDeviceMeasurement: true,
      ),
      isEmpty,
    );
  });

  test('port bridge data is accepted only as valid integer', () {
    for (final value in [443, 65535, 0, -1, 65536, '443', 443.5, null]) {
      final result = VpnGateServer.fromMap({'tcp_probe_port': value});
      expect(
        result.tcpPort,
        value is int && value > 0 && value <= 65535 ? value : null,
      );
    }
  });

  test('invalid and zero device latencies do not qualify for auto-pick', () {
    final ranked = XehnGatePolicy.rank(
      countryCode: 'JP',
      servers: [node('zero', 'JP'), node('negative', 'JP'), node('good', 'JP')],
      localLatencyMs: const {'zero': 0, 'negative': -1, 'good': 5},
      requireDeviceMeasurement: true,
    );
    expect(ranked.map((node) => node.id), ['good']);
  });

  test('unknown and all-country are not valid hard country choices', () {
    expect(
      XehnGatePolicy.rank(servers: [node('a', 'US')], countryCode: 'ALL'),
      isEmpty,
    );
    expect(XehnGatePolicy.ipClass(node('a', 'US')), XehnIpClass.unknown);
  });
}
