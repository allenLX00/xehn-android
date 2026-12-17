import 'package:flutter_test/flutter_test.dart';
import 'package:usque/xehn_gate_policy.dart';
import 'package:usque/xehn_isp_classifier.dart';

void main() {
  test('SoftBank ISP and AS17676 are a Japan residential candidate', () {
    expect(
      XehnIspClassifier.classify({
        'ip': '126.37.239.123',
        'company': 'SoftBank Corp.',
        'asn': 'AS17676 SOFTBANK Corp.',
      }, hostname: 'public-relay-jp'),
      XehnIpClass.residential,
    );
    expect(XehnIspClassifier.parseAsn('AS17676 SOFTBANK Corp.'), 17676);
  });
  test('XEHN public-vpn host is datacenter even with SoftBank ownership', () {
    expect(
      XehnIspClassifier.classify({
        'company': 'SoftBank Corp.',
      }, hostname: 'public-vpn-tokyo'),
      XehnIpClass.datacenter,
    );
  });
  test('XEHN hard ASN supersedes ISP heuristics', () {
    expect(
      XehnIspClassifier.classify({
        'company': 'Random network',
        'asn': 'AS16509 AMAZON-02',
      }, hostname: 'vpngate-jp'),
      XehnIpClass.datacenter,
    );
  });
  test('hosting name is datacenter; unnamed stays unknown', () {
    expect(
      XehnIspClassifier.classify({
        'company': 'Some Cloud Hosting Inc.',
      }, hostname: 'relay'),
      XehnIpClass.datacenter,
    );
    expect(
      XehnIspClassifier.classify({}, hostname: 'relay'),
      XehnIpClass.unknown,
    );
  });
  test('unknown volunteer owner stays unknown', () {
    expect(
      XehnIspClassifier.classify({
        'company': 'Independent Network Ltd',
      }, hostname: 'relay'),
      XehnIpClass.unknown,
    );
  });
  test('free anonymous API ASN string and full paid record both parse', () {
    expect(XehnIspClassifier.parseAsn('AS17676 SOFTBANK Corp.'), 17676);
    expect(
      XehnIspClassifier.parseAsn({'asn': 17676, 'org': 'SOFTBANK'}),
      17676,
    );
    expect(
      XehnIspClassifier.classify({
        'company': {'name': 'SoftBank'},
        'asn': {'asn': 17676},
      }, hostname: 'relay'),
      XehnIpClass.residential,
    );
  });
}
