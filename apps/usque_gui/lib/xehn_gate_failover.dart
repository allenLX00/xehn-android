/// XEHN M6-R1: bounded, opt-in failover after an auto-pick-and-connect.
/// Ported from M5-R3 (the M6 package was based on M5-R2 and did not
/// contain this file); the rules and tests are unchanged.
///
/// This is a Dart-layer complement to Usque's native engine, not a
/// replacement for it. It only runs when the user explicitly tapped
/// "一键优选并连接" on the VPN Gate page, and only while that session is
/// still open on the same page, in the same country, with the same account.
///
/// Rules, all of which are unit-tested in test/xehn_gate_failover_test.dart:
/// * Only nodes from the *current* auto-pick shortlist are eligible. That
///   shortlist contains only nodes with a fresh on-device TCP measurement
///   (8 concurrent, 3 s timeout, at most 16 sampled from at most 200
///   country-filtered candidates; the device-probe pool is 20 so the
///   M6-R7 FFraud pre-screen can backfill dropped nodes and the shortlist
///   still stays 16). No VPN Gate directory history latency,
///   ping, speed or score is ever used as a measurement here.
/// * The failed node is recorded (10-minute cooldown via
///   [XehnGatePreferences]) and is never retried in the same session.
/// * Residential candidates outrank datacenter candidates, and within the
///   same class the lowest fresh on-device RTT wins — the same ordering as
///   [XehnGatePolicy.rank]. A node with no fresh RTT or marked unreachable
///   on this device is never selected.
/// * M6-R4 item 3: after a successful connection the live exit is probed
///   via IPPure; a fraud score >= 10 marks the node impure and the session
///   switches to the next already-ranked same-country node (same 3-switch
///   bound, never retrying the impure node), re-probing after each switch.
///   If no eligible candidate remains, the working connection is kept and
///   only the score is shown — a score never disconnects a live tunnel.
/// * M6-R9 speed gate: after a successful connection the exit probe also
///   measures throughput; a result below the 150 KB/s floor marks the node
///   slow and the session switches the same way (same 3-switch bound,
///   never retrying the slow node). If no eligible candidate remains, the
///   working connection is kept. A manual/pinned node has no session, so
///   it never switches on speed alone.
/// * At most [XehnGateFailoverSession.maxAttempts] switches per session.
///   After that the session stops and the UI must show the failure instead
///   of looping forever.
/// * A manual disconnect, a country/account change, leaving the page, or a
///   successful connection all end the session immediately.
///
/// What this deliberately does NOT claim:
/// * A TCP connect is not an OpenVPN handshake. Failover is triggered only
///   when the native snapshot observably reports a failure (VPN Gate
///   `failure`, snapshot `errorCode`/`failure`, or phase `error`) after a
///   connection attempt. If the native engine reports no failure, or
///   retries internally without surfacing one, this layer cannot see a
///   handshake failure and will not switch nodes. That limitation is
///   recorded in XEHN_M6_R1_*.md, not hidden.
/// * It does not change the native VPN Gate / OpenVPN handshake, WARP
///   MASQUE transport, Kill Switch, DNS, or any signing check.
library;

import 'models/vpngate_models.dart';
import 'xehn_gate_policy.dart';

/// Pure selection logic for one failover step. Returns null when there is
/// no eligible next node in the current shortlist.
class XehnGateFailover {
  const XehnGateFailover();

  static VpnGateServer? nextCandidate({
    required List<VpnGateServer> shortlist,
    required String failedId,
    required String countryCode,
    String lastGoodId = '',
    Map<String, DateTime> failedAt = const {},
    Map<String, XehnIpClass> verifiedClasses = const {},
    required Map<String, int> localLatencyMs,
    required Set<String> locallyUnreachable,
    // M6-R4 item 3: cached IPPure fraud scores keyed by node IP, so a
    // purity-triggered switch also prefers already-measured clean nodes.
    Map<String, int> purityScores = const {},
    DateTime? now,
  }) {
    if (failedId.isEmpty || !XehnGatePolicy.validCountry(countryCode)) {
      return null;
    }
    final instant = now ?? DateTime.now();
    // The failed node joins the cooldown map so rank() demotes it, and it
    // is also excluded outright below so it can never be picked again
    // in this session even if every other candidate is cooling down.
    final failures = Map<String, DateTime>.of(failedAt)..[failedId] = instant;
    final ranked = XehnGatePolicy.rank(
      servers: shortlist,
      countryCode: countryCode,
      lastGoodId: lastGoodId,
      failedAt: failures,
      verifiedClasses: verifiedClasses,
      localLatencyMs: localLatencyMs,
      locallyUnreachable: locallyUnreachable,
      purityScores: purityScores,
      requireDeviceMeasurement: true,
      now: instant,
    );
    for (final node in ranked) {
      if (node.id != failedId) return node;
    }
    return null;
  }
}

/// M6-R9 speed gate: whether a connected snapshot should trigger a speed
/// switch for the active failover session. Pure, so the trigger rule is
/// unit-testable without pumping the editor: the session must be active,
/// the live server must be the node the session just tried, the exit probe
/// must have reported a below-floor speed, and no switch may already be
/// in flight. A manual/pinned node has no session, so it never switches.
bool shouldSpeedSwitch({
  required bool failoverActive,
  required String? triedId,
  required String? serverId,
  required bool speedSlow,
  required bool switchInProgress,
}) =>
    failoverActive &&
    triedId != null &&
    serverId == triedId &&
    speedSlow &&
    !switchInProgress;

/// Mutable session state for one auto-pick-and-connect attempt. Kept
/// deliberately small so the editor page can own exactly one instance and
/// clear it on success, manual action, or page exit.
class XehnGateFailoverSession {
  XehnGateFailoverSession({
    required this.countryCode,
    required this.accountId,
    required String firstTriedId,
    this.maxAttempts = 3,
  }) : _triedIds = {firstTriedId},
       triedId = firstTriedId;

  static const int defaultMaxAttempts = 3;

  final String countryCode;
  final String accountId;
  final int maxAttempts;
  final Set<String> _triedIds;

  /// The node whose connection attempt is currently in flight (or just
  /// failed). Null once the session has ended.
  String? triedId;
  int attempts = 0;
  DateTime startedAt = DateTime.now();
  bool active = true;

  Set<String> get triedIds => Set.unmodifiable(_triedIds);

  bool get canRetry => active && attempts < maxAttempts;

  /// Record that [nextId] is about to be tried. Returns false when the
  /// session is over, the node was already tried, or the attempt budget
  /// is exhausted.
  bool beginRetry(String nextId) {
    if (!canRetry || nextId.isEmpty || _triedIds.contains(nextId)) {
      return false;
    }
    attempts++;
    _triedIds.add(nextId);
    triedId = nextId;
    return true;
  }

  void end() {
    active = false;
    triedId = null;
  }
}
