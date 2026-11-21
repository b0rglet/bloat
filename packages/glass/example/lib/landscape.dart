import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';

/// Offline artwork keeps the material study self-contained and deterministic.
class Landscape extends StatelessWidget {
  const Landscape({super.key, this.night = false});
  final bool night;
  @override
  Widget build(BuildContext context) =>
      CustomPaint(painter: _LandscapePainter(night));
}

class _LandscapePainter extends CustomPainter {
  const _LandscapePainter(this.night);
  final bool night;
  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: night
              ? const [Color(0xff363f77), Color(0xff89779a), Color(0xffcf9b9c)]
              : const [Color(0xffeed3b4), Color(0xfff2b69c), Color(0xffdd9f95)],
          stops: const [0, .54, 1],
        ).createShader(rect),
    );
    final sun = Offset(size.width * .74, size.height * .25);
    canvas.drawCircle(
      sun,
      size.width * .24,
      Paint()
        ..shader = RadialGradient(
          colors: [
            const Color(0xffffe5ba).withValues(alpha: night ? .18 : .45),
            const Color(0x00ffe5ba),
          ],
        ).createShader(Rect.fromCircle(center: sun, radius: size.width * .24)),
    );
    canvas.drawCircle(
      sun,
      size.width * .085,
      Paint()
        ..color = night ? const Color(0xffebd8c4) : const Color(0xffffe4b5),
    );
    _ridge(canvas, size, const [
      Offset(-.1, .64),
      Offset(.15, .36),
      Offset(.38, .54),
      Offset(.62, .30),
      Offset(1.12, .73),
    ], night ? const Color(0xff697b91) : const Color(0xffa7a999));
    _ridge(canvas, size, const [
      Offset(-.1, .67),
      Offset(.15, .52),
      Offset(.37, .69),
      Offset(.63, .44),
      Offset(1.12, .76),
    ], night ? const Color(0xff354f64) : const Color(0xff618a84));
    _ridge(canvas, size, const [
      Offset(-.1, .92),
      Offset(.18, .64),
      Offset(.46, .78),
      Offset(.8, .61),
      Offset(1.12, .80),
    ], night ? const Color(0xff203c50) : const Color(0xff376d6c));
    final water = Path()
      ..moveTo(0, size.height * .76)
      ..cubicTo(
        size.width * .2,
        size.height * .76,
        size.width * .38,
        size.height * .83,
        size.width * .63,
        size.height * .82,
      )
      ..cubicTo(
        size.width * .84,
        size.height * .8,
        size.width * .94,
        size.height * .71,
        size.width,
        size.height * .75,
      )
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(
      water,
      Paint()
        ..shader =
            LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: night
                  ? const [Color(0xff5f8795), Color(0xff1e3c53)]
                  : const [Color(0xff9ab8ac), Color(0xff457e7c)],
            ).createShader(
              Rect.fromLTWH(
                0,
                size.height * .73,
                size.width,
                size.height * .27,
              ),
            ),
    );
    for (var i = 0; i < 28; i++) {
      final y = size.height * (.83 + i * .006);
      final x = size.width * (.08 + (i * .137) % .7);
      canvas.drawLine(
        Offset(x, y),
        Offset(x + size.width * (.07 + (i % 3) * .02), y),
        Paint()
          ..color = const Color(0xffffe8cd)
              .withValues(alpha: .07 + (i % 4) * .02)
          ..strokeWidth = 1,
      );
    }
    final foreground = Path()
      ..moveTo(0, size.height * .72)
      ..cubicTo(
        size.width * .1,
        size.height * .66,
        size.width * .2,
        size.height * .9,
        size.width * .35,
        size.height,
      )
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(
      foreground,
      Paint()
        ..color = night ? const Color(0xff132e40) : const Color(0xff285554),
    );
    for (var i = 0; i < 13; i++) {
      final x = size.width * (i * .017 - .02);
      final y = size.height * (.78 + math.sin(i * .8) * .025);
      final height = size.height * (.11 + (i % 4) * .025);
      final tree = Path()
        ..moveTo(x, y - height)
        ..lineTo(x - height * .20, y)
        ..lineTo(x + height * .20, y)
        ..close();
      canvas.drawPath(
        tree,
        Paint()
          ..color = night ? const Color(0xff132e40) : const Color(0xff285554),
      );
    }
    canvas.drawRect(
      rect,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0x00071623), Color(0x00071623), Color(0x59071623)],
          stops: [0, .5, 1],
        ).createShader(rect),
    );
  }

  void _ridge(Canvas canvas, Size size, List<Offset> points, Color color) {
    final path = Path()
      ..moveTo(points.first.dx * size.width, points.first.dy * size.height);
    for (final point in points.skip(1)) {
      path.lineTo(point.dx * size.width, point.dy * size.height);
    }
    path
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(path, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_LandscapePainter old) => night != old.night;
}
