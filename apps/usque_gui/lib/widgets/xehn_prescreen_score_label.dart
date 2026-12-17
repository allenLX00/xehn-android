/// M6-R7: one node's pre-screen score in the VPN Gate server list.
///
/// Renders the label from [XehnFfraudPrescreen.nodeLabel] — e.g.
/// "FFraud 5", "FFraud 5 · IPure clean", or "未测" for an unmeasured node
/// in the shortlist after a pre-screen that ran — or nothing at all when
/// there is nothing honest to show. The widget never invents a score:
/// a null [ffraudScore] is unmeasured, and an expired cache entry never
/// reaches this widget (the editor only passes fresh cached entries).
library;

import 'package:flutter/material.dart';

import '../xehn_ffraud_prescreen.dart';

class XehnPrescreenScoreLabel extends StatelessWidget {
  const XehnPrescreenScoreLabel({
    super.key,
    required this.ffraudScore,
    required this.ipureLevel,
    required this.shortlistShowing,
    required this.prescreenRan,
  });

  /// Fresh (<= 7 day) cached FFraud fraud_score for this node IP, or
  /// null when the node was never measured.
  final int? ffraudScore;

  /// Fresh cached IPure report level for this node IP, or null when no
  /// cached report exists.
  final IpureLevel? ipureLevel;

  /// True when the shortlist (一键优选 result) is showing, as opposed to
  /// the full candidate directory.
  final bool shortlistShowing;

  /// True when the pre-screen ran for this shortlist.
  final bool prescreenRan;

  @override
  Widget build(BuildContext context) {
    final label = XehnFfraudPrescreen.nodeLabel(
      ffraudScore: ffraudScore,
      ipureLevel: ipureLevel,
      shortlistShowing: shortlistShowing,
      prescreenRan: prescreenRan,
    );
    if (label == null) return const SizedBox.shrink();
    return Text(label);
  }
}
