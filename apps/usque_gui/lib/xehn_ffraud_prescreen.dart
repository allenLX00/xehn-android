/// XEHN M6-R7: FFraud pre-screen of the "一键优选" shortlist, with an
/// IPure auxiliary check.
///
/// IPPure can only score the live exit (caller-IP-only), so it can never
/// filter candidates before connecting. FFraud's public endpoint scores ANY
/// IPv4/IPv6 address with no API key, so the auto-pick shortlist can be
/// screened before the TCP-probed nodes are ranked. IPure adds a second,
/// cached-only signal: its no-key lookup works only for IPs already in
/// its database (unknown IPs answer HTTP 401 `invalid_api_key`), so it
/// vetoes only when a cached report exists; absence of IPure data is
/// neutral, never a pass and never a fail.
///
/// The FFraud score is a different vendor's signal and is NEVER equated
/// with the IPPure score: it only decides whether a candidate enters the
/// shortlist. The post-connect IPPure check (fraudScore >= 10 -> switch,
/// max 3 switches, never retry the impure node) stays the final gate, and
/// rank()'s purity tier still uses the IPPure cache only.
///
/// Calibration samples (verified live 2026-11-28): the known-clean
/// reference IP 221.103.116.184 (M6-R3 exit, IPPure fraudScore 3%,
/// residential SoftBank) scores FFraud fraud_score 10 — hence the
/// inclusive <= 10 bar — while IPure has no stored report for it (HTTP
/// 401). 8.8.8.8 scores FFraud 5 but IPure purity 68, level "suspicious"
/// — it would pass FFraud and be vetoed by IPure.
///
/// Privacy: a lookup sends one candidate node IP (a public server IP from
/// the public VPN Gate directory) to FFraud or IPure. No user IP is sent
/// as a parameter, and no account or API key is involved.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models/vpngate_models.dart';

/// A lookup that returns the decoded FFraud JSON for [ip], or null when no
/// usable score could be obtained. Injectable so unit tests never touch
/// the live API.
typedef FfraudFetcher = Future<Map<String, dynamic>?> Function(String ip);

/// A lookup that returns the decoded IPure report JSON for [ip], or null
/// when no cached report could be obtained (401 unknown IP, timeout,
/// error, malformed payload). Injectable so unit tests never touch the
/// live API.
typedef IpureFetcher = Future<Map<String, dynamic>?> Function(String ip);

/// IPure cached-report level, from `risk.level`. pristine / clean /
/// neutral pass; suspicious / risky / dangerous veto.
enum IpureLevel {
  pristine,
  clean,
  neutral,
  suspicious,
  risky,
  dangerous;

  /// A cached IPure report at these levels vetoes the candidate (drop +
  /// backfill). pristine / clean / neutral pass; neutral is no veto.
  bool get vetoes =>
      this == suspicious || this == risky || this == dangerous;

  /// Case-insensitive; unknown or missing values are null (no data),
  /// never a veto and never a pass.
  static IpureLevel? fromName(Object? value) {
    if (value is! String) return null;
    switch (value.toLowerCase()) {
      case 'pristine':
        return IpureLevel.pristine;
      case 'clean':
        return IpureLevel.clean;
      case 'neutral':
        return IpureLevel.neutral;
      case 'suspicious':
        return IpureLevel.suspicious;
      case 'risky':
        return IpureLevel.risky;
      case 'dangerous':
        return IpureLevel.dangerous;
      default:
        return null;
    }
  }
}

class FfraudPrescreenReport {
  const FfraudPrescreenReport({
    required this.ran,
    this.queried = 0,
    this.cached = 0,
    this.dropped = 0,
    this.unmeasured = 0,
    this.ipureChecked = 0,
    this.ipureVetoed = 0,
    this.notRunReason,
  });

  /// True when at least one score (cached or freshly fetched) decided the
  /// shortlist. False when no score could be obtained at all — every
  /// candidate stayed neutral and the shortlist is exactly what the
  /// pre-screen would have seen without FFraud.
  final bool ran;

  /// Fresh FFraud lookups performed this phase.
  final int queried;

  /// Decisions taken from a fresh (<= 7 day) cached score.
  final int cached;

  /// Candidates dropped for a known fraud score above the low-risk band.
  final int dropped;

  /// Candidates kept without a score (lookup failed, timed out, or the
  /// overall budget expired). Neutral, never treated as clean.
  final int unmeasured;

  /// Candidates for which an IPure level (cached or freshly fetched) was
  /// obtained. Zero means IPure contributed nothing to this shortlist —
  /// the summary must then say "仅 FFraud 预筛", never claim IPure ran.
  final int ipureChecked;

  /// Candidates dropped by an IPure veto (cached report level suspicious,
  /// risky or dangerous).
  final int ipureVetoed;

  /// Why the pre-screen did not run; null when it ran.
  final String? notRunReason;

  int get checked => queried + cached;

  /// One line for the auto-pick info row. Never claims a score that was
  /// not measured, never claims a source ran when it did not, and never
  /// hides that the pre-screen did not run.
  String get summary {
    if (!ran) return '未做预筛：${notRunReason ?? 'FFraud 不可用'}';
    final source = ipureChecked > 0 ? 'FFraud 预筛 + IPure 印证' : '仅 FFraud 预筛';
    final parts = <String>['$source：已查 $checked 个（缓存 $cached 个）'];
    if (dropped > 0) parts.add('筛除 $dropped 个高风险节点');
    if (ipureVetoed > 0) parts.add('IPure 否决 $ipureVetoed 个');
    if (dropped == 0 && ipureVetoed == 0) parts.add('无高风险节点');
    return parts.join('，');
  }
}

class FfraudPrescreenOutcome {
  const FfraudPrescreenOutcome({
    required this.kept,
    required this.report,
    required this.freshScores,
    required this.freshIpureLevels,
  });

  /// Candidates that enter the shortlist, in input order, at most
  /// [XehnFfraudPrescreen.shortlistLimit].
  final List<VpnGateServer> kept;

  final FfraudPrescreenReport report;

  /// Scores freshly fetched this phase, keyed by node IP, for the caller
  /// to persist in the cache. Cached scores are not repeated here.
  final Map<String, int> freshScores;

  /// IPure levels freshly fetched this phase, keyed by node IP, for the
  /// caller to persist in the cache. Cached levels are not repeated here.
  final Map<String, IpureLevel> freshIpureLevels;
}

class XehnFfraudPrescreen {
  const XehnFfraudPrescreen();

  /// The single threshold constant. A candidate passes the pre-screen
  /// only when its FFraud fraud_score is <= this value. Default 10
  /// (inclusive), DECIDED by the user 2026-11-28: FFraud primary + IPure
  /// auxiliary, fraud_score <= 10. Calibrated to the known-clean
  /// reference IP 221.103.116.184 — the M6-R3 exit, IPPure fraudScore 3%,
  /// residential SoftBank, AS17676 — which scores FFraud fraud_score
  /// exactly 10; a strict < 10 bar would reject a node we KNOW is clean.
  /// FFraud's own low-risk band is wider (0-30), so 10 is the tighter,
  /// deliberate bar. The decision is this one constant: changing it to 9
  /// expresses a strict < 10 bar with no other code change. This
  /// threshold is FFraud's, not IPPure's < 10 — the two scores are
  /// computed by different vendors and must never be compared against
  /// each other.
  static const int passThreshold = 10;

  /// Freshness of a cached FFraud score, matching the IPPure cache.
  static const Duration cacheTtl = Duration(days: 7);

  /// Bounded concurrency, following the existing probe pattern (8).
  static const int maxConcurrent = 8;

  /// Per-request budget for one FFraud lookup.
  static const Duration requestTimeout = Duration(seconds: 5);

  /// Overall budget for one pre-screen phase; nodes unresolved when the
  /// budget expires stay unmeasured (neutral) instead of blocking the tap.
  /// 8 concurrent x 5 s per request resolves 20 nodes in at most 3
  /// rounds (~15 s), so 20 s lets every round finish at worst-case
  /// timeout while still bounding one tap.
  static const Duration overallBudget = Duration(seconds: 20);

  /// Shortlist size the pre-screen fills up to. The device-probe pool
  /// ([XehnGatePolicy.probePoolCandidates]) is larger so dropped nodes
  /// can be backfilled from the next-best candidates.
  static const int shortlistLimit = 16;

  static Uri endpointFor(String ip) =>
      Uri.https('api.ffraud.com', '/public/ip/$ip');

  static Uri ipureEndpointFor(String ip) =>
      Uri.https('ipure.dev', '/en/ip/$ip.json');

  /// Extract the IPure level from a decoded IPure cached-report JSON, or
  /// null when the payload carries no usable risk level. The level lives
  /// under `risk.level` (e.g. "suspicious", purity 68 for 8.8.8.8).
  /// Unknown/missing levels are null — no data, never a veto.
  static IpureLevel? levelFromJson(Map<String, dynamic> json) {
    final risk = json['risk'];
    if (risk is! Map<String, dynamic>) return null;
    return IpureLevel.fromName(risk['level']);
  }

  /// Extract a 0-100 fraud score from a decoded FFraud response, or null
  /// when the payload is not a usable score for this IP. Never invents a
  /// score: a missing/mismatched/wrong-typed/out-of-range field is
  /// unmeasured.
  static int? scoreFromJson(Map<String, dynamic> json, String ip) {
    if (json['ip'] != ip) return null;
    if (json['success'] == false) return null;
    final score = (json['fraud_score'] as num?)?.toInt();
    if (score == null || score < 0 || score > 100) return null;
    return score;
  }

  static bool passes(int score) => score <= passThreshold;

  /// Per-node label for the server list, or null when nothing is shown.
  /// [ffraudScore] is the fresh (<= 7 day) cached FFraud score for the
  /// node IP, null when unmeasured; [ipureLevel] the fresh cached IPure
  /// level, null when no cached report exists. A node with a score reads
  /// e.g. "FFraud 5" or "FFraud 5 · IPure clean". In the shortlist view,
  /// after a pre-screen that ran, an unmeasured node reads "未测". In the
  /// full directory view, or when the pre-screen did not run, an
  /// unmeasured node shows nothing — the summary row already says the
  /// pre-screen did not run, and the directory must not be spammed with
  /// "未测". Never invents a score: null in means no score out.
  static String? nodeLabel({
    required int? ffraudScore,
    required IpureLevel? ipureLevel,
    required bool shortlistShowing,
    required bool prescreenRan,
  }) {
    if (ffraudScore == null) {
      if (shortlistShowing && prescreenRan) return '未测';
      return null;
    }
    final parts = <String>['FFraud $ffraudScore'];
    if (ipureLevel != null) parts.add('IPure ${ipureLevel.name}');
    return parts.join(' · ');
  }

  /// One FFraud lookup over HTTP. Returns the decoded JSON map, or null on
  /// any failure (network, timeout, non-200, oversize, bad JSON). The
  /// caller decides what null means (unmeasured, neutral) — this layer
  /// never substitutes a score.
  static Future<Map<String, dynamic>?> fetchScoreJson(
    String ip, {
    HttpClient? client,
    Uri Function(String ip)? urlFor,
  }) async {
    final http = client ?? HttpClient();
    final owned = client == null;
    if (owned) http.connectionTimeout = const Duration(seconds: 3);
    try {
      final uri = (urlFor ?? endpointFor)(ip);
      final request = await http.getUrl(uri).timeout(requestTimeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final response = await request.close().timeout(requestTimeout);
      if (response.statusCode == 429 || response.statusCode == 403) {
        await response.drain<void>();
        return null;
      }
      if (response.statusCode != 200) {
        await response.drain<void>();
        return null;
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(requestTimeout)) {
        bytes.addAll(chunk);
        if (bytes.length > 16384) return null;
      }
      final json = jsonDecode(utf8.decode(bytes));
      if (json is! Map<String, dynamic>) return null;
      return json;
    } on Object {
      return null;
    } finally {
      if (owned) http.close(force: true);
    }
  }

  /// One IPure lookup over HTTP. Returns the decoded report JSON, or
  /// null on any failure — including HTTP 401, which is the normal
  /// answer for an IP with no stored report (unknown IP). The caller
  /// decides what null means (no data, neutral) — this layer never
  /// substitutes a level. The response body is larger than FFraud's
  /// (geo/asn/blocklists), so the cap is 64 KB.
  static Future<Map<String, dynamic>?> fetchIpureJson(
    String ip, {
    HttpClient? client,
    Uri Function(String ip)? urlFor,
  }) async {
    final http = client ?? HttpClient();
    final owned = client == null;
    if (owned) http.connectionTimeout = const Duration(seconds: 3);
    try {
      final uri = (urlFor ?? ipureEndpointFor)(ip);
      final request = await http.getUrl(uri).timeout(requestTimeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final response = await request.close().timeout(requestTimeout);
      if (response.statusCode != 200) {
        await response.drain<void>();
        return null;
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(requestTimeout)) {
        bytes.addAll(chunk);
        if (bytes.length > 65536) return null;
      }
      final json = jsonDecode(utf8.decode(bytes));
      if (json is! Map<String, dynamic>) return null;
      return json;
    } on Object {
      return null;
    } finally {
      if (owned) http.close(force: true);
    }
  }

  /// Screen [candidates] (proven-reachable, best first) down to at most
  /// [keepLimit] entries. Cached scores are used first; the rest are
  /// looked up in bounded-concurrency chunks. A candidate is dropped only
  /// for a *known* fraud score above [passThreshold] or a *known* IPure
  /// veto level; a failed lookup leaves it unmeasured and kept.
  /// Iteration stops as soon as the shortlist is full, so no query is
  /// spent past the last needed node. The IPure phase runs only for
  /// candidates that passed FFraud, inside the same overall budget —
  /// no extra budget is spent on it.
  static Future<FfraudPrescreenOutcome> screen({
    required List<VpnGateServer> candidates,
    required Map<String, int> cachedScores,
    Map<String, IpureLevel> cachedIpureLevels = const {},
    FfraudFetcher? fetch,
    IpureFetcher? ipureFetch,
    HttpClient? client,
    Uri Function(String ip)? urlFor,
    Uri Function(String ip)? ipureUrlFor,
    int keepLimit = shortlistLimit,
    Duration overallBudget = XehnFfraudPrescreen.overallBudget,
  }) async {
    final kept = <VpnGateServer>[];
    final freshScores = <String, int>{};
    final freshIpureLevels = <String, IpureLevel>{};
    final resolvedByIp = <String, int?>{};
    final resolvedIpureByIp = <String, IpureLevel?>{};
    var queried = 0;
    var cached = 0;
    var dropped = 0;
    var unmeasured = 0;
    var ipureChecked = 0;
    var ipureVetoed = 0;
    var sawScore = false;
    final stopwatch = Stopwatch()..start();

    final fetcher =
        fetch ??
        (String ip) => fetchScoreJson(ip, client: client, urlFor: urlFor);
    final ipureFetcher =
        ipureFetch ??
        (String ip) => fetchIpureJson(ip, client: client, urlFor: ipureUrlFor);

    var index = 0;
    while (index < candidates.length && kept.length < keepLimit) {
      final chunk = candidates.skip(index).take(maxConcurrent).toList();
      index += chunk.length;
      // Resolve this chunk's FFraud scores concurrently; cached entries
      // and already-resolved IPs cost no lookup.
      final scores = await Future.wait(<Future<int?>>[
        for (final node in chunk)
          _resolve(
            node.ip,
            cachedScores: cachedScores,
            resolvedByIp: resolvedByIp,
            freshScores: freshScores,
            fetcher: fetcher,
            onQueried: () => queried++,
            onCached: () => cached++,
            onSawScore: () => sawScore = true,
            budgetLeft: overallBudget - stopwatch.elapsed,
          ),
      ]);
      // IPure phase, same chunk and same budget: only candidates that
      // passed FFraud are checked, concurrently.
      final passing = <int>[];
      for (var i = 0; i < chunk.length; i++) {
        final score = scores[i];
        if (score != null && passes(score)) passing.add(i);
      }
      final levels = <int, IpureLevel?>{};
      if (passing.isNotEmpty) {
        final resolved = await Future.wait(<Future<IpureLevel?>>[
          for (final i in passing)
            _resolveIpure(
              chunk[i].ip,
              cachedLevels: cachedIpureLevels,
              resolvedByIp: resolvedIpureByIp,
              freshLevels: freshIpureLevels,
              fetcher: ipureFetcher,
              onChecked: () => ipureChecked++,
              budgetLeft: overallBudget - stopwatch.elapsed,
            ),
        ]);
        for (var j = 0; j < passing.length; j++) {
          levels[passing[j]] = resolved[j];
        }
      }
      for (var i = 0; i < chunk.length && kept.length < keepLimit; i++) {
        final score = scores[i];
        if (score == null) {
          unmeasured++;
          kept.add(chunk[i]);
        } else if (!passes(score)) {
          dropped++;
        } else {
          final level = levels[i];
          if (level != null && level.vetoes) {
            ipureVetoed++;
          } else {
            kept.add(chunk[i]);
          }
        }
      }
    }
    // Candidates past the filled shortlist were never examined.
    final ran = sawScore;
    return FfraudPrescreenOutcome(
      kept: List.unmodifiable(kept),
      report: FfraudPrescreenReport(
        ran: ran,
        queried: queried,
        cached: cached,
        dropped: dropped,
        unmeasured: unmeasured,
        ipureChecked: ipureChecked,
        ipureVetoed: ipureVetoed,
        notRunReason: ran ? null : 'FFraud 不可用',
      ),
      freshScores: Map.unmodifiable(freshScores),
      freshIpureLevels: Map.unmodifiable(freshIpureLevels),
    );
  }

  /// Resolve one candidate's IPure level: cache first, then a bounded
  /// lookup. Null means no cached report could be obtained (401 unknown
  /// IP, timeout, error) — neutral, never a veto, never a pass.
  static Future<IpureLevel?> _resolveIpure(
    String ip, {
    required Map<String, IpureLevel> cachedLevels,
    required Map<String, IpureLevel?> resolvedByIp,
    required Map<String, IpureLevel> freshLevels,
    required IpureFetcher fetcher,
    required void Function() onChecked,
    required Duration budgetLeft,
  }) async {
    if (resolvedByIp.containsKey(ip)) {
      final level = resolvedByIp[ip];
      if (level != null) onChecked();
      return level;
    }
    final cachedLevel = cachedLevels[ip];
    if (cachedLevel != null) {
      resolvedByIp[ip] = cachedLevel;
      onChecked();
      return cachedLevel;
    }
    if (budgetLeft.isNegative || budgetLeft == Duration.zero) {
      resolvedByIp[ip] = null;
      return null;
    }
    final json = await fetcher(ip).timeout(
      budgetLeft < requestTimeout ? budgetLeft : requestTimeout,
      onTimeout: () => null,
    );
    final level = json == null ? null : levelFromJson(json);
    if (level != null) {
      freshLevels[ip] = level;
      onChecked();
    }
    resolvedByIp[ip] = level;
    return level;
  }

  static Future<int?> _resolve(
    String ip, {
    required Map<String, int> cachedScores,
    required Map<String, int?> resolvedByIp,
    required Map<String, int> freshScores,
    required FfraudFetcher fetcher,
    required void Function() onQueried,
    required void Function() onCached,
    required void Function() onSawScore,
    required Duration budgetLeft,
  }) async {
    if (resolvedByIp.containsKey(ip)) {
      final score = resolvedByIp[ip];
      if (score != null) onSawScore();
      return score;
    }
    final cachedScore = cachedScores[ip];
    if (cachedScore != null) {
      resolvedByIp[ip] = cachedScore;
      onCached();
      onSawScore();
      return cachedScore;
    }
    if (budgetLeft.isNegative || budgetLeft == Duration.zero) {
      resolvedByIp[ip] = null;
      return null;
    }
    onQueried();
    final json = await fetcher(ip).timeout(
      budgetLeft < requestTimeout ? budgetLeft : requestTimeout,
      onTimeout: () => null,
    );
    final score = json == null ? null : scoreFromJson(json, ip);
    if (score != null) {
      freshScores[ip] = score;
      onSawScore();
    }
    resolvedByIp[ip] = score;
    return score;
  }
}
