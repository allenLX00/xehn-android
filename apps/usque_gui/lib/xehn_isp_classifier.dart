/// XEHN's VPN Gate access-ISP classifier, adapted from vpngate.go.
///
/// This is an eligibility / ranking heuristic, not a residential-IP certificate.
/// Free ipapi.is responses offer company and ASN names but generally omit
/// premium hosting flags. Hard hosting ASNs, naming evidence and a known
/// public-vpn hostname are checked before consumer ISP brands.
library;

import 'xehn_gate_policy.dart';

class XehnIspClassifier {
  const XehnIspClassifier._();

  static const hardDatacenterAsns = <int>{
    16509,
    14618,
    15169,
    396982,
    8075,
    13335,
    14061,
    20473,
    63949,
    16276,
    24940,
    51167,
    9009,
    36352,
    53667,
    29802,
    40676,
    46844,
    62240,
  };

  // Source: original XEHN vpngate.go. Kept intentionally specific: generic
  // words like 'telecom', 'internet', 'broadband' are not reliable proof.
  static const accessIsps = <String>[
    'korea telecom',
    'kt corporation',
    'sk broadband',
    'skb-as-kr',
    'lg u+',
    'lgu+',
    'lg uplus',
    'softbank',
    'kddi',
    'comcast',
    'charter',
    'spectrum',
    'frontier',
    'fidium',
    'consolidated communications',
    'so-net',
    'sony network communications',
    'jcom',
    'j:com',
    'chubu telecommunications',
    'commufa',
    'ctcx',
    'asahi net',
    'asahi-net',
    'ocn',
    'ntt-me',
    'wakwak',
    'xephion',
    'rostelecom',
    'er-telecom',
    'wave broadband',
    'cable & wireless panama',
    'lg powercomm',
    'powervis',
    'lg hellovision',
    'hellovision',
    'cjckn',
    'cmb kwangju',
    'biglobe',
    'plala',
    'nifty',
    '@nifty',
    'orange',
    'etisalat',
    'arteria',
    'hawaiian telcom',
    'tt dotcom',
    'ttnet',
  ];
  static const datacenterTerms = <String>[
    'hosting',
    'cloud',
    'server',
    'datacenter',
    'data center',
    'data-centre',
    'colocation',
    ' vps',
    'vps ',
    'dedicated',
    ' idc',
    'amazon',
    'google llc',
    'microsoft',
    'oracle',
    'digitalocean',
    'linode',
    'vultr',
    'hetzner',
    'ovh',
    'contabo',
    'alibaba',
    'tencent',
    'cloudflare',
    'choopa',
    'leaseweb',
    'm247',
    'psychz',
    'quadranet',
    'colocrossing',
  ];

  static int? parseAsn(Object? asn) {
    if (asn is int && asn > 0) return asn;
    if (asn is Map<Object?, Object?>) {
      return parseAsn(asn['asn'] ?? asn['number']);
    }
    if (asn is String) {
      final match = RegExp(
        r'\bAS(\d+)\b',
        caseSensitive: false,
      ).firstMatch(asn.trim());
      return match == null ? null : int.tryParse(match.group(1)!);
    }
    return null;
  }

  static String textOf(Object? value) {
    if (value is String) return value;
    if (value is Map<Object?, Object?>) {
      return [
        value['name'],
        value['org'],
        value['type'],
      ].whereType<String>().where((s) => s.isNotEmpty).join(' ');
    }
    return '';
  }

  static String ownership(Map<dynamic, dynamic> record) {
    final company = textOf(record['company']);
    final asn = textOf(record['asn']);
    if (company.isEmpty) return asn;
    return asn.isEmpty ? company : '$company · $asn';
  }

  /// Mirrors XEHN's ordering and hard DC blacklist. A positive consumer brand
  /// becomes a residential *candidate*, not proof about the subscriber line.
  /// An unrecognised owner remains UNKNOWN; absence of hosting evidence
  /// is not evidence that an address belongs to a home subscriber.
  static XehnIpClass classify(
    Map<dynamic, dynamic> record, {
    required String hostname,
  }) {
    if (hostname.toLowerCase().startsWith('public-vpn')) {
      return XehnIpClass.datacenter;
    }
    if (record['is_bogon'] == true) return XehnIpClass.unknown;
    final company = textOf(record['company']);
    final asn = textOf(record['asn']);
    final brand = '$company $asn'.toLowerCase();
    final number = parseAsn(record['asn']);
    if (number != null && hardDatacenterAsns.contains(number)) {
      return XehnIpClass.datacenter;
    }
    if (record['is_datacenter'] == true || record['hosting'] == true) {
      return XehnIpClass.datacenter;
    }
    final knownAccess = accessIsps.any(brand.contains);
    final namedHosting = datacenterTerms.any(brand.contains);
    if (namedHosting && !knownAccess) return XehnIpClass.datacenter;
    if (knownAccess || record['is_mobile'] == true) {
      return XehnIpClass.residential;
    }
    return XehnIpClass.unknown;
  }

  /// Used only by legacy tests and UI labels (never by the full IP classifier).
  static XehnIpClass classifyName(String name) =>
      classify({'company': name}, hostname: '');
}
