// Session 4: the wizard's storage-location choice on the preview step.
// Needs the Flutter test runner (widget test). Not runnable without Flutter.
import 'package:booknotes/core/contracts/contracts.dart';
import 'package:booknotes/core/models/book.dart';
import 'package:booknotes/core/theme/app_theme.dart';
import 'package:booknotes/data/storage/storage_backend.dart';
import 'package:booknotes/data/storage/t2_actions.dart';
import 'package:booknotes/features/bookshelf/new_book_wizard.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

Finder _k(String key) => find.byKey(ValueKey(key));

Future<void> _tap(WidgetTester tester, String key) async {
  final f = _k(key);
  await tester.ensureVisible(f);
  await tester.pump();
  await tester.tap(f);
  await tester.pumpAndSettle();
}

Future<List<NewBookRequest>> _open(
  WidgetTester tester, {
  FolderPicker? pickFolder,
}) async {
  final requests = <NewBookRequest>[];
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light(),
      home: Builder(
        builder: (context) => ElevatedButton(
          onPressed: () => showNewBookWizard(
            context,
            onCreate: (r) async {
              requests.add(r);
              return Book(
                id: 'b',
                title: r.title,
                subject: r.subject,
                folderRef: 'memory://x',
                pageCount: 1,
              );
            },
            pickFolder: pickFolder,
            describeError: describeStorageError,
          ),
          child: const Text('open'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  await tester.enterText(_k('wizard-title'), 'Physics');
  await tester.pump();
  for (var i = 0; i < 3; i++) {
    await _tap(tester, 'wizard-next');
  }
  return requests;
}

void main() {
  testWidgets('no picker: no location UI and app storage is used',
      (tester) async {
    final requests = await _open(tester);
    expect(_k('wizard-location'), findsNothing);
    await _tap(tester, 'wizard-create');
    expect(requests.single.parentFolderRef, isNull);
  });

  testWidgets('chosen folder is shown before creating and sent with the book',
      (tester) async {
    final requests = await _open(
      tester,
      pickFolder: () async =>
          const PickedFolder(ref: '/docs/Notes', label: 'Notes'),
    );
    expect(find.text('Stored in: App storage (default)'), findsOneWidget);
    await _tap(tester, 'wizard-choose-folder');
    expect(find.text('Stored in: Notes'), findsOneWidget);
    await _tap(tester, 'wizard-create');
    expect(requests.single.parentFolderRef, '/docs/Notes');
  });

  testWidgets('cancelled picker keeps the previous choice', (tester) async {
    var calls = 0;
    await _open(
      tester,
      pickFolder: () async => ++calls == 1
          ? const PickedFolder(ref: '/docs/Notes', label: 'Notes')
          : null,
    );
    await _tap(tester, 'wizard-choose-folder');
    await _tap(tester, 'wizard-choose-folder'); // cancelled
    expect(find.text('Stored in: Notes'), findsOneWidget);
  });

  testWidgets('unusable folder blocks creation until resolved explicitly',
      (tester) async {
    final requests = await _open(
      tester,
      pickFolder: () async => throw const StorageException(
        StorageErrorKind.permissionDenied,
        'denied',
      ),
    );
    await _tap(tester, 'wizard-choose-folder');
    expect(_k('wizard-location-error'), findsOneWidget);
    // Create is disabled: no silent fallback to another location.
    final create = tester.widget<ButtonStyleButton>(_k('wizard-create'));
    expect(create.onPressed, isNull);
    // The user explicitly switches to app storage; now creating works.
    await _tap(tester, 'wizard-use-app-storage');
    await _tap(tester, 'wizard-create');
    expect(requests.single.parentFolderRef, isNull);
  });

  testWidgets('"Use app storage" clears a chosen folder', (tester) async {
    final requests = await _open(
      tester,
      pickFolder: () async =>
          const PickedFolder(ref: '/docs/Notes', label: 'Notes'),
    );
    await _tap(tester, 'wizard-choose-folder');
    await _tap(tester, 'wizard-use-app-storage');
    await _tap(tester, 'wizard-create');
    expect(requests.single.parentFolderRef, isNull);
  });
}
