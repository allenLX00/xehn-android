import 'package:flutter/foundation.dart';
part 'vpngate_pool_models.dart';

class VpnGateSettings {
  const VpnGateSettings({
    this.enabled = false,
    this.automatic = false,
    this.serverId = '',
    this.configSha256 = '',
  });
  final bool enabled;
  final bool automatic;
  final String serverId, configSha256;
  bool get hasSelection => serverId.isNotEmpty && configSha256.isNotEmpty;
  VpnGateSettings copyWith({
    bool? enabled,
    bool? automatic,
    VpnGateServer? server,
  }) => VpnGateSettings(
    enabled: enabled ?? this.enabled,
    automatic: automatic ?? (server == null && this.automatic),
    serverId: server?.id ?? serverId,
    configSha256: server?.configSha256 ?? configSha256,
  );
  factory VpnGateSettings.fromMap(Map<Object?, Object?> map) {
    final selection = map['selection'] is Map ? map['selection'] as Map : map;
    return VpnGateSettings(
      enabled: map['enabled'] == true,
      automatic: map['automatic'] == true,
      serverId: selection['server_id'] as String? ?? '',
      configSha256: selection['config_sha256'] as String? ?? '',
    );
  }
  Map<String, Object?> toMap() => {
    'enabled': enabled,
    if (automatic) 'automatic': true,
    'selection': hasSelection
        ? {'server_id': serverId, 'config_sha256': configSha256}
        : null,
  };
  @override
  bool operator ==(Object other) =>
      other is VpnGateSettings &&
      enabled == other.enabled &&
      automatic == other.automatic &&
      serverId == other.serverId &&
      configSha256 == other.configSha256;
  @override
  int get hashCode => Object.hash(enabled, automatic, serverId, configSha256);
}

class VpnGateServer {
  const VpnGateServer({
    required this.id,
    required this.ip,
    required this.hostname,
    required this.configSha256,
    this.countryCode,
    this.countryName,
    this.score,
    this.pingMs,
    this.tcpPort,
    this.speedBps,
    this.sessions,
    this.unsupportedReason,
    this.pool,
    this.favorite,
  });
  final String id, ip, hostname, configSha256;
  final String? countryCode, countryName, unsupportedReason;
  final int? score, pingMs, tcpPort, speedBps, sessions;
  final VpnGatePoolMetadata? pool;
  final VpnGateFavoriteMetadata? favorite;
  factory VpnGateServer.fromMap(Map<Object?, Object?> map) => VpnGateServer(
    id: map['id'] as String? ?? '',
    ip: map['ip'] as String? ?? '',
    hostname: map['hostname'] as String? ?? '',
    configSha256: map['config_sha256'] as String? ?? '',
    countryCode: _text(map['country_code']),
    countryName: _text(map['country_name']),
    score: (map['score'] as num?)?.toInt(),
    pingMs: (map['ping_ms'] as num?)?.toInt(),
    tcpPort: switch (map['tcp_probe_port']) {
      final int port when port >= 1 && port <= 65535 => port,
      _ => null,
    },
    speedBps: (map['speed_bps'] as num?)?.toInt(),
    sessions: (map['num_vpn_sessions'] as num?)?.toInt(),
    unsupportedReason: _text(map['unsupported_reason']),
    pool: map['pool'] is Map
        ? VpnGatePoolMetadata.fromMap(map['pool'] as Map)
        : null,
    favorite: map['favorite'] is Map
        ? VpnGateFavoriteMetadata.fromMap(map['favorite'] as Map)
        : null,
  );
  bool matches(VpnGateSettings settings) =>
      id == settings.serverId && configSha256 == settings.configSha256;
  @override
  bool operator ==(Object other) =>
      other is VpnGateServer &&
      id == other.id &&
      ip == other.ip &&
      hostname == other.hostname &&
      configSha256 == other.configSha256 &&
      countryCode == other.countryCode &&
      countryName == other.countryName &&
      score == other.score &&
      pingMs == other.pingMs &&
      tcpPort == other.tcpPort &&
      speedBps == other.speedBps &&
      sessions == other.sessions &&
      unsupportedReason == other.unsupportedReason &&
      pool == other.pool &&
      favorite == other.favorite;
  @override
  int get hashCode => Object.hash(
    id,
    ip,
    hostname,
    configSha256,
    countryCode,
    countryName,
    score,
    pingMs,
    tcpPort,
    speedBps,
    sessions,
    unsupportedReason,
    pool,
    favorite,
  );
}

class VpnGateCountry {
  const VpnGateCountry({this.code, this.name, required this.count});
  final String? code, name;
  final int count;
  factory VpnGateCountry.fromMap(Map<Object?, Object?> map) => VpnGateCountry(
    code: _text(map['country_code']),
    name: _text(map['country_name']),
    count: (map['server_count'] as num?)?.toInt() ?? 0,
  );
}

class VpnGateNetwork {
  const VpnGateNetwork({
    this.ipv4,
    this.ipv6,
    this.dnsServers = const [],
    this.mtu = 0,
  });
  final String? ipv4, ipv6;
  final List<String> dnsServers;
  final int mtu;
  factory VpnGateNetwork.fromMap(Map<Object?, Object?> map) => VpnGateNetwork(
    ipv4: _text(map['ipv4']),
    ipv6: _text(map['ipv6']),
    dnsServers: List<String>.unmodifiable(
      (map['dns_servers'] as List?)?.cast<String>() ?? const [],
    ),
    mtu: (map['mtu'] as num?)?.toInt() ?? 0,
  );
  @override
  bool operator ==(Object other) =>
      other is VpnGateNetwork &&
      ipv4 == other.ipv4 &&
      ipv6 == other.ipv6 &&
      mtu == other.mtu &&
      listEquals(dnsServers, other.dnsServers);
  @override
  int get hashCode => Object.hash(ipv4, ipv6, mtu, Object.hashAll(dnsServers));
}

typedef VpnGateExitQuality = ({
  String ipv4,
  int ippureScore,
  String ping0Shared,
});

VpnGateExitQuality? _exitQuality(Map<Object?, Object?> gate) {
  final value = gate['exit_quality'];
  if (gate['stage'] != 'connected' ||
      ((gate['generation'] as num?)?.toInt() ?? 0) <= 0 ||
      value is! Map) {
    return null;
  }
  final ip = value['ipv4'];
  final score = value['ippure_score'];
  final shared = value['ping0_shared'];
  if (ip is! String ||
      ip.isEmpty ||
      score is! num ||
      !(score >= 0 && score < 10) ||
      score != score.toInt() ||
      shared is! String ||
      !RegExp(r'^(?:[1-9]|10)(?:-(?:[1-9]|10))?$').hasMatch(shared)) {
    return null;
  }
  final range = shared.split('-');
  if (int.parse(range.first) > int.parse(range.last)) return null;
  return (ipv4: ip, ippureScore: score.toInt(), ping0Shared: shared);
}

class VpnGateStatus {
  const VpnGateStatus({
    this.stage = 'disabled',
    this.generation = 0,
    this.exitQuality,
    this.server,
    this.network,
    this.failure,
    this.warpStage,
  });
  final String stage;
  final int generation;
  final VpnGateExitQuality? exitQuality;
  final VpnGateServer? server;
  final VpnGateNetwork? network;
  final String? failure, warpStage;
  bool get connected => stage == 'connected';
  factory VpnGateStatus.fromMap(Map<Object?, Object?> map) => VpnGateStatus(
    stage: map['stage'] as String? ?? 'disabled',
    generation: (map['generation'] as num?)?.toInt() ?? 0,
    exitQuality: _exitQuality(map),
    server: map['current_server'] is Map
        ? VpnGateServer.fromMap(map['current_server'] as Map)
        : null,
    network: map['network'] is Map
        ? VpnGateNetwork.fromMap(map['network'] as Map)
        : null,
    failure: _text(map['failure']),
    warpStage: _text(map['warp_stage']),
  );
  @override
  bool operator ==(Object other) =>
      other is VpnGateStatus &&
      stage == other.stage &&
      generation == other.generation &&
      exitQuality == other.exitQuality &&
      server == other.server &&
      network == other.network &&
      failure == other.failure &&
      warpStage == other.warpStage;
  @override
  int get hashCode => Object.hash(
    stage,
    generation,
    exitQuality,
    server,
    network,
    failure,
    warpStage,
  );
}

class VpnGateDirectory {
  const VpnGateDirectory({
    this.servers = const [],
    this.countries = const [],
    this.total = 0,
    this.sourceCount = 0,
    this.fetchedAt,
    this.sourceUrl,
    this.refreshStage = 'idle',
    this.refreshRequested = false,
    this.refreshMode,
    this.failures = const [],
    this.diagnostics = const [],
    this.cached = false,
    this.status = const VpnGateStatus(),
    this.savedServer,
    this.favoriteCount = 0,
    this.sourceFetchedAt,
    this.nodeProgress = const VpnGateNodeProgress(),
  });
  final List<VpnGateServer> servers;
  final List<VpnGateCountry> countries;
  final int total, sourceCount;
  final DateTime? fetchedAt;
  final String? sourceUrl;
  final String refreshStage;
  final bool refreshRequested;

  /// M6-R6: refresh path reported by the engine for the current/last
  /// directory refresh: 'live' (already-connected WARP session), 'headless'
  /// (fresh temporary WARP session), 'fast_fail' (WARP not connected, the
  /// refresh refused immediately). Null when the engine did not report one.
  final String? refreshMode;
  final List<String> failures, diagnostics;
  final bool cached;
  final VpnGateStatus status;
  final VpnGateServer? savedServer;
  final int favoriteCount;
  final DateTime? sourceFetchedAt;
  final VpnGateNodeProgress nodeProgress;
  bool get refreshing =>
      !const ['idle', 'complete', 'failed', 'cancelled'].contains(refreshStage);
  factory VpnGateDirectory.fromMap(Map<Object?, Object?> map) =>
      VpnGateDirectory(
        favoriteCount: (map['favorite_count'] as num?)?.toInt() ?? 0,
        sourceFetchedAt: DateTime.tryParse(
          map['source_fetched_at'] as String? ?? '',
        ),
        nodeProgress: map['node_progress'] is Map
            ? VpnGateNodeProgress.fromMap(map['node_progress'] as Map)
            : const VpnGateNodeProgress(),
        servers: List<VpnGateServer>.unmodifiable(
          (map['servers'] as List? ?? const []).map(
            (e) => VpnGateServer.fromMap(e as Map),
          ),
        ),
        countries: List<VpnGateCountry>.unmodifiable(
          (map['countries'] as List? ?? const []).map(
            (e) => VpnGateCountry.fromMap(e as Map),
          ),
        ),
        total: (map['total'] as num?)?.toInt() ?? 0,
        sourceCount: (map['source_server_count'] as num?)?.toInt() ?? 0,
        fetchedAt: map['fetched_at_unix_ms'] is num
            ? DateTime.fromMillisecondsSinceEpoch(
                (map['fetched_at_unix_ms'] as num).toInt(),
                isUtc: true,
              )
            : null,
        sourceUrl: _text(map['source_url']),
        refreshStage: map['refresh_stage'] as String? ?? 'idle',
        refreshRequested: map['refresh_requested'] == true,
        refreshMode: map['refresh_mode'] as String?,
        failures: List<String>.unmodifiable(
          (map['refresh_failures'] as List?)?.cast<String>() ?? const [],
        ),
        diagnostics: List<String>.unmodifiable(
          (map['refresh_diagnostics'] as List?)?.whereType<String>() ??
              const <String>[],
        ),
        cached: map['cached'] == true,
        status: map['status'] is Map
            ? VpnGateStatus.fromMap(map['status'] as Map)
            : const VpnGateStatus(),
        savedServer: map['saved_server'] is Map
            ? VpnGateServer.fromMap(map['saved_server'] as Map)
            : null,
      );
}

String? _text(Object? value) =>
    value is String && value.isNotEmpty ? value : null;
