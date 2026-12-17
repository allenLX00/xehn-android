import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:usque/models/vpngate_models.dart';
import 'package:usque/xehn_ffraud_prescreen.dart';
import 'package:usque/xehn_gate_preferences.dart';

VpnGateServer node(String id, String ip, {int? tcpPort}) => VpnGateServer(
  id: id,
  ip: ip,
  hostname: '$id.vpngate.example',
  configSha256: 'sha-$id',
  countryCode: 'JP',
  tcpPort: tcpPort ?? 443,
);

/// A fake FFraud fetcher backed by canned scores. A null score means the
/// lookup fails (network error, timeout, no score) — the candidate is
/// unmeasured, never dropped.
({FfraudFetcher fetch, List<String> calls}) fetcherFrom(
  Map<String, int?> scores,
) {
  final calls = <String>[];
  Future<Map<String, dynamic>?> fetch(String ip) async {
    calls.add(ip);
    final score = scores[ip];
    if (score == null) return null;
    return {
      'ip': ip,
      'fraud_score': score,
      'risk': score <= 10 ? 'none' : 'high',
      'success': true,
    };
  }

  return (fetch: fetch, calls: calls);
}

/// Device-shaped FFraud response, copied from the live 8.8.8.8 reply
/// (fraud_score 5, risk "none") with the IP and score swapped in.
Map<String, dynamic> ffraudJson(String ip, int score) => {
  'ip': ip,
  'fraud_score': score,
  'risk': 'none',
  'success': true,
  'vpn': false,
  'proxy': false,
  'tor': false,
  'hosting': false,
  'is_residential_proxy': false,
};

/// A fake IPure fetcher backed by canned report levels. A null level
/// means the lookup returns no cached report (401 unknown IP, timeout,
/// error) — no data, neutral, never a veto.
({IpureFetcher fetch, List<String> calls}) ipureFetcherFrom(
  Map<String, String?> levels,
) {
  final calls = <String>[];
  Future<Map<String, dynamic>?> fetch(String ip) async {
    calls.add(ip);
    final level = levels[ip];
    if (level == null) return null;
    return ipureJson(ip, level);
  }

  return (fetch: fetch, calls: calls);
}

/// Device-shaped IPure cached-report response, copied from the live
/// 8.8.8.8 reply (purity 68, level "suspicious") with IP/level swapped in.
Map<String, dynamic> ipureJson(String ip, String level, {int purity = 68}) => {
  'ip': ip,
  'risk': {'purity': purity, 'level': level, 'label': level},
};

void main() {
  group('XehnFfraudPrescreen.scoreFromJson (M6-R7)', () {
    test('valid device-shaped response parses', () {
      expect(
        XehnFfraudPrescreen.scoreFromJson(
          ffraudJson('203.0.113.5', 5),
          '203.0.113.5',
        ),
        5,
      );
    });

    test('ip mismatch, failed lookup, missing or out-of-range score is null',
        () {
      expect(
        XehnFfraudPrescreen.scoreFromJson(
          ffraudJson('203.0.113.5', 5),
          '203.0.113.6',
        ),
        isNull,
      );
      expect(
        XehnFfraudPrescreen.scoreFromJson({
          'ip': '203.0.113.5',
          'fraud_score': 5,
          'success': false,
        }, '203.0.113.5'),
        isNull,
      );
      expect(
        XehnFfraudPrescreen.scoreFromJson({
          'ip': '203.0.113.5',
          'success': true,
        }, '203.0.113.5'),
        isNull,
      );
      expect(
        XehnFfraudPrescreen.scoreFromJson(
          ffraudJson('203.0.113.5', 101),
          '203.0.113.5',
        ),
        isNull,
      );
      expect(
        XehnFfraudPrescreen.scoreFromJson(
          ffraudJson('203.0.113.5', -1),
          '203.0.113.5',
        ),
        isNull,
      );
    });

    test('a double fraud_score coerces to int', () {
      expect(
        XehnFfraudPrescreen.scoreFromJson({
          'ip': '203.0.113.5',
          'fraud_score': 10.0,
          'success': true,
        }, '203.0.113.5'),
        10,
      );
    });
  });

  group('XehnFfraudPrescreen threshold (M6-R7, decided ≤ 10)', () {
    test('boundary follows the single threshold constant', () {
      // DECIDED by the user 2026-11-28: FFraud primary + IPure auxiliary,
      // fraud_score <= 10 inclusive. The threshold is ONE constant; these
      // expectations follow it either way.
      final threshold = XehnFfraudPrescreen.passThreshold;
      expect(XehnFfraudPrescreen.passes(threshold - 1), isTrue);
      expect(XehnFfraudPrescreen.passes(threshold), isTrue);
      expect(XehnFfraudPrescreen.passes(threshold + 1), isFalse);
      // The known-clean reference IP 221.103.116.184 (M6-R3 exit, IPPure
      // fraudScore 3%, residential SoftBank) scores FFraud exactly 10.
      // It passes only while the threshold is inclusive of 10.
      expect(XehnFfraudPrescreen.passes(10), threshold >= 10);
    });
  });

  group('XehnFfraudPrescreen.screen (M6-R7)', () {
    test('drops high-fraud candidates and backfills to 16', () async {
      // 32 proven-reachable candidates in RTT order (probe pool 20 would
      // cap the fetch at 20; the screen stops once the shortlist is full).
      // #3 scores 85 and #7 scores 11: both above the threshold, both
      // dropped. #10 scores exactly 10: the reference-IP value, kept.
      final candidates = List.generate(
        32,
        (i) => node('n${i + 1}', '203.0.113.${i + 1}'),
      );
      final scores = <String, int?>{
        for (final c in candidates) c.ip: 5,
        '203.0.113.3': 85,
        '203.0.113.7': 11,
        '203.0.113.10': 10,
      };
      final fake = fetcherFrom(scores);
      final outcome = await XehnFfraudPrescreen.screen(
        candidates: candidates,
        cachedScores: const {},
        fetch: fake.fetch,
        ipureFetch: (_) async => null,
      );
      expect(outcome.kept.length, 16);
      expect(
        outcome.kept.map((n) => n.id).toList(),
        [
          'n1', 'n2', 'n4', 'n5', 'n6', 'n8', 'n9', 'n10',
          'n11', 'n12', 'n13', 'n14', 'n15', 'n16', 'n17', 'n18',
        ],
      );
      expect(outcome.report.dropped, 2);
      expect(outcome.report.ran, isTrue);
      // Bounded queries: the chunk that filled the shortlist (17-24) was
      // fetched, but nothing past it (25-32) ever was.
      expect(fake.calls.length, 24);
      expect(fake.calls.contains('203.0.113.25'), isFalse);
    });

    test('cached scores are reused with no network call', () async {
      final candidates = [
        node('a', '203.0.113.1'),
        node('b', '203.0.113.2'),
        node('c', '203.0.113.3'),
      ];
      var calls = 0;
      Future<Map<String, dynamic>?> fetch(String ip) async {
        calls++;
        throw StateError('must not fetch a cached IP');
      }

      final outcome = await XehnFfraudPrescreen.screen(
        candidates: candidates,
        cachedScores: {'203.0.113.1': 4, '203.0.113.2': 9, '203.0.113.3': 50},
        fetch: fetch,
        ipureFetch: (_) async => null,
      );
      expect(calls, 0);
      expect(outcome.report.cached, 3);
      expect(outcome.report.queried, 0);
      expect(outcome.kept.map((n) => n.id).toList(), ['a', 'b']);
      expect(outcome.report.dropped, 1);
      expect(outcome.freshScores, isEmpty);
    });

    test('FFraud failure leaves candidates neutral and reports not run',
        () async {
      final candidates = [
        node('a', '203.0.113.1'),
        node('b', '203.0.113.2'),
        node('c', '203.0.113.3'),
      ];
      final outcome = await XehnFfraudPrescreen.screen(
        candidates: candidates,
        cachedScores: const {},
        fetch: (_) async => null,
        ipureFetch: (_) async => null,
      );
      expect(outcome.kept.map((n) => n.id).toList(), ['a', 'b', 'c']);
      expect(outcome.report.ran, isFalse);
      expect(outcome.report.notRunReason, 'FFraud 不可用');
      expect(outcome.report.unmeasured, 3);
      expect(outcome.report.summary, startsWith('未做预筛'));
    });

    test('partial failure keeps neutral nodes and still drops dirty ones',
        () async {
      final candidates = [
        node('clean', '203.0.113.1'),
        node('dirty', '203.0.113.2'),
        node('unknown', '203.0.113.3'),
      ];
      final fake = fetcherFrom({
        '203.0.113.1': 5,
        '203.0.113.2': 85,
        '203.0.113.3': null,
      });
      final outcome = await XehnFfraudPrescreen.screen(
        candidates: candidates,
        cachedScores: const {},
        fetch: fake.fetch,
        ipureFetch: (_) async => null,
      );
      expect(outcome.kept.map((n) => n.id).toList(), ['clean', 'unknown']);
      expect(outcome.report.dropped, 1);
      expect(outcome.report.unmeasured, 1);
      expect(outcome.report.ran, isTrue);
      expect(outcome.report.summary, contains('筛除 1 个高风险节点'));
    });

    test('shortlist stays short when too few clean candidates exist',
        () async {
      final candidates = [
        node('a', '203.0.113.1'),
        node('b', '203.0.113.2'),
        node('c', '203.0.113.3'),
      ];
      final fake = fetcherFrom({
        '203.0.113.1': 90,
        '203.0.113.2': 88,
        '203.0.113.3': 4,
      });
      final outcome = await XehnFfraudPrescreen.screen(
        candidates: candidates,
        cachedScores: const {},
        fetch: fake.fetch,
        ipureFetch: (_) async => null,
      );
      // Never padded with dirty nodes to reach 16.
      expect(outcome.kept.map((n) => n.id).toList(), ['c']);
      expect(outcome.report.dropped, 2);
    });

    test('overall budget expiry leaves the rest unmeasured, never hangs',
        () async {
      final candidates = List.generate(
        8,
        (i) => node('n${i + 1}', '203.0.113.${i + 1}'),
      );
      Future<Map<String, dynamic>?> slowFetch(String ip) async {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        return ffraudJson(ip, 5);
      }

      final watch = Stopwatch()..start();
      final outcome = await XehnFfraudPrescreen.screen(
        candidates: candidates,
        cachedScores: const {},
        fetch: slowFetch,
        ipureFetch: (_) async => null,
        overallBudget: const Duration(milliseconds: 200),
      );
      watch.stop();
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
      expect(outcome.kept.length, 8);
      expect(outcome.report.unmeasured, 8);
    });
  });

  group('XehnFfraudPrescreen.fetchScoreJson (M6-R7)', () {
    late HttpServer server;
    late int port;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      port = server.port;
      server.listen((HttpRequest request) async {
        final ip = request.uri.pathSegments.last;
        switch (ip) {
          case '203.0.113.5':
            request.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(ffraudJson(ip, 7)));
          case '203.0.113.6':
            // Wrong IP in the payload: not a score for the requested IP.
            request.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(ffraudJson('203.0.113.99', 7)));
          case '203.0.113.7':
            request.response.statusCode = 429;
          case '203.0.113.8':
            request.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.json
              ..write('not json{');
          default:
            request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    Uri localUrl(String ip) =>
        Uri.http('127.0.0.1:$port', '/public/ip/$ip');

    test('parses a live-shaped response', () async {
      final json = await XehnFfraudPrescreen.fetchScoreJson(
        '203.0.113.5',
        urlFor: localUrl,
      );
      expect(json, isNotNull);
      expect(XehnFfraudPrescreen.scoreFromJson(json!, '203.0.113.5'), 7);
    });

    test('mismatched IP, 429 and malformed JSON all return null', () async {
      final mismatched = await XehnFfraudPrescreen.fetchScoreJson(
        '203.0.113.6',
        urlFor: localUrl,
      );
      expect(mismatched, isNotNull);
      expect(
        XehnFfraudPrescreen.scoreFromJson(mismatched!, '203.0.113.6'),
        isNull,
      );
      expect(
        await XehnFfraudPrescreen.fetchScoreJson(
          '203.0.113.7',
          urlFor: localUrl,
        ),
        isNull,
      );
      expect(
        await XehnFfraudPrescreen.fetchScoreJson(
          '203.0.113.8',
          urlFor: localUrl,
        ),
        isNull,
      );
      expect(
        await XehnFfraudPrescreen.fetchScoreJson(
          '203.0.113.9',
          urlFor: localUrl,
        ),
        isNull,
      );
    });
  });

  group('XehnGatePreferences FFraud cache (M6-R7)', () {
    test('measured scores round-trip per candidate IP', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final pref = await XehnGatePreferences.load();
      await pref.rememberFfraud('221.103.116.184', 10);
      await pref.rememberFfraud('119.244.114.221', 42);
      expect(pref.ffraudScoreFor('221.103.116.184'), 10);
      expect(pref.ffraudScoreFor('119.244.114.221'), 42);
      expect(pref.ffraudScoreFor('203.0.113.9'), isNull);
      // FFraud and IPPure caches never mix.
      expect(pref.purityScoreFor('221.103.116.184'), isNull);
    });

    test('out-of-range scores and empty IPs are never stored', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final pref = await XehnGatePreferences.load();
      await pref.rememberFfraud('203.0.113.1', 101);
      await pref.rememberFfraud('203.0.113.2', -1);
      await pref.rememberFfraud('', 3);
      expect(pref.ffraudScores, isEmpty);
    });

    test('entries older than 7 days read as unmeasured', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final pref = await XehnGatePreferences.load();
      await pref.rememberFfraud(
        '203.0.113.1',
        3,
        now: DateTime.now().subtract(const Duration(days: 8)),
      );
      await pref.rememberFfraud(
        '203.0.113.2',
        5,
        now: DateTime.now().subtract(const Duration(days: 6)),
      );
      expect(pref.ffraudScoreFor('203.0.113.1'), isNull);
      expect(pref.ffraudScoreFor('203.0.113.2'), 5);
    });
  });

  group('XehnFfraudPrescreen.levelFromJson (M6-R7)', () {
    test('all six levels parse, case-insensitively', () {
      expect(
        XehnFfraudPrescreen.levelFromJson(ipureJson('8.8.8.8', 'pristine')),
        IpureLevel.pristine,
      );
      expect(
        XehnFfraudPrescreen.levelFromJson(ipureJson('8.8.8.8', 'clean')),
        IpureLevel.clean,
      );
      expect(
        XehnFfraudPrescreen.levelFromJson(ipureJson('8.8.8.8', 'neutral')),
        IpureLevel.neutral,
      );
      expect(
        XehnFfraudPrescreen.levelFromJson(ipureJson('8.8.8.8', 'suspicious')),
        IpureLevel.suspicious,
      );
      expect(
        XehnFfraudPrescreen.levelFromJson(ipureJson('8.8.8.8', 'risky')),
        IpureLevel.risky,
      );
      expect(
        XehnFfraudPrescreen.levelFromJson(ipureJson('8.8.8.8', 'dangerous')),
        IpureLevel.dangerous,
      );
      // The live reply spells it lowercase; a capitalized variant must
      // still parse rather than silently becoming "no data".
      expect(
        XehnFfraudPrescreen.levelFromJson(ipureJson('8.8.8.8', 'Suspicious')),
        IpureLevel.suspicious,
      );
    });

    test('missing risk, unknown level or wrong shape is null (no data)',
        () {
      expect(XehnFfraudPrescreen.levelFromJson({'ip': '8.8.8.8'}), isNull);
      expect(
        XehnFfraudPrescreen.levelFromJson(ipureJson('8.8.8.8', 'weird')),
        isNull,
      );
      expect(
        XehnFfraudPrescreen.levelFromJson({
          'ip': '8.8.8.8',
          'risk': 'suspicious',
        }),
        isNull,
      );
      expect(
        XehnFfraudPrescreen.levelFromJson({
          'ip': '8.8.8.8',
          'risk': {'purity': 68},
        }),
        isNull,
      );
    });

    test('veto set is exactly suspicious / risky / dangerous', () {
      expect(IpureLevel.pristine.vetoes, isFalse);
      expect(IpureLevel.clean.vetoes, isFalse);
      expect(IpureLevel.neutral.vetoes, isFalse);
      expect(IpureLevel.suspicious.vetoes, isTrue);
      expect(IpureLevel.risky.vetoes, isTrue);
      expect(IpureLevel.dangerous.vetoes, isTrue);
    });
  });

  group('XehnFfraudPrescreen.screen IPure auxiliary (M6-R7)', () {
    test('cached suspicious report vetoes; cached level costs no lookup',
        () async {
      final candidates = [
        node('a', '203.0.113.1'),
        node('b', '203.0.113.2'),
        node('c', '203.0.113.3'),
      ];
      final fake = fetcherFrom({
        '203.0.113.1': 5,
        '203.0.113.2': 5,
        '203.0.113.3': 5,
      });
      // No cached report for a and c: the lookup runs and finds nothing
      // (401). b's cached suspicious level must cost no lookup.
      final ipure = ipureFetcherFrom({});
      final outcome = await XehnFfraudPrescreen.screen(
        candidates: candidates,
        cachedScores: const {},
        cachedIpureLevels: {'203.0.113.2': IpureLevel.suspicious},
        fetch: fake.fetch,
        ipureFetch: ipure.fetch,
      );
      expect(Set.of(ipure.calls), {'203.0.113.1', '203.0.113.3'});
      expect(outcome.kept.map((n) => n.id).toList(), ['a', 'c']);
      expect(outcome.report.ipureVetoed, 1);
      expect(outcome.report.ipureChecked, 1);
      expect(outcome.report.dropped, 0);
      expect(outcome.freshIpureLevels, isEmpty);
      expect(outcome.report.summary, contains('FFraud 预筛 + IPure 印证'));
      expect(outcome.report.summary, contains('IPure 否决 1 个'));
    });

    test('fresh IPure veto drops and is returned for caching', () async {
      final candidates = [
        node('a', '203.0.113.1'),
        node('b', '203.0.113.2'),
        node('c', '203.0.113.3'),
      ];
      final fake = fetcherFrom({
        '203.0.113.1': 5,
        '203.0.113.2': 5,
        '203.0.113.3': 5,
      });
      final ipure = ipureFetcherFrom({
        '203.0.113.1': 'clean',
        '203.0.113.2': 'dangerous',
        '203.0.113.3': null,
      });
      final outcome = await XehnFfraudPrescreen.screen(
        candidates: candidates,
        cachedScores: const {},
        fetch: fake.fetch,
        ipureFetch: ipure.fetch,
      );
      expect(outcome.kept.map((n) => n.id).toList(), ['a', 'c']);
      expect(outcome.report.ipureVetoed, 1);
      expect(outcome.report.ipureChecked, 2);
      expect(outcome.freshIpureLevels, {
        '203.0.113.1': IpureLevel.clean,
        '203.0.113.2': IpureLevel.dangerous,
      });
    });

    test('IPure 401 (no cached report) is neutral, shortlist unchanged',
        () async {
      final candidates = [
        node('a', '203.0.113.1'),
        node('b', '203.0.113.2'),
        node('c', '203.0.113.3'),
      ];
      final fake = fetcherFrom({
        '203.0.113.1': 5,
        '203.0.113.2': 5,
        '203.0.113.3': 5,
      });
      final outcome = await XehnFfraudPrescreen.screen(
        candidates: candidates,
        cachedScores: const {},
        fetch: fake.fetch,
        // 401 unknown IP for every candidate: no data at all.
        ipureFetch: (_) async => null,
      );
      expect(outcome.kept.map((n) => n.id).toList(), ['a', 'b', 'c']);
      expect(outcome.report.ipureChecked, 0);
      expect(outcome.report.ipureVetoed, 0);
      expect(outcome.report.summary, startsWith('仅 FFraud 预筛'));
    });

    test('IPure timeout is neutral, never hangs the tap', () async {
      final candidates = [
        node('a', '203.0.113.1'),
        node('b', '203.0.113.2'),
        node('c', '203.0.113.3'),
      ];
      final fake = fetcherFrom({
        '203.0.113.1': 5,
        '203.0.113.2': 5,
        '203.0.113.3': 5,
      });
      Future<Map<String, dynamic>?> slowIpure(String ip) async {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        return ipureJson(ip, 'clean');
      }

      final watch = Stopwatch()..start();
      final outcome = await XehnFfraudPrescreen.screen(
        candidates: candidates,
        cachedScores: const {},
        fetch: fake.fetch,
        ipureFetch: slowIpure,
        overallBudget: const Duration(milliseconds: 200),
      );
      watch.stop();
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
      expect(outcome.kept.map((n) => n.id).toList(), ['a', 'b', 'c']);
      expect(outcome.report.ipureChecked, 0);
      expect(outcome.report.ipureVetoed, 0);
    });

    test('cached IPure levels are reused with no network call', () async {
      final candidates = [
        node('a', '203.0.113.1'),
        node('b', '203.0.113.2'),
        node('c', '203.0.113.3'),
      ];
      final fake = fetcherFrom({
        '203.0.113.1': 5,
        '203.0.113.2': 5,
        '203.0.113.3': 5,
      });
      var calls = 0;
      Future<Map<String, dynamic>?> fetch(String ip) async {
        calls++;
        throw StateError('must not fetch a cached IPure level');
      }

      final outcome = await XehnFfraudPrescreen.screen(
        candidates: candidates,
        cachedScores: const {},
        cachedIpureLevels: {
          '203.0.113.1': IpureLevel.clean,
          '203.0.113.2': IpureLevel.suspicious,
          '203.0.113.3': IpureLevel.neutral,
        },
        fetch: fake.fetch,
        ipureFetch: fetch,
      );
      expect(calls, 0);
      expect(outcome.kept.map((n) => n.id).toList(), ['a', 'c']);
      expect(outcome.report.ipureChecked, 3);
      expect(outcome.report.ipureVetoed, 1);
      expect(outcome.freshIpureLevels, isEmpty);
    });

    test('IPure is only consulted for candidates that passed FFraud',
        () async {
      final candidates = [
        node('dirty', '203.0.113.1'),
        node('unknown', '203.0.113.2'),
        node('clean', '203.0.113.3'),
      ];
      final fake = fetcherFrom({
        '203.0.113.1': 85,
        '203.0.113.2': null,
        '203.0.113.3': 5,
      });
      final ipure = ipureFetcherFrom({'203.0.113.3': 'clean'});
      final outcome = await XehnFfraudPrescreen.screen(
        candidates: candidates,
        cachedScores: const {},
        fetch: fake.fetch,
        ipureFetch: ipure.fetch,
      );
      expect(ipure.calls, ['203.0.113.3']);
      expect(outcome.kept.map((n) => n.id).toList(), ['unknown', 'clean']);
    });
  });

  group('XehnFfraudPrescreen.fetchIpureJson (M6-R7)', () {
    late HttpServer server;
    late int port;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      port = server.port;
      server.listen((HttpRequest request) async {
        final file = request.uri.pathSegments.last;
        switch (file) {
          case '203.0.113.5.json':
            request.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(ipureJson('203.0.113.5', 'suspicious')));
          case '203.0.113.6.json':
            // Unknown IP: the live 401 for an IP with no stored report.
            request.response
              ..statusCode = HttpStatus.unauthorized
              ..headers.contentType = ContentType.json
              ..write(
                jsonEncode({
                  'error':
                      'A valid API key is required for a programmatic '
                      'lookup of an unknown IP',
                  'code': 'invalid_api_key',
                }),
              );
          case '203.0.113.7.json':
            request.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.json
              ..write('not json{');
          case '203.0.113.8.json':
            request.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({'ip': '203.0.113.8'}));
          default:
            request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    Uri localUrl(String ip) => Uri.http('127.0.0.1:$port', '/en/ip/$ip.json');

    test('parses a live-shaped cached report', () async {
      final json = await XehnFfraudPrescreen.fetchIpureJson(
        '203.0.113.5',
        urlFor: localUrl,
      );
      expect(json, isNotNull);
      expect(
        XehnFfraudPrescreen.levelFromJson(json!),
        IpureLevel.suspicious,
      );
    });

    test('401, malformed JSON and missing risk all yield no level', () async {
      expect(
        await XehnFfraudPrescreen.fetchIpureJson(
          '203.0.113.6',
          urlFor: localUrl,
        ),
        isNull,
      );
      expect(
        await XehnFfraudPrescreen.fetchIpureJson(
          '203.0.113.7',
          urlFor: localUrl,
        ),
        isNull,
      );
      final noRisk = await XehnFfraudPrescreen.fetchIpureJson(
        '203.0.113.8',
        urlFor: localUrl,
      );
      expect(noRisk, isNotNull);
      expect(XehnFfraudPrescreen.levelFromJson(noRisk!), isNull);
      expect(
        await XehnFfraudPrescreen.fetchIpureJson(
          '203.0.113.9',
          urlFor: localUrl,
        ),
        isNull,
      );
    });
  });

  group('XehnGatePreferences IPure cache (M6-R7)', () {
    test('measured levels round-trip per candidate IP', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final pref = await XehnGatePreferences.load();
      await pref.rememberIpure('8.8.8.8', IpureLevel.suspicious);
      await pref.rememberIpure('203.0.113.1', IpureLevel.clean);
      expect(pref.ipureLevelFor('8.8.8.8'), IpureLevel.suspicious);
      expect(pref.ipureLevelFor('203.0.113.1'), IpureLevel.clean);
      expect(pref.ipureLevelFor('203.0.113.9'), isNull);
      // IPure levels never mix with either score cache.
      expect(pref.ffraudScoreFor('8.8.8.8'), isNull);
      expect(pref.purityScoreFor('8.8.8.8'), isNull);
    });

    test('empty IPs are never stored', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final pref = await XehnGatePreferences.load();
      await pref.rememberIpure('', IpureLevel.clean);
      expect(pref.ipureLevels, isEmpty);
    });

    test('entries older than 7 days read as no data', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final pref = await XehnGatePreferences.load();
      await pref.rememberIpure(
        '203.0.113.1',
        IpureLevel.clean,
        now: DateTime.now().subtract(const Duration(days: 8)),
      );
      await pref.rememberIpure(
        '203.0.113.2',
        IpureLevel.suspicious,
        now: DateTime.now().subtract(const Duration(days: 6)),
      );
      expect(pref.ipureLevelFor('203.0.113.1'), isNull);
      expect(pref.ipureLevelFor('203.0.113.2'), IpureLevel.suspicious);
    });

    test('an unknown level string in storage is ignored', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'xehn.v2.gate.ipure': <String>[
          '203.0.113.1|weird|${DateTime.now().toIso8601String()}',
        ],
      });
      final pref = await XehnGatePreferences.load();
      expect(pref.ipureLevels, isEmpty);
    });
  });

  group('XehnFfraudPrescreen.nodeLabel (M6-R7)', () {
    const shortlist = true;
    const directory = false;

    test('a fresh score shows as "FFraud <score>"', () {
      expect(
        XehnFfraudPrescreen.nodeLabel(
          ffraudScore: 5,
          ipureLevel: null,
          shortlistShowing: shortlist,
          prescreenRan: true,
        ),
        'FFraud 5',
      );
      // The reference IP value: 10, inclusive.
      expect(
        XehnFfraudPrescreen.nodeLabel(
          ffraudScore: 10,
          ipureLevel: null,
          shortlistShowing: shortlist,
          prescreenRan: true,
        ),
        'FFraud 10',
      );
    });

    test('a contributing IPure report appends its level', () {
      expect(
        XehnFfraudPrescreen.nodeLabel(
          ffraudScore: 5,
          ipureLevel: IpureLevel.clean,
          shortlistShowing: shortlist,
          prescreenRan: true,
        ),
        'FFraud 5 · IPure clean',
      );
      expect(
        XehnFfraudPrescreen.nodeLabel(
          ffraudScore: 3,
          ipureLevel: IpureLevel.neutral,
          shortlistShowing: shortlist,
          prescreenRan: true,
        ),
        'FFraud 3 · IPure neutral',
      );
    });

    test('an unmeasured node in the shortlist reads 未测', () {
      expect(
        XehnFfraudPrescreen.nodeLabel(
          ffraudScore: null,
          ipureLevel: null,
          shortlistShowing: shortlist,
          prescreenRan: true,
        ),
        '未测',
      );
    });

    test('no score is shown when the pre-screen did not run', () {
      expect(
        XehnFfraudPrescreen.nodeLabel(
          ffraudScore: null,
          ipureLevel: null,
          shortlistShowing: shortlist,
          prescreenRan: false,
        ),
        isNull,
      );
    });

    test('the full directory never shows 未测, but a cached score shows',
        () {
      expect(
        XehnFfraudPrescreen.nodeLabel(
          ffraudScore: null,
          ipureLevel: null,
          shortlistShowing: directory,
          prescreenRan: true,
        ),
        isNull,
      );
      expect(
        XehnFfraudPrescreen.nodeLabel(
          ffraudScore: 5,
          ipureLevel: null,
          shortlistShowing: directory,
          prescreenRan: true,
        ),
        'FFraud 5',
      );
    });
  });
}
