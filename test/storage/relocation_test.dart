// Session 4: user-selected storage location and verified relocation.
// Real BookStore + IoBackend in temp directories (no plugins, no device).
// SAF is not exercised here: see docs/STORAGE.md "Session 4" for what is and
// is not verified. Run: flutter test test/storage/relocation_test.dart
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
  late String libRoot;
  late String external; // a user-picked folder
  late String external2;
  late FaultInjectingBackend backend;
  final stores = <BookStore>[];

  Future<BookStore> openStore({StorageBackend? with_}) async {
    final s = BookStore(
      backend: with_ ?? backend,
      libraryRoot: libRoot,
      clock: () => DateTime(2026, 3, 1, 12),
    );
    stores.add(s);
    await s.ready;
    return s;
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('noteshelf_s4_');
    libRoot = p.join(tmp.path, 'BookNotes');
    external = p.join(tmp.path, 'UserDocs');
    external2 = p.join(tmp.path, 'Other');
    await Directory(external).create();
    await Directory(external2).create();
    backend = FaultInjectingBackend(const IoBackend());
  });

  tearDown(() async {
    for (final s in stores) {
      await s.flush();
      await s.dispose();
    }
    stores.clear();
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  Future<void> expectKind(Future<Object?> f, StorageErrorKind kind) async {
    try {
      await f;
    } on StorageException catch (e) {
      expect(e.kind, kind);
      return;
    }
    fail('expected StorageException(${kind.name})');
  }

  /// A 3-page book with distinct text (including non-ASCII).
  Future<Book> seed(BookStore s, {String? parent}) async {
    final b = await s.createBook(
      NewBookRequest(
        title: 'Physics',
        subject: 'Science',
        parentFolderRef: parent,
      ),
    );
    await s.createPage(b.id);
    await s.createPage(b.id);
    final pages = await s.listPages(b.id);
    for (var i = 0; i < pages.length; i++) {
      await s.writePage(pages[i].copyWith(content: 'page ${i + 1} – héllo ✓'));
    }
    return b;
  }

  Future<List<String>> texts(BookStore s, String id) async => [
        for (final pg in await s.listPages(id, withContent: true)) pg.content,
      ];

  const expected = ['page 1 – héllo ✓', 'page 2 – héllo ✓', 'page 3 – héllo ✓'];

  group('create in a chosen location', () {
    test('stores the book in a new sub-folder of the picked folder', () async {
      final s = await openStore();
      await File(p.join(external, 'unrelated.txt')).writeAsString('keep me');
      final b = await seed(s, parent: external);

      expect(p.dirname(b.folderRef), external);
      expect(File(p.join(b.folderRef, metaFileName)).existsSync(), isTrue);
      expect(await texts(s, b.id), expected);
      // Nothing in the picked folder was touched or replaced.
      expect(
        File(p.join(external, 'unrelated.txt')).readAsStringSync(),
        'keep me',
      );
      // The app library holds no copy.
      expect(Directory(p.join(libRoot, 'Books')).listSync(), isEmpty);
      expect(await s.locationLabel(b.id), 'Physics');
    });

    test('survives restart: reference and content come back', () async {
      var s = await openStore();
      final b = await seed(s, parent: external);
      await s.flush();
      await s.dispose();
      stores.clear();

      s = await openStore();
      final again = (await s.listBooks()).single;
      expect(again.id, b.id);
      expect(again.folderRef, b.folderRef);
      expect(await texts(s, b.id), expected);
    });

    test('same title twice never overwrites the first book', () async {
      final s = await openStore();
      final a = await seed(s, parent: external);
      final b = await s.createBook(
        NewBookRequest(title: 'Physics', parentFolderRef: external),
      );
      expect(a.folderRef == b.folderRef, isFalse);
      expect(await texts(s, a.id), expected);
    });

    test('denied folder fails and nothing is stored elsewhere', () async {
      final s = await openStore();
      backend.denied.add(external);
      await expectKind(
        s.createBook(NewBookRequest(title: 'X', parentFolderRef: external)),
        StorageErrorKind.permissionDenied,
      );
      expect(await s.listBooks(), isEmpty);
      expect(Directory(p.join(libRoot, 'Books')).listSync(), isEmpty);
    });

    test('missing folder (unavailable storage) fails with notFound', () async {
      final s = await openStore();
      await expectKind(
        s.createBook(
          NewBookRequest(
            title: 'X',
            parentFolderRef: p.join(tmp.path, 'gone'),
          ),
        ),
        StorageErrorKind.notFound,
      );
      expect(await s.listBooks(), isEmpty);
    });

    test('rejects the library itself and an existing book folder', () async {
      final s = await openStore();
      await expectKind(
        s.createBook(NewBookRequest(title: 'X', parentFolderRef: libRoot)),
        StorageErrorKind.invalidData,
      );
      final b = await seed(s, parent: external);
      await expectKind(
        s.createBook(NewBookRequest(title: 'Y', parentFolderRef: b.folderRef)),
        StorageErrorKind.invalidData,
      );
    });

    test('a failure while creating removes only the new folder', () async {
      final s = await openStore();
      await File(p.join(external, 'unrelated.txt')).writeAsString('keep me');
      backend.hook = (op, ref, name) {
        if (op == 'writeBytes' && name == metaFileName) {
          throw const StorageException(StorageErrorKind.io, 'disk full');
        }
      };
      await expectKind(
        s.createBook(NewBookRequest(title: 'X', parentFolderRef: external)),
        StorageErrorKind.io,
      );
      expect(await s.listBooks(), isEmpty);
      expect(
        Directory(external).listSync().map((e) => p.basename(e.path)).toList(),
        ['unrelated.txt'],
      );
    });
  });

  group('metadata', () {
    test('records modifiedAt, keeps it through a move, lastModified works',
        () async {
      final s = await openStore();
      final b = await seed(s);
      final r = await s.relocateBook(b.id, destParentRef: external);
      final json =
          File(p.join(r.book.folderRef, metaFileName)).readAsStringSync();
      expect(json.contains('"modifiedAt": "2026-03-01T12:00:00.000"'), isTrue);
      expect(json.contains('"schemaVersion"'), isTrue);
      expect(await s.lastModified(b.id), isNotNull);
    });
  });

  group('relocateBook', () {
    test('app storage -> folder: verified copy, old copy to Trash', () async {
      final s = await openStore();
      final b = await seed(s);
      final oldRef = b.folderRef;

      final r = await s.relocateBook(b.id, destParentRef: external);

      expect(p.dirname(r.book.folderRef), external);
      expect(r.cleanup, RelocationCleanup.movedToTrash);
      expect(Directory(oldRef).existsSync(), isFalse);
      expect(await s.listTrash(), hasLength(1));
      expect(await texts(s, b.id), expected);
      expect(r.book.id, b.id);
      expect(r.book.title, 'Physics');
      expect(r.book.subject, 'Science');
    });

    test('reference persists across restart', () async {
      var s = await openStore();
      final b = await seed(s);
      final r = await s.relocateBook(b.id, destParentRef: external);
      await s.flush();
      await s.dispose();
      stores.clear();

      s = await openStore();
      final again = (await s.listBooks()).single;
      expect(again.folderRef, r.book.folderRef);
      expect(await texts(s, b.id), expected);
    });

    test('saving after the move is not mistaken for an outside edit', () async {
      final s = await openStore();
      final b = await seed(s);
      await s.relocateBook(b.id, destParentRef: external);
      final pg = (await s.listPages(b.id)).first;
      // No force: a stale mtime record would throw StorageErrorKind.conflict.
      await s.writePage(pg.copyWith(content: 'after the move'));
      expect((await texts(s, b.id)).first, 'after the move');
    });

    test('a save queued during the move lands in the new location', () async {
      final s = await openStore();
      final b = await seed(s);
      final pg = (await s.listPages(b.id)).first;
      final move = s.relocateBook(b.id, destParentRef: external);
      final save = s.writePage(pg.copyWith(content: 'typed during move'));
      final r = await move;
      await save;
      final onDisk = File(
        p.join(r.book.folderRef, pg.fileName),
      ).readAsStringSync();
      expect(onDisk, 'typed during move');
    });

    test('folder -> another folder leaves the user folder untouched', () async {
      final s = await openStore();
      final b = await seed(s, parent: external);
      final oldRef = b.folderRef;
      final r = await s.relocateBook(b.id, destParentRef: external2);
      expect(p.dirname(r.book.folderRef), external2);
      expect(r.cleanup, RelocationCleanup.leftInPlace);
      expect(Directory(oldRef).existsSync(), isTrue);
      expect(await s.listTrash(), isEmpty);
      expect(await texts(s, b.id), expected);
    });

    test('folder -> app storage', () async {
      final s = await openStore();
      final b = await seed(s, parent: external);
      final r = await s.relocateBook(b.id);
      expect(p.isWithin(p.join(libRoot, 'Books'), r.book.folderRef), isTrue);
      expect(await s.locationLabel(b.id), 'App storage');
      expect(await texts(s, b.id), expected);
      expect(Directory(b.folderRef).existsSync(), isTrue); // user's copy kept
    });

    test('write failure mid-copy: old location authoritative, no debris',
        () async {
      final s = await openStore();
      final b = await seed(s);
      var writes = 0;
      backend.hook = (op, ref, name) {
        if (op == 'writeBytes' && p.isWithin(external, ref) && ++writes == 2) {
          throw const StorageException(StorageErrorKind.io, 'disk full');
        }
      };
      await expectKind(
        s.relocateBook(b.id, destParentRef: external),
        StorageErrorKind.io,
      );
      backend.hook = null;

      expect((await s.listBooks()).single.folderRef, b.folderRef);
      expect(Directory(b.folderRef).existsSync(), isTrue);
      expect(await texts(s, b.id), expected);
      expect(Directory(external).listSync(), isEmpty); // partial copy removed
      expect(await s.listTrash(), isEmpty);
    });

    test('registry switch fails: rolled back, original kept, new copy removed',
        () async {
      final s = await openStore();
      final b = await seed(s);
      var failed = false;
      backend.hook = (op, ref, name) {
        if (op == 'writeBytes' &&
            ref == libRoot &&
            name == 'library.json' &&
            !failed) {
          failed = true;
          throw const StorageException(StorageErrorKind.io, 'registry locked');
        }
      };
      await expectKind(
        s.relocateBook(b.id, destParentRef: external),
        StorageErrorKind.io,
      );
      backend.hook = null;

      expect(failed, isTrue);
      expect((await s.listBooks()).single.folderRef, b.folderRef);
      expect(Directory(b.folderRef).existsSync(), isTrue);
      expect(Directory(external).listSync(), isEmpty);
      expect(await s.listTrash(), isEmpty);
      // The book still works and saves in the original place.
      final pg = (await s.listPages(b.id)).first;
      await s.writePage(pg.copyWith(content: 'still fine'));
      expect(
        File(p.join(b.folderRef, pg.fileName)).readAsStringSync(),
        'still fine',
      );
    });

    test('cleanup failure is reported and never undoes the move', () async {
      final s = await openStore();
      final b = await seed(s);
      backend.hook = (op, ref, name) {
        if (op == 'moveFolder') {
          throw const StorageException(StorageErrorKind.io, 'in use');
        }
      };
      final r = await s.relocateBook(b.id, destParentRef: external);
      backend.hook = null;

      expect(r.cleanup, RelocationCleanup.failed);
      expect(r.cleanupMessage, isNotNull);
      expect(p.dirname(r.book.folderRef), external);
      expect(Directory(b.folderRef).existsSync(), isTrue); // still there
      expect(await texts(s, b.id), expected);
    });

    test('denied destination: nothing changes', () async {
      final s = await openStore();
      final b = await seed(s);
      backend.denied.add(external);
      await expectKind(
        s.relocateBook(b.id, destParentRef: external),
        StorageErrorKind.permissionDenied,
      );
      expect((await s.listBooks()).single.folderRef, b.folderRef);
      expect(await texts(s, b.id), expected);
    });

    test('unreadable source: nothing is created at the destination', () async {
      final s = await openStore();
      final b = await seed(s, parent: external);
      backend.denied.add(b.folderRef);
      await expectKind(
        s.relocateBook(b.id, destParentRef: external2),
        StorageErrorKind.permissionDenied,
      );
      backend.denied.clear();
      expect(Directory(external2).listSync(), isEmpty);
      expect((await s.listBooks()).single.folderRef, b.folderRef);
    });

    test('rejects: inside itself, already internal', () async {
      final s = await openStore();
      final linked = await seed(s, parent: external);
      await expectKind(
        s.relocateBook(linked.id, destParentRef: linked.folderRef),
        StorageErrorKind.invalidData,
      );
      final internal = await s.createBook(const NewBookRequest(title: 'In'));
      await expectKind(
        s.relocateBook(internal.id),
        StorageErrorKind.invalidData,
      );
    });

    test('destination name clash gets a unique name, nothing overwritten',
        () async {
      final s = await openStore();
      final b = await seed(s);
      await Directory(p.join(external, 'Physics')).create();
      await File(p.join(external, 'Physics', 'mine.txt')).writeAsString('x');
      final r = await s.relocateBook(b.id, destParentRef: external);
      expect(p.basename(r.book.folderRef), 'Physics (2)');
      expect(
        File(p.join(external, 'Physics', 'mine.txt')).readAsStringSync(),
        'x',
      );
    });
  });
}
