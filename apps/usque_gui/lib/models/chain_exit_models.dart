import 'package:flutter/foundation.dart';

enum ChainSource {
  openvpnCustom('openvpn_custom', 'OpenVPN'),
  wireguardCustom('wireguard_custom', 'WireGuard'),
  warpWireguard('warp_wireguard', 'WARP via WireGuard'),
  vpnGate('vpn_gate', 'VPN Gate'),
  httpProxy('http_proxy', 'HTTP'),
  socks5Proxy('socks5_proxy', 'SOCKS5'),
  protonVpn('proton_vpn', 'Proton VPN'),
  // M6-R9 Psiphon: a service exit like Proton/VPN Gate — no profile, the
  // region is the only selection ("" = automatic).
  psiphonVpn('psiphon_vpn', 'Psiphon');

  const ChainSource(this.wire, this.label);
  final String wire;
  final String label;
  bool get isProxy => this == httpProxy || this == socks5Proxy;
  bool get isWireguard =>
      this == wireguardCustom || this == warpWireguard || this == protonVpn;
  static ChainSource parse(Object? value) => ChainSource.values.firstWhere(
    (source) => source.wire == value,
    orElse: () => throw const FormatException('Unknown chain source'),
  );
}

@immutable
class ChainExitSettings {
  const ChainExitSettings({
    this.enabled = false,
    this.source = ChainSource.openvpnCustom,
    this.profileId,
    this.revision,
    this.endpointOverride,
    this.protonServerId,
    this.psiphonRegionId,
  });
  final bool enabled;
  final ChainSource source;
  final String? profileId;
  final String? revision;
  final ChainEndpoint? endpointOverride;

  /// Null inherits the account preference; empty explicitly selects Automatic.
  final String? protonServerId;

  /// M6-R9 Psiphon egress region (ISO 3166-1 alpha-2, upper-case).
  /// Null = never set; empty explicitly selects Automatic.
  final String? psiphonRegionId;
  factory ChainExitSettings.fromMap(Map<Object?, Object?> map) =>
      ChainExitSettings(
        enabled: map['enabled'] == true,
        source: ChainSource.parse(map['source'] ?? 'openvpn_custom'),
        profileId: _reference(map['profile_id']),
        revision: _reference(map['revision']),
        protonServerId: map['proton_server_id'] as String?,
        psiphonRegionId: map['psiphon_region_id'] as String?,
        endpointOverride: map['endpoint_override'] is Map
            ? ChainEndpoint.fromMap(map['endpoint_override'] as Map)
            : map['endpoint_override_ip'] is String
            ? ChainEndpoint(
                map['endpoint_override_ip'] as String,
                _asInt(map['endpoint_override_port']) ?? 0,
              )
            : null,
      );
  static String? _reference(Object? value) =>
      value is String && value.isNotEmpty ? value : null;
  Map<String, Object?> toMap() => {
    'enabled': enabled,
    'source': source.wire,
    'profile_id': profileId,
    'revision': revision,
    if (protonServerId != null) 'proton_server_id': protonServerId,
    if (psiphonRegionId != null) 'psiphon_region_id': psiphonRegionId,
    'endpoint_override': endpointOverride == null
        ? null
        : {'host': endpointOverride!.host, 'port': endpointOverride!.port},
  };
  ChainExitSettings copyWith({
    bool? enabled,
    String? profileId,
    String? revision,
    bool clearSelection = false,
    ChainEndpoint? endpointOverride,
    bool clearEndpoint = false,
    String? protonServerId,
    bool clearProtonServer = false,
    String? psiphonRegionId,
    bool clearPsiphonRegion = false,
  }) => ChainExitSettings(
    enabled: enabled ?? this.enabled,
    source: source,
    profileId: clearSelection ? null : profileId ?? this.profileId,
    revision: clearSelection ? null : revision ?? this.revision,
    protonServerId: clearSelection || clearProtonServer
        ? null
        : protonServerId ??
              (profileId != null && profileId != this.profileId
                  ? null
                  : this.protonServerId),
    psiphonRegionId: clearSelection || clearPsiphonRegion
        ? null
        : psiphonRegionId ?? this.psiphonRegionId,
    endpointOverride: clearSelection || clearEndpoint
        ? null
        : endpointOverride ?? this.endpointOverride,
  );
  @override
  bool operator ==(Object other) =>
      other is ChainExitSettings &&
      enabled == other.enabled &&
      source == other.source &&
      profileId == other.profileId &&
      revision == other.revision &&
      protonServerId == other.protonServerId &&
      psiphonRegionId == other.psiphonRegionId &&
      endpointOverride == other.endpointOverride;
  @override
  int get hashCode => Object.hash(
    enabled,
    source,
    profileId,
    revision,
    endpointOverride,
    protonServerId,
    psiphonRegionId,
  );
}

@immutable
class ChainEndpoint {
  const ChainEndpoint(this.host, this.port, {this.ipv6});
  final String host;
  final int port;
  final bool? ipv6;
  String get label => '${host.contains(':') ? '[$host]' : host}:$port';
  factory ChainEndpoint.fromMap(Map<Object?, Object?> map) =>
      ChainEndpoint(map['host'] as String, _asInt(map['port']) ?? 0);
  @override
  bool operator ==(Object other) =>
      other is ChainEndpoint &&
      host == other.host &&
      port == other.port &&
      ipv6 == other.ipv6;
  @override
  int get hashCode => Object.hash(host, port, ipv6);
}

@immutable
class ChainProfileSummary {
  const ChainProfileSummary({
    required this.id,
    required this.revision,
    required this.editRevision,
    required this.name,
    required this.protocol,
    required this.host,
    required this.port,
    this.addresses = const [],
    this.dns = const [],
    this.dnsTransport = 'auto',
    this.allowedIps = const [],
    this.mtu,
    this.requiresAuth = false,
    this.requiresKeyPassword = false,
    this.addressFamily = 'IPv4/IPv6',
    this.candidates = const [],
    this.remoteRandom = false,
    ChainSource? source,
  }) : _source =
           source ??
           (protocol == 'wireguard'
               ? ChainSource.wireguardCustom
               : ChainSource.openvpnCustom);
  final String id, revision, editRevision, name, protocol, host;
  final String addressFamily;
  final String dnsTransport;
  final int port;
  final List<String> addresses, dns, allowedIps;
  final int? mtu;
  final bool requiresAuth, requiresKeyPassword;
  final List<ChainEndpoint> candidates;
  final bool remoteRandom;
  final ChainSource? _source;
  ChainSource get source =>
      _source ??
      (protocol == 'wireguard'
          ? ChainSource.wireguardCustom
          : ChainSource.openvpnCustom);
  bool get requiresUdp => protocol == 'openvpn_udp' || protocol == 'wireguard';
  String get transportLabel => protocol == 'socks5'
      ? 'TCP / UDP'
      : requiresUdp
      ? 'UDP'
      : 'TCP';
  factory ChainProfileSummary.fromMap(Map<Object?, Object?> map) {
    final endpoint = map['endpoint'] as Map? ?? const {};
    return ChainProfileSummary(
      id: map['id'] as String,
      revision: map['revision'] as String,
      editRevision:
          map['edit_revision'] as String? ?? map['revision'] as String,
      name: map['name'] as String,
      protocol: map['protocol'] as String,
      source: map['source'] == null ? null : ChainSource.parse(map['source']),
      host: endpoint['host'] as String,
      port: _asInt(endpoint['port']) ?? 0,
      addresses: (map['addresses'] as List? ?? const []).cast<String>(),
      dns: (map['dns_servers'] as List? ?? const []).cast<String>(),
      dnsTransport: map['dns_transport'] as String? ?? 'auto',
      allowedIps: (map['allowed_ips'] as List? ?? const []).cast<String>(),
      mtu: _asInt(map['mtu']),
      candidates: (map['candidates'] as List? ?? const [])
          .whereType<Map<Object?, Object?>>()
          .map((candidate) {
            final endpoint = candidate['endpoint'] as Map;
            return ChainEndpoint(
              endpoint['host'] as String,
              _asInt(endpoint['port']) ?? 0,
              // M6-R4 item 5: the engine's chain-profile JSON can carry a
              // candidate's `ipv6` as a JSON number (a `double` was observed
              // on a real phone) instead of a bool. A plain `as bool?` cast
              // throws and red-screens the server list, so coerce numbers
              // and strings instead of trusting the wire type.
              ipv6: _asBool(candidate['ipv6']),
            );
          })
          .toList(growable: false),
      remoteRandom: map['remote_random'] == true,
      requiresAuth: map['requires_auth'] == true,
      requiresKeyPassword: map['requires_key_password'] == true,
      addressFamily: map['address_family'] as String? ?? 'IPv4/IPv6',
    );
  }
  @override
  bool operator ==(Object other) =>
      other is ChainProfileSummary &&
      id == other.id &&
      revision == other.revision &&
      editRevision == other.editRevision &&
      name == other.name;
  @override
  int get hashCode => Object.hash(id, revision, editRevision, name);
}

class ChainProfileResult {
  const ChainProfileResult({
    this.profiles = const [],
    this.preview,
    this.error,
  });
  final List<ChainProfileSummary> profiles;
  final ChainProfileSummary? preview;
  final Map<String, Object?>? error;
  factory ChainProfileResult.fromMap(Map<Object?, Object?> map) =>
      ChainProfileResult(
        profiles: (map['profiles'] as List? ?? const [])
            .whereType<Map<Object?, Object?>>()
            .map(ChainProfileSummary.fromMap)
            .toList(),
        preview: map['preview'] is Map
            ? ChainProfileSummary.fromMap(map['preview'] as Map)
            : null,
        error: map['error'] is Map
            ? Map<String, Object?>.from(map['error'] as Map)
            : null,
      );
}

@immutable
class ChainExitStatus {
  const ChainExitStatus({
    this.tcpConnectVerified = false,
    this.proxyUdp,
    this.finalDnsTransport,
    this.warpStage,
    this.stage = 'disabled',
    this.generation = 0,
    this.currentProfile,
    this.failure,
    this.dnsUnavailable = false,
    this.attemptingEndpoint,
    this.activeEndpoint,
    this.attemptCount = 0,
    this.candidateCount = 0,
    this.attemptFailures = const [],
  });
  final bool tcpConnectVerified;
  final String? proxyUdp, finalDnsTransport, warpStage;
  final String stage;
  final int generation;
  final ChainProfileSummary? currentProfile;
  final String? failure;
  final bool dnsUnavailable;
  final ChainEndpoint? attemptingEndpoint;
  final String? activeEndpoint;
  final int attemptCount, candidateCount;
  final List<String> attemptFailures;
  factory ChainExitStatus.fromMap(Map<Object?, Object?> map) => ChainExitStatus(
    tcpConnectVerified: map['tcp_connect_verified'] == true,
    proxyUdp: map['proxy_udp'] as String?,
    finalDnsTransport: map['final_dns_transport'] as String?,
    warpStage: map['warp_stage'] as String?,
    stage: map['stage'] as String? ?? 'disabled',
    generation: _asInt(map['generation']) ?? 0,
    currentProfile: map['current_profile'] is Map
        ? ChainProfileSummary.fromMap(map['current_profile'] as Map)
        : null,
    failure: _gateFailure(map['failure']),
    dnsUnavailable: map['dns_unavailable'] == true,
    attemptingEndpoint: map['attempting_endpoint'] is Map
        ? ChainEndpoint.fromMap(map['attempting_endpoint'] as Map)
        : null,
    activeEndpoint: map['active_endpoint'] as String?,
    attemptCount: _asInt(map['attempt_count']) ?? 0,
    candidateCount: _asInt(map['candidate_count']) ?? 0,
    attemptFailures: (map['attempt_failures'] as List? ?? const [])
        .map(_gateFailure)
        .whereType<String>()
        .toList(),
  );
  @override
  bool operator ==(Object other) =>
      other is ChainExitStatus &&
      tcpConnectVerified == other.tcpConnectVerified &&
      proxyUdp == other.proxyUdp &&
      finalDnsTransport == other.finalDnsTransport &&
      warpStage == other.warpStage &&
      stage == other.stage &&
      generation == other.generation &&
      currentProfile == other.currentProfile &&
      failure == other.failure &&
      dnsUnavailable == other.dnsUnavailable &&
      attemptingEndpoint == other.attemptingEndpoint &&
      activeEndpoint == other.activeEndpoint &&
      attemptCount == other.attemptCount &&
      candidateCount == other.candidateCount &&
      listEquals(attemptFailures, other.attemptFailures);
  @override
  int get hashCode => Object.hash(
    tcpConnectVerified,
    proxyUdp,
    finalDnsTransport,
    warpStage,
    stage,
    generation,
    currentProfile,
    failure,
    dnsUnavailable,
    attemptingEndpoint,
    activeEndpoint,
    attemptCount,
    candidateCount,
    Object.hashAll(attemptFailures),
  );
}

/// Coerces an engine/JSON integer that may arrive as a JSON float
/// (M6-R5: same wire-type mismatch class as the `double`-as-bool throws —
/// a JSON `1194.0` parses to a Dart `double`, and `as int?` throws).
/// Anything non-numeric (including null) stays null.
int? _asInt(Object? value) => (value as num?)?.toInt();

/// Coerces an engine/JSON boolean that may arrive as a number or a string
/// (M6-R4 item 5: a candidate's `ipv6` arrived as a JSON `double` on a real
/// phone, and `as bool?` threw). Numbers: non-zero is true. Strings:
/// "true"/"1"/"yes" are true, "false"/"0"/"no" are false (case-insensitive).
/// Anything else (including null) stays null — unknown, never guessed.
bool? _asBool(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    switch (value.trim().toLowerCase()) {
      case 'true':
      case '1':
      case 'yes':
        return true;
      case 'false':
      case '0':
      case 'no':
        return false;
    }
  }
  return null;
}

String? _gateFailure(Object? value) {
  if (value is String) return value;
  if (value is Map && value['proton'] is Map) {
    final kind = (value['proton'] as Map)['kind'];
    if (kind is String &&
        const {
          'authentication',
          'certificate',
          'restricted',
          'max_sessions',
          'key_reused',
          'policy',
          'server',
          'rate_limited',
          'api',
          'protocol',
          'transport',
          'reconnect',
        }.contains(kind)) {
      return 'proton_$kind';
    }
  }
  return null;
}
