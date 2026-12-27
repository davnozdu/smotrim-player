import 'package:flutter/material.dart';

String filmTime(Duration d) {
  String two(int v) => v.toString().padLeft(2, '0');
  final tail = '${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}';
  return d.inHours > 0 ? '${d.inHours}:$tail' : tail;
}

/// Where the film is, with everything needed to go elsewhere: the remote moves
/// [target] while the bar is [focused], a finger drags it.
class FilmBar extends StatelessWidget {
  final Duration position;
  final Duration duration;

  /// Loaded up to here.
  final Duration buffered;

  /// Where the film will go; null while it is not being wound.
  final Duration? target;
  final bool focused;
  final ValueChanged<Duration> onDrag;
  final VoidCallback onDrop;

  const FilmBar({
    super.key,
    required this.position,
    required this.duration,
    required this.buffered,
    required this.target,
    required this.focused,
    required this.onDrag,
    required this.onDrop,
  });

  static const trackKey = ValueKey('film-track');
  static const _time = TextStyle(
    color: Colors.white,
    fontSize: 13,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  double _part(Duration d) => duration <= Duration.zero
      ? 0
      : (d.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);

  @override
  Widget build(BuildContext context) {
    final shown = target ?? position;
    return Row(
      children: [
        Text(filmTime(shown), style: _time),
        const SizedBox(width: 12),
        Expanded(
          child: LayoutBuilder(
            builder: (_, box) => _track(box.maxWidth, _part(shown)),
          ),
        ),
        const SizedBox(width: 12),
        Text(filmTime(duration), style: _time),
      ],
    );
  }

  Widget _track(double width, double at) {
    void drag(Offset p) =>
        onDrag(duration * (p.dx / width).clamp(0.0, 1.0));
    final active = focused || target != null;
    final height = active ? 8.0 : 5.0;
    Widget strip(double part, Color color) => Align(
      alignment: Alignment.centerLeft,
      child: Container(
        width: width * part,
        height: height,
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(height / 2),
        ),
      ),
    );
    return GestureDetector(
      key: trackKey,
      behavior: HitTestBehavior.opaque,
      onTapUp: (d) {
        drag(d.localPosition);
        onDrop();
      },
      onHorizontalDragStart: (d) => drag(d.localPosition),
      onHorizontalDragUpdate: (d) => drag(d.localPosition),
      onHorizontalDragEnd: (_) => onDrop(),
      child: SizedBox(
        height: 36,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            strip(1, Colors.white24),
            strip(_part(buffered), Colors.white38),
            strip(at, Colors.blue),
            if (active)
              Positioned(
                left: width * at - 9,
                top: 9,
                child: Container(
                  width: 18,
                  height: 18,
                  decoration: BoxDecoration(
                    color: Colors.white,
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.blue, width: 3),
                  ),
                ),
              ),
            if (target != null) _bubble(width, at),
          ],
        ),
      ),
    );
  }

  // The time the film will jump to, and how far that is.
  Widget _bubble(double width, double at) {
    const size = 128.0;
    final by = target! - position;
    final far = '${by.isNegative ? '−' : '+'}${filmTime(by.abs())}';
    return Positioned(
      left: (width * at - size / 2).clamp(0.0, (width - size).clamp(0, width)),
      bottom: 36,
      width: size,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 5),
        decoration: BoxDecoration(
          color: Colors.black87,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              filmTime(target!),
              style: _time.copyWith(fontSize: 20, fontWeight: FontWeight.bold),
            ),
            Text(far, style: _time.copyWith(color: Colors.white70)),
          ],
        ),
      ),
    );
  }
}
