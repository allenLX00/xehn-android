import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/vpngate_models.dart';
import 'package:usque/xehn_gate_diagnostics.dart';
import 'package:usque/xehn_gate_policy.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'native WARP result is accepted only for requested IDs and path',
    () async {
      const channel = MethodChannel('io.github.georgexie2333.usque/engine');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final diagnostics = XehnGateDiagnostics();
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        diagnostics.dispose();
      });
      const node = VpnGateServer(
        id: 'relay',
        ip: '8.8.8.8',
        hostname: 'relay',
        configSha256: 'hash',
        countryCode: 'JP',
        tcpPort: 443,
      );
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'probeXehnVpnGate');
        expect((call.arguments as Map)['probe_country'], 'JP');
        return {
          'probe_path': 'warp',
          'probes': [
            {'id': 'relay', 'latency_ms': 23},
          ],
        };
      });
      await diagnostics.probeWarpBatch([node], 'JP');
      expect(diagnostics.freshRtt('relay'), 23);
      diagnostics.resetNetworkProbes();
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => {
          'probe_path': 'physical',
          'probes': [
            {'id': 'relay', 'latency_ms': 1},
          ],
        },
      );
      await expectLater(
        diagnostics.probeWarpBatch([node], 'JP'),
        throwsStateError,
      );
      expect(diagnostics.freshRtt('relay'), isNull);
    },
  );
  test('never create TCP sockets for special-use IPs', () {
    expect(XehnGateDiagnostics.isPublicIpv4('127.0.0.1'), isFalse);
    expect(XehnGateDiagnostics.isPublicIpv4('10.1.1.1'), isFalse);
    expect(XehnGateDiagnostics.isPublicIpv4('192.168.1.2'), isFalse);
    expect(XehnGateDiagnostics.isPublicIpv4('198.51.100.7'), isFalse);
    expect(XehnGateDiagnostics.isPublicIpv4('192.88.99.1'), isFalse);
    expect(XehnGateDiagnostics.isPublicIpv4('8.8.8.8'), isTrue);
  });

  test('XEHN known access ISP, unrecognised owner stays unknown', () {
    expect(
      XehnGateDiagnostics.classifyCompanyName('Comcast Cable'),
      XehnIpClass.residential,
    );
    expect(
      XehnGateDiagnostics.classifyCompanyName('Amazon AWS Hosting'),
      XehnIpClass.datacenter,
    );
    expect(
      XehnGateDiagnostics.classifyCompanyName('Unrecognised Example Inc.'),
      XehnIpClass.unknown,
    );
    expect(XehnGateDiagnostics.classifyCompanyName(''), XehnIpClass.unknown);
  });
}
