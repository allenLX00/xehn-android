import 'package:flutter/material.dart';

/// VORA flagship coral-orange squircle with pure white geometric V mark.
/// Class name retained for source compatibility across all callers.
class XehnMark extends StatelessWidget {
  const XehnMark({required this.size, super.key});
  final double size;

  @override
  Widget build(BuildContext context) => Semantics(
    label: 'VORA',
    child: SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _VoraMarkPainter()),
    ),
  );
}

class _VoraMarkPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(rect, Radius.circular(w * 0.225));
    final bgPaint = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFFFF4D3D), Color(0xFFFF7A00)],
      ).createShader(rect);
    canvas.drawRRect(rrect, bgPaint);

    final vPath = Path()
      ..moveTo(w * 0.23, h * 0.26)
      ..lineTo(w * 0.39, h * 0.26)
      ..lineTo(w * 0.50, h * 0.58)
      ..lineTo(w * 0.61, h * 0.26)
      ..lineTo(w * 0.77, h * 0.26)
      ..lineTo(w * 0.56, h * 0.78)
      ..lineTo(w * 0.44, h * 0.78)
      ..close();
    canvas.drawPath(vPath, Paint()..color = const Color(0xFFFFFFFF));
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
