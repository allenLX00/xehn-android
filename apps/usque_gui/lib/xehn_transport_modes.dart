// XEHN Android protocol policy. This file deliberately separates WARP base
// transports from Usque chain exits. Unsupported backends are never mapped
// to MASQUE merely to make a selector appear functional.
import 'models/app_models.dart';

enum XehnMobileMode {
  automatic('自动优选', 'MASQUE · HTTP/3 / HTTP/2'),
  masqueH3('MASQUE H3', 'QUIC · UDP'),
  masqueH2('MASQUE H2', 'TLS · TCP'),
  wireGuard('WireGuard', '需独立 WARP WireGuard 基础隧道'),
  amneziaWg('AWG', '需 AmneziaWG 基础隧道'),
  gool('GOOL', '需嵌套 WireGuard 隧道');

  const XehnMobileMode(this.label, this.description);
  final String label;
  final String description;

  /// Only three native Usque 0.3.5 MASQUE modes are usable as a base tunnel.
  bool get nativeBaseAvailable => switch (this) {
    automatic || masqueH3 || masqueH2 => true,
    _ => false,
  };

  TransportPolicy get nativeTransport => switch (this) {
    automatic => TransportPolicy.automatic,
    masqueH3 => TransportPolicy.http3,
    masqueH2 => TransportPolicy.http2,
    _ => throw StateError('This mode needs a separate Android base engine'),
  };

  static XehnMobileMode? fromProfile(UsqueProfile profile) {
    if (profile.dataPlane != DataPlaneMode.connectIp) return null;
    return switch (profile.transport) {
      TransportPolicy.automatic => automatic,
      TransportPolicy.http3 => masqueH3,
      TransportPolicy.http2 => masqueH2,
    };
  }
}

/// Construct an actual Usque network edit, not a UI-only selection.
///
/// Preserve country lock, VPN Gate server, proxy, DNS and Kill Switch.
/// When explicitly choosing Auto, opt into Usque's endpoint race only if the
/// engine/account permits it and no user-owned preset endpoint is in force.
UsqueProfile planXehnMobileMode(
  UsqueProfile profile,
  XehnMobileMode mode, {
  required bool automaticEndpointsAvailable,
  required bool isZeroTrust,
}) {
  if (!mode.nativeBaseAvailable) {
    throw StateError('No usable WARP base tunnel implementation: ${mode.name}');
  }
  final enableRace =
      mode == XehnMobileMode.automatic &&
      automaticEndpointsAvailable &&
      !isZeroTrust &&
      profile.endpointPresetRegion == null;
  return profile.copyWith(
    dataPlane: DataPlaneMode.connectIp,
    transport: mode.nativeTransport,
    endpointSelection: enableRace
        ? EndpointSelection.automatic
        : profile.endpointSelection,
  );
}
