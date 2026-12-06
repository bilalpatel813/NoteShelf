// Selected-book actions, pull-out, entrance and idle motion, gestures.
import 'package:booknotes/core/models/book.dart';
import 'package:booknotes/core/models/book_design.dart';
import 'package:booknotes/features/bookshelf/book_card.dart';
import 'package:booknotes/features/bookshelf/bookshelf_providers.dart';
import 'package:booknotes/features/bookshelf/cover_editor.dart';
import 'package:booknotes/features/bookshelf/shelf_motion.dart';
import 'package:booknotes/main.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/demo_bookshelf_actions.dart';
import 'support/in_memory_book_repository.dart';

Book _book(String id, String title) => Book(
      id: id,
      title: title,
      subject: 'Science',
      pageCount: 5,
      folderRef: 'memory://$id',
      cover: BookCoverRef(design: BookDesign.preset(BookTheme.medieval)),
    );

List<Book> _books() =>
    [_book('a', 'Alpha'), _book('b', 'Beta'), _book('c', 'Gamma')];

class _SlowDuplicateRepo extends InMemoryBookRepository {
  _SlowDuplicateRepo(super.seed);
  int calls = 0;

  @override
  Future<Book> duplicateBook(String bookId, {String? title}) async {
    calls++;
    await Future<void>.delayed(const Duration(seconds: 1));
    return super.duplicateBook(bookId, title: title);
  }
}

Future<void> _launch(WidgetTester tester, InMemoryBookRepository repo,
    {bool settle = true}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        bookRepositoryProvider.overrideWithValue(repo),
        bookshelfActionsProvider
            .overrideWith((ref) => DemoBookshelfActions(ref)),
      ],
      child: const BookNotesApp(),
    ),
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
    await tester.pump();
  }
}

Finder _card(String id) => find.byKey(ValueKey(id));
Finder _cover(String id) =>
    find.descendant(of: _card(id), matching: find.byType(BookCoverView));
Finder _panel() => find.byKey(const ValueKey('selected-book-panel'));
Finder _action(String id) => find.byKey(ValueKey('book-action:$id'));

/// Android flow: long-press -> menu -> Select.
Future<void> _select(WidgetTester tester, String id) async {
  await tester.longPress(_card(id));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Select'));
  await tester.pumpAndSettle();
}

double _opacityOf(WidgetTester tester, String id) => tester
    .widget<Opacity>(
      find
          .descendant(
            of: find.byKey(ValueKey('entrance:$id')),
            matching: find.byType(Opacity),
          )
          .first,
    )
    .opacity;

void main() {
  group('selected-book panel', () {
    testWidgets('is absent with no selection and shows every action for one',
        (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      expect(_panel(), findsNothing);

      await _select(tester, 'a');
      expect(_panel(), findsOneWidget);
      for (final id in [
        'open',
        'edit',
        'rename',
        'customize',
        'duplicate',
        'delete'
      ]) {
        expect(_action(id), findsOneWidget, reason: id);
      }
      // Demo actions have no export flow, so no Export button.
      expect(_action('export'), findsNothing);

      await tester.tap(find.byTooltip('Clear selection'));
      await tester.pumpAndSettle();
      expect(_panel(), findsNothing);
    });

    testWidgets('is hidden when several books are selected', (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      await _select(tester, 'a');
      await tester.tap(find.byTooltip('Select all'));
      await tester.pumpAndSettle();
      expect(find.text('3 selected'), findsOneWidget);
      expect(_panel(), findsNothing);
    });

    testWidgets('fits a 360 px phone without overflow', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 700);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      await _select(tester, 'a');
      expect(_panel(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Edit reaches the single reader hook', (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      await _select(tester, 'a');
      await tester.tap(_action('edit'));
      await tester.pump();
      expect(find.textContaining('would open "Alpha"'), findsOneWidget);
      await tester.pumpAndSettle();
      expect((await repo.listBooks()).first.lastOpenedAt, isNotNull);
    });

    testWidgets('Open reaches the same reader hook', (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      await _select(tester, 'b');
      await tester.tap(_action('open'));
      await tester.pump();
      expect(find.textContaining('would open "Beta"'), findsOneWidget);
    });

    testWidgets('context menu offers Edit and Duplicate', (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      await tester.longPress(_card('a'));
      await tester.pumpAndSettle();
      expect(find.text('Edit'), findsOneWidget);
      expect(find.text('Duplicate'), findsOneWidget);
      await tester.tap(find.text('Duplicate'));
      await tester.pumpAndSettle();
      expect((await repo.listBooks()).map((b) => b.title),
          contains('Copy of Alpha'));
    });

    testWidgets('Rename reuses the existing dialog', (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      await _select(tester, 'a');
      await tester.tap(_action('rename'));
      await tester.pumpAndSettle();
      await tester.enterText(
          find.widgetWithText(TextField, 'Title'), 'Renamed');
      await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
      await tester.pumpAndSettle();
      expect((await repo.listBooks()).first.title, 'Renamed');
    });

    testWidgets('Customize cover reuses the cover editor', (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      await _select(tester, 'a');
      await tester.tap(_action('customize'));
      await tester.pumpAndSettle();
      expect(find.byType(CoverEditor), findsOneWidget);
    });

    testWidgets('Delete keeps its confirmation: cancel keeps, confirm removes',
        (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      await _select(tester, 'a');
      await tester.tap(_action('delete'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await repo.listBooks(), hasLength(3));

      await tester.tap(_action('delete'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
      await tester.pumpAndSettle();
      expect((await repo.listBooks()).map((b) => b.id), ['b', 'c']);
      expect(_panel(), findsNothing);
    });
  });

  group('duplicate', () {
    testWidgets('creates a separate book, keeps the original, selects the copy',
        (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      await _select(tester, 'a');
      await tester.tap(_action('duplicate'));
      await tester.pumpAndSettle();

      final all = await repo.listBooks();
      expect(all, hasLength(4));
      final copy = all.firstWhere((b) => b.title == 'Copy of Alpha');
      expect(copy.id, isNot('a'));
      expect(copy.cover.design!.theme, BookTheme.medieval);
      expect(all.firstWhere((b) => b.id == 'a').title, 'Alpha');
      expect(find.text('1 selected'), findsOneWidget);
      expect(find.text('Created "Copy of Alpha"'), findsOneWidget);
    });

    testWidgets('ignores repeated taps while the copy is being made',
        (tester) async {
      final repo = _SlowDuplicateRepo(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      await _select(tester, 'a');
      await tester.tap(_action('duplicate'));
      await tester.pump();
      await tester.tap(_action('duplicate'), warnIfMissed: false);
      await tester.pump();
      await tester.tap(_action('duplicate'), warnIfMissed: false);
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(repo.calls, 1);
      expect(await repo.listBooks(), hasLength(4));
    });

    testWidgets('snackbar Rename action renames the copy', (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      await _select(tester, 'a');
      await tester.tap(_action('duplicate'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(SnackBarAction, 'Rename'));
      await tester.pumpAndSettle();
      await tester.enterText(
          find.widgetWithText(TextField, 'Title'), 'Alpha 2');
      await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
      await tester.pumpAndSettle();
      expect((await repo.listBooks()).map((b) => b.title), contains('Alpha 2'));
    });
  });

  group('pull-out', () {
    test('transform is identity at rest and lifts + scales at full pull', () {
      expect(BookPullOut.transformFor(0), Matrix4.identity());
      final m = BookPullOut.transformFor(1);
      expect(m.getTranslation().y, -BookPullOut.lift);
      expect(m.storage[0], closeTo(1 + BookPullOut.scaleGain, 1e-9));
    });

    testWidgets('selected cover moves forward; neighbours do not move',
        (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      final restA = tester.getRect(_cover('a'));
      final restB = tester.getRect(_cover('b'));
      final cardB = tester.getRect(_card('b'));

      await _select(tester, 'a');
      final pulled = tester.getRect(_cover('a'));
      expect(pulled.top, lessThan(restA.top));
      expect(pulled.width, greaterThan(restA.width));
      expect(tester.getRect(_cover('b')), restB);
      expect(tester.getRect(_card('b')), cardB); // no layout shift

      await tester.tap(find.byTooltip('Clear selection'));
      await tester.pumpAndSettle();
      expect(tester.getRect(_cover('a')), restA); // returns smoothly
    });

    testWidgets('moves partway mid-animation and is interruptible',
        (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      final rest = tester.getRect(_cover('a')).top;
      await tester.longPress(_card('a'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      final mid = tester.getRect(_cover('a')).top;
      expect(mid, lessThan(rest));
      // Deselect mid-flight: it eases back, no jump or exception.
      await tester.tap(find.byTooltip('Clear selection'));
      await tester.pumpAndSettle();
      expect(tester.getRect(_cover('a')).top, rest);
      expect(tester.takeException(), isNull);
    });

    testWidgets('reduced motion: instant, no animation', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      final rest = tester.getRect(_cover('a')).top;
      await tester.longPress(_card('a'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select'));
      await tester.pump();
      await tester.pump();
      expect(tester.getRect(_cover('a')).top, lessThan(rest));
    });
  });

  group('entrance', () {
    testWidgets('books fade in once, staggered', (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo, settle: false);
      await tester.pump(const Duration(milliseconds: 60));
      expect(_opacityOf(tester, 'c'), lessThan(_opacityOf(tester, 'a')));
      expect(_opacityOf(tester, 'c'), lessThan(1));
      await tester.pumpAndSettle();
      for (final id in ['a', 'b', 'c']) {
        expect(_opacityOf(tester, id), 1);
      }
    });

    testWidgets('selection and a new book do not replay the shelf entrance',
        (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      await _select(tester, 'a');
      for (final id in ['a', 'b', 'c']) {
        expect(_opacityOf(tester, id), 1, reason: 'selected: $id');
      }
      final fresh = await repo.duplicateBook('b', title: 'Delta');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      for (final id in ['a', 'b', 'c']) {
        expect(_opacityOf(tester, id), 1, reason: 'after add: $id');
      }
      expect(_opacityOf(tester, fresh.id), lessThan(1));
      await tester.pumpAndSettle();
      expect(_opacityOf(tester, fresh.id), 1);
    });

    testWidgets('reduced motion: books are visible immediately',
        (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo, settle: false);
      for (final id in ['a', 'b', 'c']) {
        expect(_opacityOf(tester, id), 1);
      }
    });
  });

  group('idle light', () {
    Widget host() => const MaterialApp(
          home: Scaffold(
            body: Stack(
              children: [
                Positioned.fill(
                  child: ShelfAmbientLight(
                    interval: Duration(seconds: 1),
                    sweep: Duration(milliseconds: 400),
                  ),
                ),
              ],
            ),
          ),
        );

    testWidgets('rests between sweeps and settles', (tester) async {
      await tester.pumpWidget(host());
      expect(tester.binding.hasScheduledFrame, isFalse);
      await tester.pump(const Duration(milliseconds: 1100));
      expect(tester.binding.hasScheduledFrame, isTrue); // sweeping
      await tester.pumpAndSettle(); // bounded: finishes
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('reduced motion: never animates', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await tester.pumpWidget(host());
      await tester.pump(const Duration(seconds: 5));
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('does not block taps beneath it', (tester) async {
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: [
                Center(
                    child: ElevatedButton(
                        onPressed: () => taps++, child: const Text('go'))),
                const Positioned.fill(child: ShelfAmbientLight()),
              ],
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      expect(taps, 1);
    });
  });

  group('desktop gestures', () {
    final windows = TargetPlatformVariant.only(TargetPlatform.windows);

    testWidgets('click selects (and shows the panel), double-click opens',
        (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);

      await tester.tap(_card('a'));
      await tester.pump(const Duration(milliseconds: 400)); // double-tap window
      await tester.pumpAndSettle();
      expect(find.text('1 selected'), findsOneWidget);
      expect(_panel(), findsOneWidget);
      expect(find.textContaining('would open'), findsNothing);

      await tester.tap(_card('b'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(_card('b'));
      await tester.pumpAndSettle();
      expect(find.textContaining('would open "Beta"'), findsOneWidget);
    }, variant: windows);

    testWidgets('right-click selects the clicked book and opens the menu',
        (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      final g = await tester.startGesture(
        tester.getCenter(_card('b')),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await g.up();
      await tester.pumpAndSettle();
      expect(find.text('1 selected'), findsOneWidget);
      expect(find.byWidgetPredicate((w) => w is PopupMenuItem), findsWidgets);
      expect(_panel(), findsOneWidget);
    }, variant: windows);
  });

  group('android gestures', () {
    testWidgets('tap opens when idle but toggles while selecting',
        (tester) async {
      final repo = InMemoryBookRepository(_books());
      addTearDown(repo.dispose);
      await _launch(tester, repo);
      await _select(tester, 'a');
      await tester.tap(_card('b'));
      await tester.pumpAndSettle();
      expect(find.text('2 selected'), findsOneWidget);
      expect(find.textContaining('would open'), findsNothing);
    });
  });
}
