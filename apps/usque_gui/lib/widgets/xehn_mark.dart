import 'package:flutter/material.dart';

/// Lightweight vector-like mark; intentionally contains no copied image asset.
class XehnMark extends StatelessWidget {
  const XehnMark({required this.size, super.key});
  final double size;

  @override
  Widget build(BuildContext context) => Semantics(
    label: 'XEHN',
    child: ShaderMask(
      blendMode: BlendMode.srcIn,
      shaderCallback: (bounds) => const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFF42D4FF), Color(0xFF3478F6)],
      ).createShader(bounds),
      child: SizedBox(
        width: size,
        height: size,
        child: FittedBox(
          fit: BoxFit.contain,
          child: const Text(
            'XH',
            style: TextStyle(fontWeight: FontWeight.w900, letterSpacing: -3),
          ),
        ),
      ),
    ),
  );
}
