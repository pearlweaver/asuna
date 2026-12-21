import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

/// The rotating SAO tech circle, e.g. behind the companion avatar.
///
/// [rotation] drives a [RotationTransition] (one full turn per unit of the
/// animation) around the `tech_circle.svg` asset, drawn at [size] square.
class TechCircle extends StatelessWidget {
  const TechCircle({super.key, required this.rotation, this.size = 220});

  final Animation<double> rotation;
  final double size;

  @override
  Widget build(BuildContext context) {
    return RotationTransition(
      turns: rotation,
      child: SvgPicture.asset(
        'assets/icons/tech_circle.svg',
        width: size,
        height: size,
      ),
    );
  }
}
