// Task 2: book-opening transition, navigation safety and reduced motion.
//
// These tests drive the real BookshelfScreen, the real `bookOpener` and the
// real ReaderScreen (with the in-memory FakeStorage from the reader tests).
// Only storage is faked.
import 'package:booknotes/core/contracts/contracts.dart';
import 'package:booknotes/core/models/book.dart';
import 'package:booknotes/core/theme/app_theme.dart';
import 'package:booknotes/features/bookshelf/book_card.dart';
import 'package:booknotes/features/bookshelf/book_open_transition.dart';
import 'package:booknotes/features/bookshelf/bookshelf_providers.dart';
import 'package:booknotes/features/bookshelf/bookshelf_screen.dart';
import 'package:booknotes/features/reader/reader_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reader/reader_test.dart' show FakeStorage;
import 'support/in_memory_book_repository.dart';

Book _book(String id, String title, {int pages = 10}) => Book(
      id: id,
      title: title,
      subject: 'Science',
      pageCount: pages,
      folderRef: 'memory://$id',
    );

List<Book> _books() => [_book('a', 'Alpha'), _book('b', 'Beta')];

/// Records every reader route that is pushed.
class _Observer extends NavigatorObserver {
  final pushed = <String>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    final name = route.settings.name;
    if (name != null && name.startsWith('/reader/')) pushed.add(name);
  }
}

/// Bookshelf actions whose openBook is the production opener.
class _Actions implements BookshelfActions {
  _Actions(this._open);
  final BookOpener _open;

  @override
  Future<void> newBook(BuildContext context) async {}
  @override
  Future<void> importFolder(BuildContext context) async {}
  @override
  Future<void> openBook(BuildContext context, Book book) =>
      _open(context, book);
}

class _Harness {
  _Harness(this.repo, this.observer, this.opener);
  final InMemoryBookRepository repo;
  final _Observer observer;
  final BookOpener opener;
}

Future<_Harness> _launch(WidgetTester tester, List<Book> books) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1400, 900);
  addTearDown(tester.view.reset);

  final repo = InMemoryBookRepository(books);
  addTearDown(repo.dispose);
  final observer = _Observer();
  final opener = bookOpener(
    readerBuilder: (book) => ReaderScreen(
      book: book,
      storage: FakeStorage(3),
      autosaveDelay: const Duration(hours: 1),
    ),
  );

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        bookRepositoryProvider.overrideWithValue(repo),
        bookshelfActionsProvider.overrideWith((ref) => _Actions(opener)),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        navigatorObservers: [observer],
        home: const BookshelfScreen(),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return _Harness(repo, observer, opener);
}

Finder _card(String id) => find.byKey(ValueKey(id));
Finder _shuttle(String id) => find.byKey(ValueKey('book-open-shuttle:$id'));

String _openedBookId(WidgetTester tester) =>
    tester.widget<ReaderScreen>(find.byType(ReaderScreen)).book.id;

Future<void> _closeReader(WidgetTester tester) async {
  await tester.tap(find.byType(BackButton));
  await tester.pumpAndSettle();
}

void main() {
  group('transition identifiers', () {
    test('hero tag depends only on the book id', () {
      expect(bookCoverHeroTag('a'), bookCoverHeroTag('a'));
      expect(bookCoverHeroTag('a'), isNot(bookCoverHeroTag('b')));
      expect(bookReaderRouteName('a'), '/reader/a');
    });

    testWidgets('each card has one hero, tagged by id, stable across a re-sort',
        (tester) async {
      await _launch(tester, _books());

      Object tagOf(String id) => tester
          .widget<Hero>(
            find.descendant(of: _card(id), matching: find.byType(Hero)),
          )
          .tag;

      expect(tagOf('a'), bookCoverHeroTag('a'));
      expect(tagOf('b'), bookCoverHeroTag('b'));

      await tester.tap(find.byTooltip('Sort books'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Title'));
      await tester.pumpAndSettle();

      expect(tagOf('a'), bookCoverHeroTag('a'));
      expect(tagOf('b'), bookCoverHeroTag('b'));
      expect(tester.takeException(), isNull);
    });
  });

  group('opening paths', () {
    testWidgets('tap opens the tapped book, then Back returns to the shelf', (
      tester,
    ) async {
      final h = await _launch(tester, _books());
      await tester.tap(_card('b'));
      await tester.pumpAndSettle();

      expect(h.observer.pushed, ['/reader/b']);
      expect(find.byType(ReaderScreen), findsOneWidget);
      expect(_openedBookId(tester), 'b');

      await _closeReader(tester);
      expect(find.byType(ReaderScreen), findsNothing);
      expect(_card('a'), findsOneWidget);
      expect(_card('b'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('context-menu Open opens the right book', (tester) async {
      final h = await _launch(tester, _books());
      await tester.longPress(_card('a'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(h.observer.pushed, ['/reader/a']);
      expect(_openedBookId(tester), 'a');
    });

    testWidgets('Enter on a focused card opens it', (tester) async {
      final h = await _launch(tester, _books());
      // The card's GestureDetector sits below FocusableActionDetector's own
      // Focus node, so Focus.of() resolves to the card's node.
      final inside = tester.element(
        find
            .descendant(of: _card('b'), matching: find.byType(GestureDetector))
            .first,
      );
      Focus.of(inside).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(h.observer.pushed, ['/reader/b']);
      expect(_openedBookId(tester), 'b');
    });

    testWidgets('desktop double-click opens the book; single click selects', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        final h = await _launch(tester, _books());
        await tester.tap(_card('a'));
        await tester.pump(const Duration(milliseconds: 400));
        expect(h.observer.pushed, isEmpty);

        await tester.tap(_card('b'));
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(_card('b'));
        await tester.pumpAndSettle();

        expect(h.observer.pushed, ['/reader/b']);
        expect(_openedBookId(tester), 'b');
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('hero flight', () {
    testWidgets('the cover flies while opening and lands cleanly', (
      tester,
    ) async {
      await _launch(tester, _books());
      expect(_shuttle('a'), findsNothing);

      await tester.tap(_card('a'));
      await tester.pump(); // push; flight starts after this frame
      await tester.pump(const Duration(milliseconds: 150));
      expect(_shuttle('a'), findsOneWidget);
      expect(_shuttle('b'), findsNothing);

      await tester.pumpAndSettle();
      expect(_shuttle('a'), findsNothing);
      expect(find.byType(ReaderScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a book that is not on the shelf opens without a hero', (
      tester,
    ) async {
      // Select a book, then filter it off the shelf; the selection bar can
      // still open it.
      final h = await _launch(tester, _books());
      await tester.longPress(_card('a'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'no such book');
      await tester.pumpAndSettle();
      expect(_card('a'), findsNothing);

      await tester.tap(find.byTooltip('Open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(_shuttle('a'), findsNothing);
      await tester.pumpAndSettle();

      expect(h.observer.pushed, ['/reader/a']);
      expect(_openedBookId(tester), 'a');
      expect(find.byType(Hero), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('on-screen check follows scrolling in a long library', (
      tester,
    ) async {
      final many = List.generate(
        100,
        (i) => _book('book-${i.toString().padLeft(3, '0')}', 'Book $i'),
      );
      await _launch(tester, many);
      final ctx = tester.element(find.byType(BookshelfScreen));

      expect(isBookCoverOnScreen(ctx, 'book-000'), isTrue);
      expect(isBookCoverOnScreen(ctx, 'book-099'), isFalse); // not built

      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('book-099')),
        500,
        scrollable: find.descendant(
          of: find.byType(ListView),
          matching: find.byType(Scrollable),
        ),
        maxScrolls: 100,
      );
      await tester.ensureVisible(find.byKey(const ValueKey('book-099')));
      await tester.pump();
      expect(isBookCoverOnScreen(ctx, 'book-099'), isTrue);
      expect(isBookCoverOnScreen(ctx, 'book-000'), isFalse); // scrolled away
      expect(isBookCoverOnScreen(ctx, 'missing'), isFalse);
    });
  });

  group('duplicate navigation', () {
    testWidgets('a rapid double tap pushes one reader', (tester) async {
      final h = await _launch(tester, _books());
      await tester.tap(_card('a'));
      await tester.tap(_card('a'), warnIfMissed: false);
      await tester.pumpAndSettle();

      expect(h.observer.pushed, ['/reader/a']);
      expect(find.byType(ReaderScreen), findsOneWidget);
    });

    testWidgets('the opener itself ignores calls while a reader is open', (
      tester,
    ) async {
      final h = await _launch(tester, _books());
      final ctx = tester.element(find.byType(BookshelfScreen));
      final books = _books();

      final first = h.opener(ctx, books[0]);
      await h.opener(ctx, books[0]); // same book, same frame
      await h.opener(ctx, books[1]); // a different book is ignored too
      await tester.pumpAndSettle();
      await h.opener(ctx, books[1]); // reader is on screen now

      expect(h.observer.pushed, ['/reader/a']);
      expect(find.byType(ReaderScreen), findsOneWidget);

      await _closeReader(tester);
      await first; // completes when the route is popped

      // The guard is released: opening works again. Not awaited, because it
      // completes only when this second reader is popped.
      final second = h.opener(ctx, books[1]);
      await tester.pumpAndSettle();
      expect(h.observer.pushed, ['/reader/a', '/reader/b']);
      expect(_openedBookId(tester), 'b');

      await _closeReader(tester);
      await second;
    });

    testWidgets('closing mid-transition is safe and re-opening works', (
      tester,
    ) async {
      final h = await _launch(tester, _books());
      await tester.tap(_card('a'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100)); // mid-flight

      tester.state<NavigatorState>(find.byType(Navigator).first).pop();
      await tester.pumpAndSettle();

      expect(find.byType(ReaderScreen), findsNothing);
      expect(_card('a'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(_card('a'));
      await tester.pumpAndSettle();
      expect(h.observer.pushed, ['/reader/a', '/reader/a']);
      expect(find.byType(ReaderScreen), findsOneWidget);
    });
  });

  group('reduced motion', () {
    Book book() => _book('a', 'Alpha');

    test('route durations: zero when reduced, animated otherwise', () {
      PageRoute<void> route({required bool hero, required bool reduce}) =>
          buildBookOpenRoute(
            book: book(),
            reader: const SizedBox(),
            useHero: hero,
            reduceMotion: reduce,
          );

      for (final hero in [true, false]) {
        final r = route(hero: hero, reduce: true);
        expect(r.transitionDuration, Duration.zero);
        expect(r.reverseTransitionDuration, Duration.zero);
      }
      expect(
        route(hero: true, reduce: false).transitionDuration,
        greaterThan(Duration.zero),
      );
      expect(
        route(hero: false, reduce: false).transitionDuration,
        greaterThan(Duration.zero),
      );
      expect(route(hero: true, reduce: true).settings.name, '/reader/a');
    });

    testWidgets('opens with no hero flight and still reaches the reader', (
      tester,
    ) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue);

      final h = await _launch(tester, _books());
      await tester.tap(_card('a'));
      await tester.pump();
      expect(find.byType(ReaderScreen), findsOneWidget); // immediate
      await tester.pump(const Duration(milliseconds: 100));
      expect(_shuttle('a'), findsNothing);
      await tester.pumpAndSettle();

      expect(h.observer.pushed, ['/reader/a']);
      expect(find.byType(Hero), findsNothing);

      await _closeReader(tester);
      expect(find.byType(ReaderScreen), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('shelf stays usable', () {
    testWidgets('search and re-open still work after returning', (
      tester,
    ) async {
      final h = await _launch(tester, _books());
      await tester.tap(_card('a'));
      await tester.pumpAndSettle();
      await _closeReader(tester);

      await tester.enterText(find.byType(TextField), 'beta');
      await tester.pumpAndSettle();
      expect(_card('a'), findsNothing);
      expect(_card('b'), findsOneWidget);

      await tester.tap(_card('b'));
      await tester.pumpAndSettle();
      expect(h.observer.pushed, ['/reader/a', '/reader/b']);
      expect(_openedBookId(tester), 'b');
    });
  });
}
