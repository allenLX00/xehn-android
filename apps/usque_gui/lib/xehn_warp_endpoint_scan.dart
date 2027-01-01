import 'dart:convert';

import 'package:flutter/services.dart';

/// One WARP WireGuard endpoint measured by a real WireGuard handshake.
class XehnWarpEndpoint {
  const XehnWarpEndpoint({required this.endpoint, required this.rttMs});

  final String endpoint;
  final int rttMs;
}

/// Run the one-tap endpoint scan on Android. The native side sends real
/// WireGuard Handshake Initiations over direct UDP sockets, ranks endpoints
/// by RTT and persists the result to the 6-hour cache consumed by the
/// WireGuard base tunnel. Returns an empty list when unavailable (VPN active,
/// missing plugin or no reachable endpoint).
Future<List<XehnWarpEndpoint>> scanXehnWarpEndpoints({
  bool includeExtraPorts = false,
  int maxCandidates = 64,
}) async {
  const channel = MethodChannel('io.github.georgexie2333.usque/engine');
  try {
    final raw = await channel.invokeMethod<Object?>('scanWarpEndpoints', {
      'includeExtraPorts': includeExtraPorts,
      'maxCandidates': maxCandidates,
    });
    if (raw is! String || raw.isEmpty) return const <XehnWarpEndpoint>[];
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const <XehnWarpEndpoint>[];
    final results = <XehnWarpEndpoint>[];
    for (final item in decoded) {
      if (item is Map && item['endpoint'] is String && item['rtt_ms'] is num) {
        results.add(
          XehnWarpEndpoint(
            endpoint: item['endpoint'] as String,
            rttMs: (item['rtt_ms'] as num).toInt(),
          ),
        );
      }
    }
    results.sort((a, b) => a.rttMs.compareTo(b.rttMs));
    return results;
  } on MissingPluginException {
    return const <XehnWarpEndpoint>[];
  } on PlatformException {
    return const <XehnWarpEndpoint>[];
  } on FormatException {
    return const <XehnWarpEndpoint>[];
  }
}
