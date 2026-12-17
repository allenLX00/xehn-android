import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/chain_exit_models.dart';

/// M6-R4 item 5: the engine's chain-profile JSON can carry a candidate's
/// `ipv6` as a JSON number (observed on a real phone as a `double`, which
/// made `candidate['ipv6'] as bool?` throw
/// "type 'double' is not a subtype of type 'bool?' in type cast" and
/// red-screened the "可选服务器" list while the tunnel stayed up).
/// Parsing must coerce numbers/strings to bool instead of throwing.
Map<String, Object?> profileWithCandidateIpv6(Object? ipv6) => {
  'id': 'p1',
  'revision': 'r1',
  'name': 'JP node',
  'protocol': 'openvpn',
  'endpoint': {'host': '119.244.114.221', 'port': 1426},
  'candidates': [
    {
      'endpoint': {'host': '119.244.114.221', 'port': 1426},
      if (ipv6 != _absent) 'ipv6': ipv6,
    },
  ],
};

const _absent = Object();

void main() {
  group('ChainProfileSummary candidate ipv6 coercion (M6-R4 item 5)', () {
    test('double 1.0 / 0.0 from engine JSON do not throw', () {
      final one = ChainProfileSummary.fromMap(profileWithCandidateIpv6(1.0));
      expect(one.candidates.single.ipv6, isTrue);
      final zero = ChainProfileSummary.fromMap(profileWithCandidateIpv6(0.0));
      expect(zero.candidates.single.ipv6, isFalse);
    });

    test('int 1 / 0 coerce to bool', () {
      expect(
        ChainProfileSummary.fromMap(
          profileWithCandidateIpv6(1),
        ).candidates.single.ipv6,
        isTrue,
      );
      expect(
        ChainProfileSummary.fromMap(
          profileWithCandidateIpv6(0),
        ).candidates.single.ipv6,
        isFalse,
      );
    });

    test('strings "true" / "false" / "1" / "0" coerce to bool', () {
      expect(
        ChainProfileSummary.fromMap(
          profileWithCandidateIpv6('true'),
        ).candidates.single.ipv6,
        isTrue,
      );
      expect(
        ChainProfileSummary.fromMap(
          profileWithCandidateIpv6('false'),
        ).candidates.single.ipv6,
        isFalse,
      );
      expect(
        ChainProfileSummary.fromMap(
          profileWithCandidateIpv6('1'),
        ).candidates.single.ipv6,
        isTrue,
      );
      expect(
        ChainProfileSummary.fromMap(
          profileWithCandidateIpv6('0'),
        ).candidates.single.ipv6,
        isFalse,
      );
    });

    test('bool and null keep their meaning; missing stays null', () {
      expect(
        ChainProfileSummary.fromMap(
          profileWithCandidateIpv6(true),
        ).candidates.single.ipv6,
        isTrue,
      );
      expect(
        ChainProfileSummary.fromMap(
          profileWithCandidateIpv6(false),
        ).candidates.single.ipv6,
        isFalse,
      );
      expect(
        ChainProfileSummary.fromMap(
          profileWithCandidateIpv6(null),
        ).candidates.single.ipv6,
        isNull,
      );
      expect(
        ChainProfileSummary.fromMap(
          profileWithCandidateIpv6(_absent),
        ).candidates.single.ipv6,
        isNull,
      );
    });

    test('full ChainProfileResult with a double ipv6 parses', () {
      final result = ChainProfileResult.fromMap({
        'profiles': [profileWithCandidateIpv6(1.0)],
      });
      expect(result.profiles.single.candidates.single.ipv6, isTrue);
    });
  });
}
