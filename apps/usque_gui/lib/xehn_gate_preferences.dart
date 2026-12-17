/// Non-secret, best-effort local selection hints for XEHN on top of Usque.
/// Does not store WARP credentials or VPN Gate private material.
library;

import 'package:shared_preferences/shared_preferences.dart';

import 'xehn_ffraud_prescreen.dart';

class XehnGatePreferences {
  XehnGatePreferences._(this._preferences);
  final SharedPreferences _preferences;

  static const _prefix = 'xehn.v2.gate.';
  static const _failureLimit = 500;

  /// M6-R4 item 3: measured exit-IP purity cache, keyed by node IP.
  /// A cached score is a hint only — it never excludes a node and never
  /// substitutes for a fresh measurement. Entries older than 7 days are
  /// treated as unmeasured.
  static const _purityLimit = 500;
  static const _purityMaxAge = Duration(days: 7);

  /// M6-R7: FFraud pre-screen score cache, keyed by candidate node IP.
  /// Same rules as the IPPure cache, kept separate because the two scores
  /// come from different vendors and must never be mixed: a FFraud score
  /// is only a pre-screen hint, never an IPPure score, and an expired
  /// entry is unmeasured, never shown as fresh.
  static const _ffraudLimit = 500;
  static const _ffraudMaxAge = Duration(days: 7);

  /// M6-R7: IPure auxiliary level cache, keyed by candidate node IP.
  /// Same 7-day TTL as the FFraud cache, kept separate because the two
  /// signals come from different vendors: an IPure level only vetoes when
  /// a cached report exists, and an expired entry is "no data", never a
  /// veto and never a pass.
  static const _ipureLimit = 500;
  static const _ipureMaxAge = Duration(days: 7);

  static Future<XehnGatePreferences> load() async =>
      XehnGatePreferences._(await SharedPreferences.getInstance());

  String get country => _preferences.getString('${_prefix}country') ?? 'JP';
  String get lastGoodId => _preferences.getString('${_prefix}lastGood') ?? '';

  Future<void> setCountry(String country) async {
    if (country != 'ALL' && !RegExp(r'^[A-Z]{2}$').hasMatch(country)) return;
    await _preferences.setString('${_prefix}country', country);
  }

  Future<void> rememberSuccess(String id) async {
    if (id.isEmpty) return;
    await _preferences.setString('${_prefix}lastGood', id);
    final failures = Map<String, DateTime>.of(failedAt);
    failures.remove(id);
    await _saveFailures(failures);
  }

  Future<void> rememberFailure(String id, {DateTime? now}) async {
    if (id.isEmpty) return;
    final failures = Map<String, DateTime>.of(failedAt);
    failures[id] = now ?? DateTime.now();
    await _saveFailures(failures);
  }

  Map<String, DateTime> get failedAt {
    final raw = _preferences.getStringList('${_prefix}failures') ?? const [];
    final result = <String, DateTime>{};
    for (final item in raw) {
      final split = item.lastIndexOf('|');
      if (split <= 0) continue;
      final date = DateTime.tryParse(item.substring(split + 1));
      if (date != null) result[item.substring(0, split)] = date;
    }
    return result;
  }

  /// M6-R4 item 3: record a measured IPPure fraud score (0-100) for one
  /// exit IP. Scores outside 0-100 or empty IPs are ignored, never stored.
  Future<void> rememberPurity(String ip, int score, {DateTime? now}) async {
    if (ip.isEmpty || score < 0 || score > 100) return;
    final scores = Map<String, ({int score, DateTime at})>.of(purityScores);
    scores[ip] = (score: score, at: now ?? DateTime.now());
    await _savePurity(scores);
  }

  /// Cached fraud scores keyed by exit IP, fresh entries only (<= 7 days).
  Map<String, ({int score, DateTime at})> get purityScores {
    final raw = _preferences.getStringList('${_prefix}purity') ?? const [];
    final cutoff = DateTime.now().subtract(_purityMaxAge);
    final result = <String, ({int score, DateTime at})>{};
    for (final item in raw) {
      // Format: "ip|score|iso8601".
      final parts = item.split('|');
      if (parts.length != 3) continue;
      final score = int.tryParse(parts[1]);
      final at = DateTime.tryParse(parts[2]);
      if (score == null || score < 0 || score > 100 || at == null) continue;
      if (!at.isAfter(cutoff)) continue;
      result[parts[0]] = (score: score, at: at);
    }
    return result;
  }

  /// Fresh cached fraud score for one exit IP, or null when unmeasured.
  int? purityScoreFor(String ip) => purityScores[ip]?.score;

  /// Fresh cached fraud scores keyed by exit IP, for ranking inputs.
  Map<String, int> get purityScoreByIp =>
      purityScores.map((ip, entry) => MapEntry(ip, entry.score));

  /// M6-R7: record a measured FFraud fraud score (0-100) for one
  /// candidate node IP. Scores outside 0-100 or empty IPs are ignored,
  /// never stored.
  Future<void> rememberFfraud(String ip, int score, {DateTime? now}) async {
    if (ip.isEmpty || score < 0 || score > 100) return;
    final scores = Map<String, ({int score, DateTime at})>.of(ffraudScores);
    scores[ip] = (score: score, at: now ?? DateTime.now());
    await _saveFfraud(scores);
  }

  /// Cached FFraud fraud scores keyed by candidate node IP, fresh entries
  /// only (<= 7 days). Format: "ip|score|iso8601".
  Map<String, ({int score, DateTime at})> get ffraudScores {
    final raw = _preferences.getStringList('${_prefix}ffraud') ?? const [];
    final cutoff = DateTime.now().subtract(_ffraudMaxAge);
    final result = <String, ({int score, DateTime at})>{};
    for (final item in raw) {
      final parts = item.split('|');
      if (parts.length != 3) continue;
      final score = int.tryParse(parts[1]);
      final at = DateTime.tryParse(parts[2]);
      if (score == null || score < 0 || score > 100 || at == null) continue;
      if (!at.isAfter(cutoff)) continue;
      result[parts[0]] = (score: score, at: at);
    }
    return result;
  }

  /// Fresh cached FFraud fraud score for one candidate node IP, or null
  /// when unmeasured.
  int? ffraudScoreFor(String ip) => ffraudScores[ip]?.score;

  /// Fresh cached FFraud fraud scores keyed by candidate node IP, for the
  /// pre-screen input. Never mixed with the IPPure [purityScoreByIp].
  Map<String, int> get ffraudScoreByIp =>
      ffraudScores.map((ip, entry) => MapEntry(ip, entry.score));

  /// M6-R7: record a cached IPure report level for one candidate node IP.
  /// Unknown levels or empty IPs are ignored, never stored.
  Future<void> rememberIpure(String ip, IpureLevel level, {DateTime? now}) async {
    if (ip.isEmpty) return;
    final levels = Map<String, ({IpureLevel level, DateTime at})>.of(ipureLevels);
    levels[ip] = (level: level, at: now ?? DateTime.now());
    await _saveIpure(levels);
  }

  /// Cached IPure report levels keyed by candidate node IP, fresh entries
  /// only (<= 7 days). Format: "ip|level|iso8601".
  Map<String, ({IpureLevel level, DateTime at})> get ipureLevels {
    final raw = _preferences.getStringList('${_prefix}ipure') ?? const [];
    final cutoff = DateTime.now().subtract(_ipureMaxAge);
    final result = <String, ({IpureLevel level, DateTime at})>{};
    for (final item in raw) {
      final parts = item.split('|');
      if (parts.length != 3) continue;
      final level = IpureLevel.fromName(parts[1]);
      final at = DateTime.tryParse(parts[2]);
      if (level == null || at == null) continue;
      if (!at.isAfter(cutoff)) continue;
      result[parts[0]] = (level: level, at: at);
    }
    return result;
  }

  /// Fresh cached IPure level for one candidate node IP, or null when no
  /// cached report exists.
  IpureLevel? ipureLevelFor(String ip) => ipureLevels[ip]?.level;

  /// Fresh cached IPure levels keyed by candidate node IP, for the
  /// pre-screen input.
  Map<String, IpureLevel> get ipureLevelByIp =>
      ipureLevels.map((ip, entry) => MapEntry(ip, entry.level));

  Future<void> _saveIpure(
    Map<String, ({IpureLevel level, DateTime at})> values,
  ) async {
    final cutoff = DateTime.now().subtract(_ipureMaxAge);
    final active =
        values.entries.where((e) => e.value.at.isAfter(cutoff)).toList()
          ..sort((a, b) => b.value.at.compareTo(a.value.at));
    await _preferences.setStringList('${_prefix}ipure', [
      for (final e in active.take(_ipureLimit))
        '${e.key}|${e.value.level.name}|${e.value.at.toIso8601String()}',
    ]);
  }

  Future<void> _saveFfraud(
    Map<String, ({int score, DateTime at})> values,
  ) async {
    final cutoff = DateTime.now().subtract(_ffraudMaxAge);
    final active =
        values.entries.where((e) => e.value.at.isAfter(cutoff)).toList()
          ..sort((a, b) => b.value.at.compareTo(a.value.at));
    await _preferences.setStringList('${_prefix}ffraud', [
      for (final e in active.take(_ffraudLimit))
        '${e.key}|${e.value.score}|${e.value.at.toIso8601String()}',
    ]);
  }

  Future<void> _savePurity(
    Map<String, ({int score, DateTime at})> values,
  ) async {
    final cutoff = DateTime.now().subtract(_purityMaxAge);
    final active =
        values.entries.where((e) => e.value.at.isAfter(cutoff)).toList()
          ..sort((a, b) => b.value.at.compareTo(a.value.at));
    await _preferences.setStringList('${_prefix}purity', [
      for (final e in active.take(_purityLimit))
        '${e.key}|${e.value.score}|${e.value.at.toIso8601String()}',
    ]);
  }

  Future<void> _saveFailures(Map<String, DateTime> values) async {
    final cutoff = DateTime.now().subtract(const Duration(minutes: 10));
    final active = values.entries.where((e) => e.value.isAfter(cutoff)).toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    await _preferences.setStringList('${_prefix}failures', [
      for (final e in active.take(_failureLimit))
        '${e.key}|${e.value.toIso8601String()}',
    ]);
  }
}
