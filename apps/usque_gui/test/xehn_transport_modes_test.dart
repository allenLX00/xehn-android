import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/app_models.dart';
import 'package:usque/xehn_transport_modes.dart';

void main() {
  final base = UsqueProfile(
    id: UsqueProfile.defaultProfileId,
    name: 'Japan family broadband',
    vpnGate: const VpnGateSettings(enabled: true),
    killSwitch: true,
  );

  test('native modes map to supported Usque transport policies', () {
    expect(XehnMobileMode.automatic.nativeTransport, TransportPolicy.automatic);
    expect(XehnMobileMode.masqueH3.nativeTransport, TransportPolicy.http3);
    expect(XehnMobileMode.masqueH2.nativeTransport, TransportPolicy.http2);
  });

  test('AUTO enables endpoint race when allowed', () {
    final fixed = base.copyWith(endpointSelection: EndpointSelection.custom);
    final selected = planXehnMobileMode(
      fixed,
      XehnMobileMode.automatic,
      automaticEndpointsAvailable: true,
      isZeroTrust: false,
    );
    expect(selected.endpointSelection, EndpointSelection.automatic);
    expect(selected.transport, TransportPolicy.automatic);
    expect(selected.dataPlane, DataPlaneMode.connectIp);
  });

  test('custom / Zero Trust endpoint does not silently change', () {
    final fixed = base.copyWith(endpointSelection: EndpointSelection.custom);
    final selected = planXehnMobileMode(
      fixed,
      XehnMobileMode.automatic,
      automaticEndpointsAvailable: true,
      isZeroTrust: true,
    );
    expect(selected.endpointSelection, EndpointSelection.custom);
  });

  test('switching base transport preserves VPN Gate and Kill Switch', () {
    final originalGate = base.vpnGate;
    final h2 = planXehnMobileMode(
      base,
      XehnMobileMode.masqueH2,
      automaticEndpointsAvailable: true,
      isZeroTrust: false,
    );
    expect(h2.vpnGate, originalGate);
    expect(h2.killSwitch, isTrue);
    expect(h2.transport, TransportPolicy.http2);
  });

  test('unimplemented base engines fail closed', () {
    for (final mode in [
      XehnMobileMode.wireGuard,
      XehnMobileMode.amneziaWg,
      XehnMobileMode.gool,
    ]) {
      expect(mode.nativeBaseAvailable, isFalse);
      expect(
        () => planXehnMobileMode(
          base,
          mode,
          automaticEndpointsAvailable: true,
          isZeroTrust: false,
        ),
        throwsStateError,
      );
    }
  });
}
