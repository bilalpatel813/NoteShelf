// Linked-folder status and reconnection tests.
import 'dart:io';

import 'package:booknotes/core/contracts/contracts.dart';
import 'package:booknotes/core/models/book.dart';
import 'package:booknotes/data/storage/book_store.dart';
import 'package:booknotes/data/storage/io_backend.dart';
import 'package:booknotes/data/storage/storage_backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/fault_backend.dart';

void main() {
  late Directory tmp;
  late FaultInjectingBackend fault;
  final stores = <BookStore>[];

  Future<BookStore> openStore() async {
    final s = BookStore(
      backend: fault,
      libraryRoot: p.join(tmp.path, 'BookNotes'),
    );
    stores.add(s);
    await s.ready;
    return s;
  }

  Directory folder(String name, Map<String, String> files) {
    final d = Directory(p.join(tmp.path, 'ext', name))
      ..createSync(recursive: true);
    files.forEach((k, v) => File(p.join(d.path, k)).writeAsStringSync(v));
    return d;
  }

  Future<Book> link(BookStore s, Directory d) async =>
      (await s.importFolder(d.path, mode: ImportMode.link)).single;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('noteshelf_p3_linked_');
    fault = FaultInjectingBackend(const IoBackend());
  });

  tearDown(() async {
    for (final s in stores) {
      await s.flush();
      await s.dispose();
    }
    stores.clear();
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  group('status', () {
    test('available, permission lost, missing', () async {
      final s = await openStore();
      final a = folder('A', {'a-001.txt': 'a'});
      final b = folder('B', {'b-001.txt': 'b'});
      final c = folder('C', {'c-001.txt': 'c'});
      await link(s, a);
      await link(s, b);
      await link(s, c);
      fault.denied.add(b.path);
      c.deleteSync(recursive: true);

      final st = {
        for (final x in await s.linkedBookStatuses()) x.book.title: x,
      };
      expect(st['A']!.access, BookAccess.ok);
      expect(st['A']!.available, isTrue);
      expect(st['B']!.access, BookAccess.permissionDenied);
      expect(st['B']!.available, isFalse);
      expect(st['C']!.access, BookAccess.missing);
      expect(st['C']!.message, isNotNull);
    });

    test('internal books are not listed', () async {
      final s = await openStore();
      await s.createBook(const NewBookRequest(title: 'Internal'));
      expect(await s.linkedBookStatuses(), isEmpty);
    });
  });

  group('reconnect', () {
    test('folder moved or renamed externally: same book, no duplicate',
        () async {
      final s = await openStore();
      final d = folder('Original', {'a-001.txt': 'one', 'b-002.txt': 'two'});
      final b = await link(s, d);
      final moved = d.renameSync(p.join(tmp.path, 'ext', 'Renamed'));

      expect(await s.checkBook(b.id), BookAccess.missing);
      final check = await s.checkRelinkTarget(b.id, moved.path);
      expect(check.verdict, RelinkVerdict.sameBook);
      expect(check.canProceed, isTrue);

      final again = await s.relinkBook(b.id, moved.path);
      expect(again.id, b.id);
      expect(again.folderRef, moved.path);
      expect((await s.listBooks()).length, 1);
      expect(await s.checkBook(b.id), BookAccess.ok);
      expect((await s.readPage(b.id, 2))!.content, 'two');
    });

    test('a different book is refused and nothing changes', () async {
      final s = await openStore();
      final a = folder('A', {'a-001.txt': 'a'});
      final other = folder('Other', {'z-001.txt': 'z'});
      final b = await link(s, a);
      await link(s, other);

      final check = await s.checkRelinkTarget(b.id, other.path);
      // the other folder is already linked by another book
      expect(check.verdict, RelinkVerdict.alreadyLinked);
      await expectLater(
        s.relinkBook(b.id, other.path),
        throwsA(
          isA<StorageException>().having(
            (e) => e.kind,
            'kind',
            StorageErrorKind.alreadyExists,
          ),
        ),
      );
      expect((await s.listBooks()).firstWhere((x) => x.id == b.id).folderRef,
          a.path);
    });

    test('an unlinked folder holding another book id is refused', () async {
      final s = await openStore();
      final a = folder('A', {'a-001.txt': 'a'});
      final b = await link(s, a);
      // a second book, then forget it so its folder is "free"
      final other = folder('Other', {'z-001.txt': 'z'});
      final ob = await link(s, other);
      await s.deleteBook(ob.id); // unlinks only; folder + booknotes.json stay

      final check = await s.checkRelinkTarget(b.id, other.path);
      expect(check.verdict, RelinkVerdict.differentBook);
      await expectLater(
        s.relinkBook(b.id, other.path, confirmUnverified: true),
        throwsA(isA<StorageException>()), // confirmation cannot override this
      );
    });

    test('folder without pages is refused', () async {
      final s = await openStore();
      final b = await link(s, folder('A', {'a-001.txt': 'a'}));
      final empty = folder('Empty', {'readme.md': 'x'});
      expect(
        (await s.checkRelinkTarget(b.id, empty.path)).verdict,
        RelinkVerdict.notABook,
      );
      await expectLater(
        s.relinkBook(b.id, empty.path),
        throwsA(isA<StorageException>()),
      );
    });

    test('folder without a book id: matching pages need confirmation',
        () async {
      final s = await openStore();
      final d = folder('Orig', {'a-001.txt': 'a', 'b-002.txt': 'b'});
      final b = await link(s, d);
      await s.listPages(b.id); // page list known to the store
      final copy = folder('Copy', {'a-001.txt': 'a', 'b-002.txt': 'b'});
      d.deleteSync(recursive: true);

      final check = await s.checkRelinkTarget(b.id, copy.path);
      expect(check.verdict, RelinkVerdict.probablySameBook);
      expect(check.needsConfirmation, isTrue);
      expect(check.matchedPages, 2);

      await expectLater(
        s.relinkBook(b.id, copy.path),
        throwsA(isA<RelinkNeedsConfirmation>()),
      );
      expect((await s.listBooks()).single.folderRef, d.path); // unchanged

      final done = await s.relinkBook(b.id, copy.path, confirmUnverified: true);
      expect(done.id, b.id);
      expect(done.folderRef, copy.path);
      expect((await s.listBooks()).length, 1);
    });

    test('folder without a book id and unrelated pages is refused', () async {
      final s = await openStore();
      final d = folder('Orig', {'a-001.txt': 'a', 'b-002.txt': 'b'});
      final b = await link(s, d);
      await s.listPages(b.id);
      final stranger = folder('Stranger', {'x-001.txt': 'x', 'y-002.txt': 'y'});
      final check = await s.checkRelinkTarget(b.id, stranger.path);
      expect(check.verdict, RelinkVerdict.differentBook);
      await expectLater(
        s.relinkBook(b.id, stranger.path, confirmUnverified: true),
        throwsA(isA<StorageException>()),
      );
    });

    test('revoked permission: relink to the same folder after re-grant',
        () async {
      final s = await openStore();
      final d = folder('A', {'a-001.txt': 'a'});
      final b = await link(s, d);
      fault.denied.add(d.path);
      expect(await s.checkBook(b.id), BookAccess.permissionDenied);

      // picking the folder while access is still denied reports why
      final blocked = await s.checkRelinkTarget(b.id, d.path);
      expect(blocked.verdict, RelinkVerdict.inaccessible);
      await expectLater(
        s.relinkBook(b.id, d.path),
        throwsA(
          isA<StorageException>().having(
            (e) => e.kind,
            'kind',
            StorageErrorKind.permissionDenied,
          ),
        ),
      );

      fault.denied.clear();
      final ok = await s.relinkBook(b.id, d.path);
      expect(ok.id, b.id);
      expect(await s.checkBook(b.id), BookAccess.ok);
    });

    test('internal books cannot be relinked', () async {
      final s = await openStore();
      final b = await s.createBook(const NewBookRequest(title: 'Internal'));
      final d = folder('A', {'a-001.txt': 'a'});
      await expectLater(
        s.relinkBook(b.id, d.path),
        throwsA(isA<StorageException>()),
      );
    });

    test('reconnecting and unlinking never delete external files', () async {
      final s = await openStore();
      final d = folder('A', {'a-001.txt': 'a', 'notes.docx': 'mine'});
      final b = await link(s, d);
      final moved = d.renameSync(p.join(tmp.path, 'ext', 'A2'));
      await s.relinkBook(b.id, moved.path);
      await s.deleteBook(b.id);
      expect(File(p.join(moved.path, 'a-001.txt')).readAsStringSync(), 'a');
      expect(File(p.join(moved.path, 'notes.docx')).readAsStringSync(), 'mine');
    });
  });
}
