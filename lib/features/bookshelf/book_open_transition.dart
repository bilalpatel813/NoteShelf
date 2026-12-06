/// Book-opening transition: shelf cover -> reader.
///
/// One place owns *how* a book is opened so every entry point (tap, double
/// tap, Enter/Space, context-menu "Open", selection-bar "Open", the semantic
/// "Open" action) behaves the same. They all reach [bookOpener] through
/// `BookshelfActions.openBook`.
///
/// Three behaviours, chosen when the book is opened:
///
///  * Reduced motion (`MediaQuery.disableAnimations`): zero-duration route,
///    no Hero, no fade. The reader simply appears.
///  * Hero: the cover lifts off the shelf, grows to a centred cover-sized
///    plate and cross-fades into the reader. Reversed on the way back.
///  * Fallback (book not on screen): the original light fade + scale.
///
/// No 3D, no new dependency, and no AnimationController is created here, so
/// there is nothing to dispose. Flights are driven by the route's own
/// animation, which Navigator owns.
library;

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/models/book.dart';
import 'book_card.dart';

/// Builds the reader widget for [book]. Called once per open, before the push,
/// so a failure surfaces to the caller exactly as it did before this module.
typedef ReaderBuilder = Widget Function(Book book);

/// Signature of `BookshelfActions.openBook`'s underlying callback.
typedef BookOpener = Future<void> Function(BuildContext context, Book book);

/// Route name for a book's reader. Stable per book; used by tests and logs.
String bookReaderRouteName(String bookId) => '/reader/$bookId';

/// Creates the opener used by the bookshelf.
///
/// The returned function pushes at most one reader at a time: while a reader
/// is being pushed or is on screen, further calls return immediately. That
/// holds for every caller, not just the shelf screen. The guard is released
/// when the route is popped, removed, or the push throws.
BookOpener bookOpener({required ReaderBuilder readerBuilder}) {
  var busy = false;
  return (context, book) async {
    if (busy) return;
    busy = true;
    try {
      final navigator = Navigator.of(context);
      final reduceMotion = MediaQuery.disableAnimationsOf(context);
      // Only use the Hero when the cover is actually on the shelf. A book that
      // was filtered out or scrolled away (opened from the selection bar, say)
      // just gets the plain fallback transition.
      final useHero = !reduceMotion && isBookCoverOnScreen(context, book.id);
      await navigator.push<void>(
        buildBookOpenRoute(
          book: book,
          reader: readerBuilder(book),
          useHero: useHero,
          reduceMotion: reduceMotion,
        ),
      );
    } finally {
      busy = false;
    }
  };
}

/// The route that shows [reader] for [book].
///
/// Exposed (rather than private) so tests can assert the chosen transition.
PageRoute<void> buildBookOpenRoute({
  required Book book,
  required Widget reader,
  required bool useHero,
  required bool reduceMotion,
}) {
  final settings = RouteSettings(name: bookReaderRouteName(book.id));

  if (reduceMotion) {
    return PageRouteBuilder<void>(
      settings: settings,
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration.zero,
      pageBuilder: (_, __, ___) => reader,
    );
  }

  if (useHero) {
    return PageRouteBuilder<void>(
      settings: settings,
      transitionDuration: const Duration(milliseconds: 420),
      reverseTransitionDuration: const Duration(milliseconds: 320),
      pageBuilder: (_, __, ___) => _BookOpeningPage(book: book, reader: reader),
      transitionsBuilder: (context, animation, _, child) {
        // The setting can change while a route is animating.
        if (MediaQuery.disableAnimationsOf(context)) return child;
        // The reader fades in during the second part of the flight, while the
        // flying cover fades out (see _coverShuttle), and the reverse on pop.
        return FadeTransition(
          opacity: animation.drive(
            CurveTween(curve: const Interval(0.35, 1.0, curve: Curves.easeOut)),
          ),
          child: child,
        );
      },
    );
  }

  return PageRouteBuilder<void>(
    settings: settings,
    transitionDuration: const Duration(milliseconds: 240),
    reverseTransitionDuration: const Duration(milliseconds: 180),
    pageBuilder: (_, __, ___) => reader,
    transitionsBuilder: (context, animation, _, child) {
      if (MediaQuery.disableAnimationsOf(context)) return child;
      // animation.drive() avoids creating a CurvedAnimation per frame (each
      // one would leave a status listener on the route's animation).
      final eased = animation.drive(CurveTween(curve: Curves.easeOut));
      return FadeTransition(
        opacity: eased,
        child: ScaleTransition(
          scale: eased.drive(Tween<double>(begin: 0.98, end: 1.0)),
          child: child,
        ),
      );
    },
  );
}

/// The reader plus the invisible landing spot for the cover's Hero.
///
/// The Hero lives here, not inside ReaderScreen, so the reader is untouched.
/// At rest the landing spot paints nothing; the visible cover is the flight
/// shuttle, which fades out as the reader fades in.
class _BookOpeningPage extends StatelessWidget {
  const _BookOpeningPage({required this.book, required this.reader});

  final Book book;
  final Widget reader;

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        reader,
        IgnorePointer(
          child: LayoutBuilder(
            builder: (context, box) {
              // A cover-shaped (2:3) plate, so the cover is never distorted.
              final height = math.min(
                box.maxHeight * 0.7,
                box.maxWidth * 0.7 * 1.5,
              );
              return Center(
                child: SizedBox(
                  width: height / 1.5,
                  height: height,
                  child: Hero(
                    tag: bookCoverHeroTag(book.id),
                    flightShuttleBuilder: _coverShuttle(book),
                    child: const SizedBox.expand(),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

/// What is drawn while the cover is in flight, in either direction.
///
/// [animation] is the route progress seen by the Hero: 0 = shelf, 1 = reader
/// (it runs 1 -> 0 on pop), so one fade curve serves both directions.
HeroFlightShuttleBuilder _coverShuttle(Book book) {
  return (flightContext, animation, direction, fromHeroContext, toHeroContext) {
    final opacity = animation.drive(
      Tween<double>(begin: 1, end: 0).chain(
        CurveTween(curve: const Interval(0.5, 0.95, curve: Curves.easeIn)),
      ),
    );
    return FadeTransition(
      key: ValueKey<String>('book-open-shuttle:${book.id}'),
      opacity: opacity,
      // Flights are drawn in the Overlay, above every Scaffold. Without a
      // Material ancestor the cover's Text would get the debug underline.
      child: Material(
        type: MaterialType.transparency,
        child: LayoutBuilder(
          builder: (context, box) => BookCoverView(
            book: book,
            width: box.maxWidth,
          ),
        ),
      ),
    );
  };
}

/// Whether [bookId]'s shelf cover is built and at least partly inside its
/// scroll viewport, searching below [context].
///
/// Flutter flies a Hero from wherever its source widget is, even if a
/// ListView built it only for its cache extent and it is off screen. That
/// would look like the cover flying in from nowhere, so those books use the
/// fallback transition instead.
bool isBookCoverOnScreen(BuildContext context, String bookId) {
  final tag = bookCoverHeroTag(bookId);
  Element? source;
  void visit(Element element) {
    if (source != null) return;
    final widget = element.widget;
    if (widget is Hero && widget.tag == tag) {
      source = element;
      return;
    }
    element.visitChildren(visit);
  }

  context.visitChildElements(visit);

  final found = source;
  if (found == null || !found.mounted) return false;
  final box = found.renderObject;
  if (box is! RenderBox || !box.attached || !box.hasSize) return false;

  final viewport = Scrollable.maybeOf(found)?.context.findRenderObject();
  if (viewport is! RenderBox) return true; // not inside a scroller
  if (!viewport.attached || !viewport.hasSize) return false;

  final rect = MatrixUtils.transformRect(
    box.getTransformTo(viewport),
    Offset.zero & box.size,
  );
  final visible = rect.intersect(Offset.zero & viewport.size);
  // Require a meaningful part of the cover, not a sliver under the toolbar.
  return visible.width > 0 && visible.height >= rect.height * 0.25;
}
