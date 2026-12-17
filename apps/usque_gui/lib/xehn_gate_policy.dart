/// XEHN-style prioritisation on top of Usque's native VPN Gate directory.
///
/// IMPORTANT: the native directory already filters by country before it pages.
/// The caller must request at most 200 matching records. This module neither
/// downloads profiles nor establishes tunnels; Usque remains the only engine.
library;

import 'models/vpngate_models.dart';

enum XehnIpClass { residential, unknown, datacenter }

class XehnGatePolicy {
  const XehnGatePolicy();
  static const int maximumCountryCandidates = 200;
  static const int automaticProbeCandidates = 16;
  static const Duration failureCooldown = Duration(minutes: 10);

  /// M6-R7: the device-probe pool is larger than the auto-pick shortlist
  /// so the FFraud pre-screen can backfill dropped nodes from the
  /// next-best candidates (same tier order as the sampler). The shortlist
  /// shown to the user stays at most [automaticProbeCandidates] (16).
  static const int probePoolCandidates = 20;

  /// M6-R4 item 3: IPPure fraud score below this value counts as clean.
  /// A score can only be measured after connecting to the live exit IP
  /// (caller-IP-only source), so it is a cached hint for later auto-picks,
  /// never a pre-connection ranking input and never a reason to exclude a
  /// node or disconnect a working connection.
  static const int purityCleanThreshold = 10;

  /// Residential ranking is a *candidate hint*, e.g. a named access ISP,
  /// not a guarantee that the particular public IP is a residential line.
  /// Missing and unrecognised providers stay UNKNOWN.
  static XehnIpClass ipClass(
    VpnGateServer server, {
    Map<String, XehnIpClass> verifiedClasses = const {},
  }) => verifiedClasses[server.ip] ?? XehnIpClass.unknown;

  /// Avoid probing only the first (possibly old) directory page. Evenly sample
  /// within the already country-filtered 200 nodes; each probe is optional.
  static List<VpnGateServer> sampleForDeviceProbe(
    List<VpnGateServer> countryNodes, {
    int limit = automaticProbeCandidates,
    required String countryCode,
    String lastGoodId = '',
    Map<String, XehnIpClass> ipClasses = const {},
    Map<String, DateTime> failedAt = const {},
    DateTime? now,
  }) {
    if (limit <= 0 || countryNodes.isEmpty || !validCountry(countryCode)) {
      return const [];
    }
    final cap = limit.clamp(1, 20).toInt();
    final candidates = countryNodes
        .where((node) => node.countryCode?.toUpperCase() == countryCode)
        .where((node) => node.unsupportedReason == null)
        .take(maximumCountryCandidates)
        .toList();
    final result = <VpnGateServer>[];
    final seen = <String>{};
    final endpoints = <(String, int)>{};
    void add(VpnGateServer node) {
      final port = node.tcpPort;
      if (result.length >= cap ||
          port == null ||
          port < 1 ||
          port > 65535 ||
          seen.contains(node.id) ||
          endpoints.contains((node.ip, port))) {
        return;
      }
      seen.add(node.id);
      endpoints.add((node.ip, port));
      result.add(node);
    }

    final instant = now ?? DateTime.now();
    bool cooling(VpnGateServer n) {
      final failure = failedAt[n.id];
      if (failure == null) return false;
      final age = instant.difference(failure);
      return !age.isNegative && age < failureCooldown;
    }

    // Prefer healthy known home candidates. Unknown candidates are still
    // explored; machine-room and cooling-down nodes are fallback tiers.
    for (final node in candidates) {
      if (!cooling(node) && node.id == lastGoodId) add(node);
    }
    void sampleTier(List<VpnGateServer> tier) {
      if (tier.isEmpty) return;
      final step = tier.length / cap;
      for (var i = 0; i < cap && result.length < cap; i++) {
        add(tier[(i * step).floor().clamp(0, tier.length - 1).toInt()]);
      }
      for (final node in tier) {
        add(node);
      }
    }

    for (final kind in XehnIpClass.values) {
      sampleTier(
        candidates
            .where(
              (n) =>
                  !cooling(n) &&
                  (ipClasses[n.ip] ?? XehnIpClass.unknown) == kind &&
                  n.tcpPort != null,
            )
            .toList(),
      );
    }
    sampleTier(
      candidates.where((n) => cooling(n) && n.tcpPort != null).toList(),
    );
    return List.unmodifiable(result);
  }

  static bool validCountry(String country) =>
      RegExp(r'^[A-Z]{2}$').hasMatch(country);

  static List<VpnGateServer> rank({
    required Iterable<VpnGateServer> servers,
    required String countryCode,
    String pinnedId = '',
    String lastGoodId = '',
    Map<String, DateTime> failedAt = const {},
    Map<String, XehnIpClass> verifiedClasses = const {},
    Map<String, int> localLatencyMs = const {},
    Set<String> locallyUnreachable = const {},

    /// M6-R4 item 3: cached IPPure fraud scores keyed by node IP
    /// (0-100, higher = riskier), measured on earlier live exits.
    /// Ranking order inside one IP-class tier: cached clean (< 10) first,
    /// then unmeasured (neutral, never excluded), then cached impure
    /// (>= 10). Fresh on-device RTT still decides within a purity tier.
    Map<String, int> purityScores = const {},

    /// For Android one-tap selection: only a fresh on-device TCP result is
    /// eligible. UDP-only relays remain selectable manually, not 'fastest'.
    bool requireDeviceMeasurement = false,
    DateTime? now,
  }) {
    if (!validCountry(countryCode)) return const [];
    final instant = now ?? DateTime.now();
    final candidates = servers
        // Filter before truncating, and never silently cross a country border.
        .where((node) => node.countryCode?.toUpperCase() == countryCode)
        .where((node) => node.unsupportedReason == null)
        .take(maximumCountryCandidates)
        .toList();

    bool coolingDown(VpnGateServer node) {
      final when = failedAt[node.id];
      if (when == null) return false;
      final elapsed = instant.difference(when);
      return !elapsed.isNegative && elapsed < failureCooldown;
    }

    // Never use VPN Gate's historical ping, speed, score, or remote pool
    // reachability in XEHN mobile ranking. They describe another network
    // at another time. The RTT input must come from THIS Android device.
    if (requireDeviceMeasurement) {
      candidates.removeWhere(
        (node) =>
            (localLatencyMs[node.id] ?? 0) <= 0 ||
            locallyUnreachable.contains(node.id),
      );
    }
    int compareAscending(int? left, int? right) =>
        (left ?? (1 << 30)).compareTo(right ?? (1 << 30));
    int falseFirst(bool value) => value ? 1 : 0;
    int trueFirst(bool value) => value ? 0 : 1;

    candidates.sort((a, b) {
      // Fixed means the user explicitly asked for this exact ID, within the
      // country. A failed fixed node is still the user's explicit choice.
      var comparison = trueFirst(
        a.id == pinnedId && pinnedId.isNotEmpty,
      ).compareTo(trueFirst(b.id == pinnedId && pinnedId.isNotEmpty));
      if (comparison != 0) return comparison;
      comparison = falseFirst(
        coolingDown(a),
      ).compareTo(falseFirst(coolingDown(b)));
      if (comparison != 0) return comparison;
      // Only local probe failures count; a directory's stale probe does not.
      comparison = falseFirst(
        locallyUnreachable.contains(a.id),
      ).compareTo(falseFirst(locallyUnreachable.contains(b.id)));
      if (comparison != 0) return comparison;
      // Prioritise access-ISP candidates before cloud hosts, even when an
      // old datacenter relay was the previous successful selection.
      comparison = ipClass(
        a,
        verifiedClasses: verifiedClasses,
      ).index.compareTo(ipClass(b, verifiedClasses: verifiedClasses).index);
      if (comparison != 0) return comparison;
      // M6-R4 item 3: inside one IP-class tier, prefer nodes whose live
      // exit was already measured clean (cached fraud score < 10); an
      // unmeasured node stays neutral and a cached impure node (>= 10) is
      // demoted but never excluded.
      int purityTier(VpnGateServer node) {
        final score = purityScores[node.ip];
        if (score == null) return 1;
        return score < purityCleanThreshold ? 0 : 2;
      }

      comparison = purityTier(a).compareTo(purityTier(b));
      if (comparison != 0) return comparison;
      // Fresh RTT wins within the same priority tier; previous success is
      // only a tie-breaker, never a reason to prefer a slower relay.
      comparison = compareAscending(localLatencyMs[a.id], localLatencyMs[b.id]);
      if (comparison != 0) return comparison;
      comparison = trueFirst(
        a.id == lastGoodId && lastGoodId.isNotEmpty,
      ).compareTo(trueFirst(b.id == lastGoodId && lastGoodId.isNotEmpty));
      if (comparison != 0) return comparison;
      return a.id.compareTo(b.id);
    });
    return List<VpnGateServer>.unmodifiable(candidates);
  }
}
