/// On-device, user-initiated VPN Gate reachability and ISP heuristics.
///
/// TCP RTT is the elapsed time to connect to the actual remote TCP port
/// published by the validated native profile. It is NOT an OpenVPN handshake
/// or bandwidth test. IP ownership is obtained from an HTTPS lookup and does
/// NOT establish whether the public IP is a residential consumer connection.
///
/// Anonymous ipapi.is: 30 lookups per public client IP per UTC day (Nov 2026).
/// To avoid exhausting the shared quota, a button press checks at most 12
/// distinct IPs; HTTP 429 immediately disables further lookups for the session.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';

import 'models/vpngate_models.dart';
import 'xehn_gate_policy.dart';
import 'xehn_gate_preferences.dart';
import 'xehn_isp_classifier.dart';

class XehnGateDiagnostics {
  XehnGateDiagnostics({HttpClient? client}) : _http = client ?? HttpClient() {
    _http.connectionTimeout = const Duration(seconds: 3);
  }

  final HttpClient _http;
  final Map<String, int> localRttMs = {};
  final Map<String, DateTime> _tcpMeasuredAt = {};
  final Set<String> tcpUnreachable = {};
  static const measurementTtl = Duration(minutes: 2);

  /// Only use locally collected values while fresh. Reprobe after switching
  /// Wi-Fi/mobile data, waking from sleep, or beginning another selection.
  Map<String, int> get freshRttMs {
    final now = DateTime.now();
    return {
      for (final e in localRttMs.entries)
        if (_tcpMeasuredAt[e.key] case final at?
            when !now.difference(at).isNegative &&
                now.difference(at) <= measurementTtl)
          e.key: e.value,
    };
  }

  int? freshRtt(String id) => freshRttMs[id];

  Future<List<VpnGateServer>> pickRegion(
    String country,
    bool Function() current,
    XehnGatePreferences pref,
    Map<String, int> fraud,
    Map<String, String> levels,
  ) async {
    const channel = MethodChannel('io.github.georgexie2333.usque/engine');
    final key = DateTime.now().microsecondsSinceEpoch.toString();
    final epoch = _probeEpoch;
    final elapsed = Stopwatch()..start();
    final now = DateTime.now();
    final denied = <String>{
      for (final entry in pref.ffraudScores.entries)
        if (!entry.value.at.isAfter(now) && entry.value.score > 10) entry.key,
      for (final entry in pref.ipureLevels.entries)
        if (!entry.value.at.isAfter(now) && entry.value.level.vetoes) entry.key,
      for (final entry in pref.purityScores.entries)
        if (!entry.value.at.isAfter(now) &&
            entry.value.score >= XehnGatePolicy.purityCleanThreshold)
          entry.key,
    };
    // Bound the UTF-8 request independently of any old preference contents.
    final nodeId = RegExp(r'^v1:[a-f0-9]{64}$');
    List<String> addresses(Iterable<String> values, int limit) => values
        .where((ip) => ip.length <= 15 && isPublicIpv4(ip))
        .take(limit)
        .toList();
    bool freshClass(String ip, XehnIpClass kind) {
      final at = _ipChecked[ip];
      return ipClasses[ip] == kind &&
          at != null &&
          !at.isAfter(now) &&
          now.difference(at) < _ipTtl;
    }

    final hints = <String, Object>{
      'last': nodeId.hasMatch(pref.lastGoodId) ? pref.lastGoodId : '',
      'denied': addresses(denied, 80),
      'home': addresses(
        ipClasses.keys.where((ip) => freshClass(ip, XehnIpClass.residential)),
        24,
      ),
      'hosting': addresses(
        ipClasses.keys.where((ip) => freshClass(ip, XehnIpClass.datacenter)),
        24,
      ),
      'cooling': pref.failedAt.entries
          .where(
            (e) =>
                nodeId.hasMatch(e.key) &&
                !e.value.isAfter(now) &&
                now.difference(e.value) < XehnGatePolicy.failureCooldown,
          )
          .take(10)
          .map((e) => e.key)
          .toList(),
    };
    Future<Map<Object?, Object?>?> call(String action) => channel
        .invokeMapMethod<Object?, Object?>('probeXehnVpnGate', {
          'pick_action': action,
          if (action == 'start') 'pick_hints': hints,
          'pick_id': key,
          'probe_country': country,
        })
        .timeout(const Duration(seconds: 9));
    var done = false;
    try {
      var reply = await call('start');
      while (current() && epoch == _probeEpoch && reply?['picking'] == true) {
        if (elapsed.elapsed > const Duration(seconds: 38)) {
          throw TimeoutException('VPN Gate selection');
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (!current() || epoch != _probeEpoch) return const [];
        reply = await call('poll');
      }
      if (!current() || epoch != _probeEpoch) return const [];
      final rows = reply?['probes'];
      if (reply?['probe_path'] != 'warp' ||
          reply?['picking'] != false ||
          rows is! List ||
          rows.length > 16) {
        throw StateError('Invalid VPN Gate shortlist');
      }
      final result = <VpnGateServer>[];
      for (final row in rows) {
        if (row is! Map || row['server'] is! Map) {
          throw StateError('Invalid VPN Gate row');
        }
        final node = VpnGateServer.fromMap(row['server'] as Map);
        final ms = row['latency_ms'];
        if (node.countryCode != country ||
            node.id != row['id'] ||
            node.unsupportedReason != null ||
            node.tcpPort == null ||
            ms is! int ||
            ms < 1 ||
            ms > 3000) {
          throw StateError('Invalid VPN Gate measurement');
        }
        localRttMs[node.id] = ms;
        _tcpMeasuredAt[node.id] = DateTime.now();
        if (row['fraud'] case final int value) fraud[node.ip] = value;
        if (row['level'] case final String value) levels[node.ip] = value;
        result.add(node);
      }
      done = true;
      return result;
    } finally {
      if (!done) {
        try {
          await call('cancel');
        } on Object {
          // A stopped service has already retired the worker.
        }
      }
    }
  }

  int _probeEpoch = 0;

  void resetNetworkProbes() {
    _probeEpoch++;
    localRttMs.clear();
    _tcpMeasuredAt.clear();
    tcpUnreachable.clear();
  }

  final Map<String, XehnIpClass> ipClasses = {};
  final Map<String, String> ispNames = {};
  final Map<String, DateTime> _ipChecked = {};
  bool _quotaExceeded = false;
  static const maxPerPress = 12;
  static const _ipTtl = Duration(hours: 24);

  bool get quotaExceeded => _quotaExceeded;

  static bool isPublicIpv4(String ip) {
    final address = InternetAddress.tryParse(ip);
    if (address == null || address.type != InternetAddressType.IPv4) {
      return false;
    }
    final b = address.rawAddress;
    return !(b[0] == 0 ||
        b[0] == 10 ||
        b[0] == 127 ||
        b[0] >= 224 ||
        b[0] == 100 && b[1] >= 64 && b[1] <= 127 ||
        b[0] == 169 && b[1] == 254 ||
        b[0] == 172 && b[1] >= 16 && b[1] <= 31 ||
        b[0] == 192 && b[1] == 168 ||
        b[0] == 192 && b[1] == 88 && b[2] == 99 ||
        b[0] == 192 && b[1] == 0 && (b[2] == 0 || b[2] == 2) ||
        b[0] == 198 &&
            (b[1] == 18 || b[1] == 19 || b[1] == 51 && b[2] == 100) ||
        b[0] == 203 && b[1] == 0 && b[2] == 113);
  }

  /// Returns null if no validated endpoint port exists or TCP is unreachable.
  /// The socket is destroyed immediately; no traffic is injected into the VPN.
  Future<int?> probeTcp(VpnGateServer node) async {
    final port = node.tcpPort;
    if (port == null || port < 1 || port > 65535 || !isPublicIpv4(node.ip)) {
      return null;
    }
    final epoch = _probeEpoch;
    final watch = Stopwatch()..start();
    try {
      final socket = await Socket.connect(
        node.ip,
        port,
        timeout: const Duration(seconds: 3),
      );
      watch.stop();
      socket.destroy();
      if (epoch != _probeEpoch) return null;
      final ms = watch.elapsedMilliseconds.clamp(1, 9999).toInt();
      localRttMs[node.id] = ms;
      _tcpMeasuredAt[node.id] = DateTime.now();
      tcpUnreachable.remove(node.id);
      return ms;
    } on SocketException {
      if (epoch != _probeEpoch) return null;
      tcpUnreachable.add(node.id);
      localRttMs.remove(node.id);
      _tcpMeasuredAt.remove(node.id);
      return null;
    } on TimeoutException {
      if (epoch != _probeEpoch) return null;
      tcpUnreachable.add(node.id);
      localRttMs.remove(node.id);
      _tcpMeasuredAt.remove(node.id);
      return null;
    }
  }

  /// Uses the native WARP control network rather than the final VPN exit or
  /// Android's physical network. The native side resolves only validated IDs
  /// from the official snapshot. A transport/IPC error is not a failed relay.
  Future<void> probeWarpBatch(List<VpnGateServer> nodes, String country) async {
    if (nodes.isEmpty) return;
    if (nodes.length > 8 || !XehnGatePolicy.validCountry(country)) {
      throw ArgumentError('Invalid WARP probe batch');
    }
    final epoch = _probeEpoch;
    const channel = MethodChannel('io.github.georgexie2333.usque/engine');
    final reply = await channel
        .invokeMapMethod<Object?, Object?>('probeXehnVpnGate', {
          'probe_country': country,
          'probe_ids': [
            for (final node in nodes)
              {'server_id': node.id, 'config_sha256': node.configSha256},
          ],
        })
        .timeout(const Duration(seconds: 9));
    if (epoch != _probeEpoch) return;
    if (reply == null ||
        reply['probe_path'] != 'warp' ||
        reply['probes'] is! List) {
      throw StateError('WARP probe result unavailable');
    }
    final expected = nodes.map((node) => node.id).toSet();
    final measured = <String, int?>{};
    for (final item in reply['probes'] as List) {
      if (item is! Map || item['id'] is! String) {
        throw StateError('Invalid probe row');
      }
      final id = item['id'] as String;
      final ms = item['latency_ms'];
      if (!expected.contains(id) ||
          measured.containsKey(id) ||
          (ms != null && (ms is! int || ms < 1 || ms > 3000))) {
        throw StateError('Invalid probe result');
      }
      measured[id] = ms as int?;
    }
    for (final entry in measured.entries) {
      if (entry.value case final ms?) {
        localRttMs[entry.key] = ms;
        _tcpMeasuredAt[entry.key] = DateTime.now();
        tcpUnreachable.remove(entry.key);
      } else {
        localRttMs.remove(entry.key);
        _tcpMeasuredAt.remove(entry.key);
        tcpUnreachable.add(entry.key);
      }
    }
  }

  /// Limited, optional IP ownership hint. No key, no privileged credentials.
  /// Reuses XEHN's ASN + ISP + hosting-name evidence; not proof of residency.
  Future<XehnIpClass> classify(VpnGateServer node) async {
    final ip = node.ip;
    if (!isPublicIpv4(ip) || _quotaExceeded) return XehnIpClass.unknown;
    if (_ipChecked[ip] case final seen?
        when DateTime.now().difference(seen) < _ipTtl) {
      return ipClasses[ip] ?? XehnIpClass.unknown;
    }
    // Bound request size and ensure only the intended host is queried.
    final uri = Uri.https('api.ipapi.is', '/', {'q': ip});
    try {
      final request = await _http
          .getUrl(uri)
          .timeout(const Duration(seconds: 4));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final response = await request.close().timeout(
        const Duration(seconds: 4),
      );
      if (response.statusCode == 429 || response.statusCode == 403) {
        _quotaExceeded = true;
        await response.drain<void>();
        return XehnIpClass.unknown;
      }
      if (response.statusCode != 200) {
        await response.drain<void>();
        return XehnIpClass.unknown;
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 4))) {
        bytes.addAll(chunk);
        if (bytes.length > 16384) return XehnIpClass.unknown;
      }
      final json = jsonDecode(utf8.decode(bytes));
      if (json is! Map<String, dynamic> ||
          json['ip'] != ip ||
          json['is_bogon'] == true) {
        return XehnIpClass.unknown;
      }
      // Bring over XEHN's public-vpn hostname, strong datacenter ASN and
      // ISP-brand rules. Keyless API responses supply owner+ASN but generally
      // not premium hosting flags; never call this a verified residential IP.
      final kind = XehnIspClassifier.classify(json, hostname: node.hostname);
      ispNames[ip] = XehnIspClassifier.ownership(json);
      ipClasses[ip] = kind;
      _ipChecked[ip] = DateTime.now();
      return kind;
    } on Object {
      return XehnIpClass.unknown;
    }
  }

  static XehnIpClass classifyCompanyName(String name) =>
      XehnIspClassifier.classifyName(name);

  void dispose() {
    resetNetworkProbes();
    _http.close(force: true);
  }
}
