/// Restrained motion for the bookshelf: pull-out on selection, staggered
/// entrance, and an occasional light sweep.
///
/// Rules every widget here follows:
///  * bounded and interruptible (no perpetual animation, so the shelf is idle
///    between sweeps and `pumpAndSettle` still settles),
///  * no layout change (only paint-time transforms, so neighbours never move),
///  * zero duration / no motion when `MediaQuery.disableAnimations` is on,
///  * controllers are owned by one State and disposed with it.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// Pulls a selected book slightly forward and up from the shelf, as if it were
/// slid out by its spine, and eases it back when it is deselected.
///
/// Driven by [TweenAnimationBuilder], which owns (and disposes) its controller
/// and retargets smoothly if the selection changes mid-animation.
class BookPullOut extends StatelessWidget {
  const BookPullOut({super.key, required this.selected, required this.child});

  final bool selected;
  final Widget child;

  /// Upward travel in logical pixels at full pull-out.
  static const double lift = 7;

  /// Extra scale at full pull-out (4.5 %): reads as "closer", not "bigger".
  static const double scaleGain = 0.045;

  static const Duration duration = Duration(milliseconds: 220);

  /// Matrix for pull-out progress [t] in 0..1. Applied about the bottom
  /// centre so the book appears to come forward off the plank.
  static Matrix4 transformFor(double t) {
    final s = 1 + scaleGain * t;
    return Matrix4.translationValues(0, -lift * t, 0)
      ..multiply(Matrix4.diagonal3Values(s, s, 1));
  }

  @override
  Widget build(BuildContext context) {
    final reduce = MediaQuery.disableAnimationsOf(context);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: selected ? 1 : 0),
      duration: reduce ? Duration.zero : duration,
      curve: Curves.easeOutCubic,
      child: child,
      builder: (context, t, child) => Transform(
        alignment: Alignment.bottomCenter,
        transform: transformFor(t),
        // The shadow deepens with the pull-out: the book is further from the
        // plank. At t == 0 it is fully transparent.
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(5),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.38 * t),
                blurRadius: 18 * t,
                offset: Offset(6 * t, 10 * t),
              ),
            ],
          ),
          child: child,
        ),
      ),
    );
  }
}

/// Fades and lifts a book into place the first time it appears.
///
/// [play] is read once, when the State is created. Later rebuilds (selection,
/// returning from the reader, sorting) never replay it, and a State created
/// again for a book that already entered gets `play: false` from the caller.
class BookEntrance extends StatefulWidget {
  const BookEntrance({
    super.key,
    required this.play,
    required this.child,
    this.delay = Duration.zero,
    this.onStarted,
  });

  final bool play;
  final Widget child;

  /// Stagger offset before this book starts moving.
  final Duration delay;

  /// Called once, as the entrance begins (or is skipped), so the owner can
  /// remember that this book has entered.
  final VoidCallback? onStarted;

  static const Duration run = Duration(milliseconds: 320);

  @override
  State<BookEntrance> createState() => _BookEntranceState();
}

class _BookEntranceState extends State<BookEntrance>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(vsync: this);
  late Animation<double> _progress = const AlwaysStoppedAnimation<double>(1);
  bool _initialised = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialised) return;
    _initialised = true;
    widget.onStarted?.call();
    final animate = widget.play && !MediaQuery.disableAnimationsOf(context);
    if (!animate) return; // already at rest (progress == 1)
    final total = widget.delay + BookEntrance.run;
    _controller.duration = total;
    _progress = _controller.drive(
      CurveTween(
        curve: Interval(
          widget.delay.inMilliseconds / total.inMilliseconds,
          1,
          curve: Curves.easeOutCubic,
        ),
      ),
    );
    _controller.forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _progress,
        child: widget.child,
        builder: (context, child) {
          final t = _progress.value;
          return Opacity(
            opacity: t,
            child: Transform.translate(
                offset: Offset(0, 14 * (1 - t)), child: child),
          );
        },
      );
}

/// A soft band of light that drifts across the shelves now and then.
///
/// One controller for the whole shelf (never one per book). It rests at 0
/// between sweeps, so nothing repaints while idle; a one-shot [Timer] starts
/// the next sweep. Off entirely under reduced motion. Paints inside its own
/// [RepaintBoundary] and ignores pointers, so it cannot affect selection,
/// gestures or the opening transition. Covered routes mute its ticker
/// ([TickerMode]), so it does not animate behind the reader.
class ShelfAmbientLight extends StatefulWidget {
  const ShelfAmbientLight({
    super.key,
    this.interval = const Duration(seconds: 14),
    this.sweep = const Duration(milliseconds: 4200),
  });

  final Duration interval;
  final Duration sweep;

  @override
  State<ShelfAmbientLight> createState() => _ShelfAmbientLightState();
}

class _ShelfAmbientLightState extends State<ShelfAmbientLight>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller =
      AnimationController(vsync: this, duration: widget.sweep);
  Timer? _timer;
  bool _reduce = false;
  bool _initialised = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduce = MediaQuery.disableAnimationsOf(context);
    if (_initialised && reduce == _reduce) return;
    _initialised = true;
    _reduce = reduce;
    _timer?.cancel();
    if (reduce) {
      _controller.stop();
      _controller.value = 0;
    } else {
      _schedule();
    }
  }

  void _schedule() {
    _timer?.cancel();
    if (_reduce) return;
    _timer = Timer(widget.interval, _play);
  }

  void _play() {
    if (!mounted || _reduce) return;
    _controller.forward(from: 0).whenComplete(() {
      if (!mounted) return;
      // No reset needed; the next sweep starts with forward(from: 0).
      _schedule();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final peak = dark ? 0.05 : 0.08;
    return IgnorePointer(
      child: RepaintBoundary(
        child: AnimatedBuilder(
          animation: _controller,
          builder: (context, _) {
            final t = _controller.value;
            if (t <= 0 || t >= 1) return const SizedBox.expand();
            final glow = math.sin(math.pi * t);
            return DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment(-1.8 + 3.6 * t, -1),
                  end: Alignment(-0.6 + 3.6 * t, 1),
                  colors: [
                    Colors.transparent,
                    const Color(0xFFFFE2A8).withValues(alpha: peak * glow),
                    Colors.transparent,
                  ],
                ),
              ),
              child: const SizedBox.expand(),
            );
          },
        ),
      ),
    );
  }
}
