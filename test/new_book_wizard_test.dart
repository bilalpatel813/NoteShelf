// New-book wizard: navigation, validation, theme/cover choices, preview modes,
// state retention, success, failure and duplicate-submission protection.
import 'dart:async';

import 'package:booknotes/core/contracts/contracts.dart';
import 'package:booknotes/core/models/book.dart';
import 'package:booknotes/core/models/book_design.dart';
import 'package:booknotes/core/theme/app_theme.dart';
import 'package:booknotes/data/storage/storage_backend.dart';
import 'package:booknotes/data/storage/t2_actions.dart';
import 'package:booknotes/features/bookshelf/book_card.dart';
import 'package:booknotes/features/bookshelf/new_book_wizard.dart';
import 'package:booknotes/features/reader/reader_page_surface.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

Book _bookFrom(NewBookRequest r) => Book(
      id: 'created-${r.title}',
      title: r.title,
      subject: r.subject,
      folderRef: 'memory://x',
      cover: BookCoverRef(colorValue: r.coverColorValue, design: r.design),
      pageCount: 1,
    );

class _Harness {
  final requests = <NewBookRequest>[];
  bool resultSeen = false;
  Book? result;

  Future<Book> create(NewBookRequest r) async {
    requests.add(r);
    return _bookFrom(r);
  }
}

Future<_Harness> _open(
  WidgetTester tester, {
  CreateBook? onCreate,
  _Harness? harness,
}) async {
  final h = harness ?? _Harness();
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light(),
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () async {
                h.result = await showNewBookWizard(
                  context,
                  onCreate: onCreate ?? h.create,
                  subjectSuggestions: const ['Science', 'Art'],
                  describeError: describeStorageError,
                );
                h.resultSeen = true;
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return h;
}

Finder _k(String key) => find.byKey(ValueKey(key));

Future<void> _tapKey(WidgetTester tester, String key,
    {bool settle = true}) async {
  final f = _k(key);
  await tester.ensureVisible(f);
  await tester.pump();
  await tester.tap(f);
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
}

Future<void> _enterTitle(WidgetTester tester, String text) async {
  await tester.enterText(_k('wizard-title'), text);
  await tester.pump();
}

Future<void> _next(WidgetTester tester) => _tapKey(tester, 'wizard-next');

Future<void> _toPreview(WidgetTester tester, {String title = 'Atlas'}) async {
  await _enterTitle(tester, title);
  await _next(tester); // theme
  await _next(tester); // cover
  await _next(tester); // preview
}

void main() {
  testWidgets('walks through the four steps and back', (tester) async {
    await _open(tester);
    expect(find.text('Step 1 of 4 · Details'), findsOneWidget);
    await _enterTitle(tester, 'Atlas');
    await _next(tester);
    expect(find.text('Choose a theme'), findsOneWidget);
    await _next(tester);
    expect(find.text('Design the cover'), findsOneWidget);
    await _next(tester);
    expect(find.text('Preview your book'), findsOneWidget);
    expect(_k('wizard-create'), findsOneWidget);
    await _tapKey(tester, 'wizard-back');
    expect(find.text('Design the cover'), findsOneWidget);
  });

  group('validation', () {
    testWidgets('empty and whitespace-only titles block Next', (tester) async {
      await _open(tester);
      await _next(tester);
      expect(find.text('A title is required'), findsOneWidget);
      expect(find.text('Step 1 of 4 · Details'), findsOneWidget);
      await _enterTitle(tester, '    ');
      await _next(tester);
      expect(find.text('A title is required'), findsOneWidget);
      expect(find.text('Step 1 of 4 · Details'), findsOneWidget);
    });

    testWidgets('title and subject are trimmed; blank subject becomes General',
        (tester) async {
      final h = await _open(tester);
      await _enterTitle(tester, '   Atlas   ');
      await _next(tester);
      await _next(tester);
      await _next(tester);
      await _tapKey(tester, 'wizard-create');
      expect(h.requests.single.title, 'Atlas');
      expect(h.requests.single.subject, 'General');
    });

    testWidgets('subject suggestion fills the field', (tester) async {
      final h = await _open(tester);
      await tester.tap(find.widgetWithText(ActionChip, 'Science'));
      await tester.pump();
      await _enterTitle(tester, 'Lab');
      await _next(tester);
      await _next(tester);
      await _next(tester);
      await _tapKey(tester, 'wizard-create');
      expect(h.requests.single.subject, 'Science');
    });
  });

  group('theme', () {
    testWidgets('offers all five themes and stores the chosen preset',
        (tester) async {
      final h = await _open(tester);
      await _enterTitle(tester, 'Quest');
      await _next(tester);
      for (final t in BookTheme.values) {
        expect(_k('wizard-theme:${t.name}'), findsOneWidget, reason: t.name);
      }
      await _tapKey(tester, 'wizard-theme:medieval');
      await _next(tester);
      expect(find.text('Theme: Medieval'), findsOneWidget);
      await _next(tester);
      await _tapKey(tester, 'wizard-create');
      final r = h.requests.single;
      expect(r.design!.theme, BookTheme.medieval);
      expect(r.design!.decoration,
          BookDesign.preset(BookTheme.medieval).decoration);
      expect(r.coverColorValue, 0xFF68432F);
    });

    testWidgets('default is Basic; re-picking the same theme keeps edits',
        (tester) async {
      final h = await _open(tester);
      await _enterTitle(tester, 'Plain');
      await _next(tester);
      await _next(tester); // cover with Basic
      await tester.ensureVisible(find.byTooltip('Rose'));
      await tester.tap(find.byTooltip('Rose'));
      await tester.pump();
      await _tapKey(tester, 'wizard-back'); // theme
      await _tapKey(tester, 'wizard-theme:basic'); // same theme: no reset
      await _next(tester);
      await _next(tester);
      await _tapKey(tester, 'wizard-create');
      expect(h.requests.single.design!.theme, BookTheme.basic);
      expect(h.requests.single.coverColorValue, 0xFFB66B76);
    });
  });

  testWidgets('cover customisation is saved in the request', (tester) async {
    final h = await _open(tester);
    await _enterTitle(tester, 'Poems');
    await _next(tester);
    await _tapKey(tester, 'wizard-theme:diary');
    await _next(tester);
    await tester.enterText(find.widgetWithText(TextField, 'Author'), 'Ada');
    await tester.enterText(
        find.widgetWithText(TextField, 'Subtitle'), 'Vol. 1');
    await tester.ensureVisible(find.byTooltip('Blue'));
    await tester.tap(find.byTooltip('Blue'));
    await tester.pump();
    await tester.ensureVisible(find.text('Decorative bookmark'));
    await tester.tap(find.text('Decorative bookmark')); // diary default is on
    await tester.pump();
    await _next(tester);
    await _tapKey(tester, 'wizard-create');
    final d = h.requests.single.design!;
    expect(d.theme, BookTheme.diary);
    expect(d.author, 'Ada');
    expect(d.subtitle, 'Vol. 1');
    expect(d.bookmark, isFalse);
    expect(h.requests.single.coverColorValue, 0xFF344D70);
  });

  group('preview', () {
    testWidgets('switches closed / two-page / single-page without creating',
        (tester) async {
      final h = await _open(tester);
      await _toPreview(tester);
      // Closed: the real shelf card for an inert preview book.
      expect(find.byType(BookCard), findsOneWidget);
      expect(tester.widget<BookCard>(find.byType(BookCard)).book.id, 'preview');

      await tester.tap(find.text('Two pages'));
      await tester.pumpAndSettle();
      expect(find.byType(ReaderPageSurface), findsNWidgets(2));
      expect(find.byType(BookCard), findsNothing);

      await tester.tap(find.text('One page'));
      await tester.pumpAndSettle();
      expect(find.byType(ReaderPageSurface), findsOneWidget);

      await tester.tap(find.text('Closed'));
      await tester.pumpAndSettle();
      expect(find.byType(BookCard), findsOneWidget);
      expect(h.requests, isEmpty); // preview never writes
    });

    testWidgets('previews use the selected theme and cover', (tester) async {
      await _open(tester);
      await _enterTitle(tester, 'Pixel');
      await _next(tester);
      await _tapKey(tester, 'wizard-theme:pixelated');
      await _next(tester);
      await _next(tester);
      final card = tester.widget<BookCard>(find.byType(BookCard));
      expect(card.book.cover.design!.theme, BookTheme.pixelated);
      expect(card.book.title, 'Pixel');
      await tester.tap(find.text('Two pages'));
      await tester.pumpAndSettle();
      final surface = tester.widget<ReaderPageSurface>(
        find.byType(ReaderPageSurface).first,
      );
      expect(surface.design!.theme, BookTheme.pixelated);
    });

    testWidgets('fits a narrow phone', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 640);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await _open(tester);
      await _toPreview(tester);
      for (final label in ['Two pages', 'One page', 'Closed']) {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: label);
      }
    });
  });

  testWidgets('going back keeps every earlier choice', (tester) async {
    await _open(tester);
    await _enterTitle(tester, 'Keep me');
    await tester.enterText(_k('wizard-subtitle'), 'Sub');
    await _next(tester);
    await _tapKey(tester, 'wizard-theme:minecraft');
    await _next(tester);
    await tester.enterText(find.widgetWithText(TextField, 'Author'), 'Zed');
    await _next(tester);
    await _tapKey(tester, 'wizard-back');
    await _tapKey(tester, 'wizard-back');
    await _tapKey(tester, 'wizard-back');
    expect(find.widgetWithText(TextField, 'Keep me'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Sub'), findsOneWidget);
    await _next(tester); // theme
    await _next(tester); // cover
    expect(find.text('Theme: Minecraft'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Zed'), findsOneWidget);
  });

  group('create', () {
    testWidgets('success returns the book and closes the wizard',
        (tester) async {
      final h = await _open(tester);
      await _toPreview(tester);
      await _tapKey(tester, 'wizard-create');
      expect(h.requests, hasLength(1));
      expect(h.resultSeen, isTrue);
      expect(h.result!.title, 'Atlas');
      expect(find.text('New book'), findsNothing);
    });

    testWidgets('cancel creates nothing', (tester) async {
      final h = await _open(tester);
      await _toPreview(tester);
      await tester.tap(find.byType(CloseButton));
      await tester.pumpAndSettle();
      expect(h.requests, isEmpty);
      expect(h.resultSeen, isTrue);
      expect(h.result, isNull);
    });

    testWidgets('failure keeps all input and can be retried', (tester) async {
      var fail = true;
      var calls = 0;
      final h = _Harness();
      await _open(
        tester,
        harness: h,
        onCreate: (r) async {
          calls++;
          if (fail) {
            throw const StorageException(StorageErrorKind.io, 'Disk is full');
          }
          return h.create(r);
        },
      );
      await _toPreview(tester, title: 'Precious');
      await tester.tap(find.text('Two pages'));
      await tester.pumpAndSettle();
      await _tapKey(tester, 'wizard-create');
      expect(calls, 1);
      expect(find.textContaining('Disk is full'), findsOneWidget);
      expect(find.textContaining('Nothing was lost'), findsOneWidget);
      expect(find.text('Preview your book'), findsOneWidget);
      expect(h.resultSeen, isFalse);

      // Still usable: input intact, button enabled again.
      await _tapKey(tester, 'wizard-back');
      await _tapKey(tester, 'wizard-back');
      await _tapKey(tester, 'wizard-back');
      expect(find.widgetWithText(TextField, 'Precious'), findsOneWidget);
      await _next(tester);
      await _next(tester);
      await _next(tester);
      fail = false;
      await _tapKey(tester, 'wizard-create');
      expect(calls, 2);
      expect(h.result!.title, 'Precious');
    });

    testWidgets('repeated taps create exactly one book', (tester) async {
      final gate = Completer<void>();
      var calls = 0;
      final h = _Harness();
      await _open(
        tester,
        harness: h,
        onCreate: (r) async {
          calls++;
          await gate.future;
          return h.create(r);
        },
      );
      await _toPreview(tester);
      final create = _k('wizard-create');
      await tester.ensureVisible(create);
      await tester.tap(create);
      await tester.tap(create, warnIfMissed: false); // same frame
      await tester.pump();
      await tester.tap(create, warnIfMissed: false); // button now disabled
      await tester.pump();
      expect(find.text('Creating…'), findsOneWidget);
      expect(calls, 1);

      gate.complete();
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(h.requests, hasLength(1));
      expect(h.result, isNotNull);
    });
  });

  test('suggestedSubjects ranks by use and falls back to defaults', () {
    Book b(String s) => Book(
        id: s + DateTime.now().microsecond.toString(),
        title: 't',
        subject: s,
        folderRef: 'x');
    expect(
        suggestedSubjects(const []), ['General', 'Notes', 'Study', 'Journal']);
    expect(
      suggestedSubjects([b('Art'), b('science'), b('Science'), b('Science')]),
      ['science', 'Art'],
    );
  });
}
