// Library backup / staged restore tests (real temp directories).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:booknotes/core/contracts/contracts.dart';
import 'package:booknotes/core/models/book.dart';
import 'package:booknotes/data/storage/book_store.dart';
import 'package:booknotes/data/storage/integrity_models.dart';
import 'package:booknotes/data/storage/io_backend.dart';
import 'package:booknotes/data/storage/library_backup.dart';
import 'package:booknotes/data/storage/library_integrity.dart';
import 'package:booknotes/data/storage/recovery_log.dart';
import 'package:booknotes/data/storage/storage_backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/fault_backend.dart';

void main() {
  late Directory tmp;
  final stores = <BookStore>[];
  var n = 0;

  Future<BookStore> openStore({String? name, StorageBackend? backend}) async {
    final s = BookStore(
      backend: backend ?? const IoBackend(),
      libraryRoot: p.join(tmp.path, name ?? 'lib${n++}', 'BookNotes'),
    );
    stores.add(s);
    await s.ready;
    return s;
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('noteshelf_p3_backup_');
  });

  tearDown(() async {
    for (final s in stores) {
      await s.flush();
      await s.dispose();
    }
    stores.clear();
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  Future<Book> addBook(
    BookStore s,
    String title,
    List<String> texts, {
    String subject = 'General',
  }) async {
    final b =
        await s.createBook(NewBookRequest(title: title, subject: subject));
    for (var i = 1; i < texts.length; i++) {
      await s.createPage(b.id, heading: 'Chapter');
    }
    final pages = await s.listPages(b.id);
    for (var i = 0; i < texts.length; i++) {
      await s.writePage(pages[i].copyWith(content: texts[i]));
    }
    await s.flush();
    return b;
  }

  Future<Map<String, String>> contents(BookStore s, String bookId) async => {
        for (final pg in await s.listPages(bookId, withContent: true))
          pg.fileName: pg.content,
      };

  String zipPath(String name) => p.join(tmp.path, name);

  Future<Uint8List> makeBackup(BookStore s, [String name = 'b.zip']) async {
    final path = zipPath(name);
    await LibraryBackupService(s).createBackup(path);
    return File(path).readAsBytesSync();
  }

  /// Rebuilds a ZIP from [bytes], letting [edit] change the file map.
  Uint8List rezip(
    Uint8List bytes,
    void Function(Map<String, List<int>> files) edit,
  ) {
    final src = ZipDecoder().decodeBytes(bytes);
    final files = <String, List<int>>{
      for (final f in src.files)
        if (f.isFile) f.name: List<int>.from(f.content as List<int>),
    };
    edit(files);
    final out = Archive();
    files.forEach((k, v) => out.addFile(ArchiveFile(k, v.length, v)));
    return Uint8List.fromList(ZipEncoder().encode(out)!);
  }

  group('backup', () {
    test('creates a verified archive with manifest and checksums', () async {
      final s = await openStore();
      await addBook(s, 'Physics', ['motion', 'force']);
      await addBook(s, 'Chemistry', ['atoms']);
      final path = zipPath('full.zip');
      final r = await LibraryBackupService(s).createBackup(path);

      expect(r.verified, isTrue);
      expect(r.bookCount, 2);
      expect(r.skipped, isEmpty);
      final v =
          LibraryBackupService(s).validateBytes(File(path).readAsBytesSync());
      expect(v.ok, isTrue);
      expect(v.validBooks, 2);
      expect(v.manifest!.format, backupFormat);
      for (final b in v.manifest!.books) {
        expect(b.files.map((f) => f.name), contains('booknotes.json'));
        expect(b.files.every((f) => f.crc32 > 0 || f.size == 0), isTrue);
      }
    });

    test('never includes temp, corrupt-copy or hidden files', () async {
      final s = await openStore();
      final b = await addBook(s, 'Physics', ['a']);
      File(p.join(b.folderRef, 'Page-001.txt.bntmp')).writeAsStringSync('t');
      File(p.join(b.folderRef, 'booknotes.json.corrupt-1'))
          .writeAsStringSync('c');
      File(p.join(b.folderRef, '.hidden')).writeAsStringSync('h');
      File(p.join(b.folderRef, 'notes.docx')).writeAsStringSync('d');
      final v = LibraryBackupService(s).validateBytes(await makeBackup(s));
      final names = v.manifest!.books.single.files.map((f) => f.name).toSet();
      expect(names, {'Page-001.txt', 'booknotes.json'});
    });

    test('refuses to overwrite an existing file unless asked', () async {
      final s = await openStore();
      await addBook(s, 'Physics', ['a']);
      final path = zipPath('exists.zip');
      File(path).writeAsStringSync('precious');
      await expectLater(
        LibraryBackupService(s).createBackup(path),
        throwsA(
          isA<StorageException>().having(
            (e) => e.kind,
            'kind',
            StorageErrorKind.alreadyExists,
          ),
        ),
      );
      expect(File(path).readAsStringSync(), 'precious');
    });

    test('an empty library has nothing to back up', () async {
      final s = await openStore();
      await expectLater(
        LibraryBackupService(s).createBackup(zipPath('e.zip')),
        throwsA(isA<StorageException>()),
      );
      expect(File(zipPath('e.zip')).existsSync(), isFalse);
    });

    test('unavailable linked book is skipped and reported, others included',
        () async {
      final fault = FaultInjectingBackend(const IoBackend());
      final s = await openStore(backend: fault);
      await addBook(s, 'Internal', ['a']);
      final src = Directory(p.join(tmp.path, 'ext', 'Linked'))
        ..createSync(recursive: true);
      File(p.join(src.path, 'x-001.txt')).writeAsStringSync('x');
      await s.importFolder(src.path, mode: ImportMode.link);
      fault.denied.add(src.path);

      final r = await LibraryBackupService(s).createBackup(zipPath('s.zip'));
      expect(r.bookCount, 1);
      expect(r.skipped.single.title, 'Linked');
    });

    test('cancel writes nothing', () async {
      final s = await openStore();
      await addBook(s, 'Physics', ['a']);
      await expectLater(
        LibraryBackupService(s)
            .createBackup(zipPath('c.zip'), isCancelled: () => true),
        throwsA(isA<OperationCancelled>()),
      );
      expect(File(zipPath('c.zip')).existsSync(), isFalse);
    });

    test('failure reading a page aborts the whole backup', () async {
      final fault = FaultInjectingBackend(const IoBackend());
      final s = await openStore(backend: fault);
      await addBook(s, 'Physics', ['a']);
      fault.hook = (op, ref, name) {
        if (op == 'readBytes' && name == 'Page-001.txt') {
          throw const StorageException(StorageErrorKind.io, 'disk error');
        }
      };
      await expectLater(
        LibraryBackupService(s).createBackup(zipPath('f.zip')),
        throwsA(isA<StorageException>()),
      );
      expect(File(zipPath('f.zip')).existsSync(), isFalse);
    });
  });

  group('validation', () {
    late BookStore s;
    late Uint8List good;
    setUp(() async {
      s = await openStore();
      await addBook(s, 'Physics', ['motion', 'force']);
      good = await makeBackup(s);
    });

    test('random bytes and empty input are not archives', () {
      final svc = LibraryBackupService(s);
      expect(svc.validateBytes(Uint8List.fromList([1, 2, 3, 4])).ok, isFalse);
      expect(svc.validateBytes(Uint8List(0)).ok, isFalse);
    });

    test('a truncated archive is detected', () {
      final cut = Uint8List.sublistView(good, 0, good.length ~/ 2);
      expect(LibraryBackupService(s).validateBytes(cut).ok, isFalse);
    });

    test('a ZIP that is not a NoteShelf backup is rejected', () {
      final z = rezip(good, (f) => f.remove(backupManifestName));
      final v = LibraryBackupService(s).validateBytes(z);
      expect(v.ok, isFalse);
      expect(v.fatal.first, contains('not a NoteShelf'));
    });

    test('a page changed after the backup is caught by the checksum', () {
      final z = rezip(good, (f) {
        final key = f.keys.firstWhere((k) => k.endsWith('Page-001.txt'));
        f[key] = utf8.encode('motioN'); // same length, different bytes
      });
      final v = LibraryBackupService(s).validateBytes(z);
      expect(v.ok, isTrue); // archive is fine overall...
      expect(v.validBooks, 0); // ...but that book is not
      expect(v.books.single.problems.join(), contains('checksum'));
    });

    test('a missing file is caught', () {
      final z = rezip(
        good,
        (f) =>
            f.remove(f.keys.firstWhere((k) => k.endsWith('Chapter-002.txt'))),
      );
      expect(LibraryBackupService(s).validateBytes(z).validBooks, 0);
    });

    test('a newer backup format is refused with a clear message', () {
      final z = rezip(good, (f) {
        final m = jsonDecode(utf8.decode(f[backupManifestName]!)) as Map;
        m['version'] = backupFormatVersion + 1;
        f[backupManifestName] = utf8.encode(jsonEncode(m));
      });
      final v = LibraryBackupService(s).validateBytes(z);
      expect(v.ok, isFalse);
      expect(v.fatal.first, contains('Update'));
    });

    test('unsafe paths are refused', () {
      final z = rezip(good, (f) => f['../evil.txt'] = utf8.encode('x'));
      expect(LibraryBackupService(s).validateBytes(z).ok, isFalse);
    });

    test('unexpected extra files only produce a warning', () {
      final z = rezip(good, (f) => f['Books/Physics/stray.bin'] = [1, 2]);
      final v = LibraryBackupService(s).validateBytes(z);
      expect(v.ok, isTrue);
      expect(v.validBooks, 1);
      expect(v.warnings, isNotEmpty);
    });

    test('invalid backup cannot be restored and changes nothing', () async {
      final target = await openStore();
      final plan = await LibraryBackupService(target)
          .planRestore(Uint8List.fromList([9, 9, 9]));
      final res = await LibraryBackupService(target).restore(plan);
      expect(res.success, isFalse);
      expect(await target.listBooks(), isEmpty);
    });
  });

  group('restore', () {
    test('into an empty library: ids, text, customisation preserved', () async {
      final src = await openStore();
      final a =
          await addBook(src, 'Physics', ['motion', 'force'], subject: 'Sci');
      final bytes = await makeBackup(src);

      final dst = await openStore();
      final svc = LibraryBackupService(dst);
      final plan = await svc.planRestore(bytes);
      expect(plan.items.single.conflict, ConflictKind.none);
      expect(plan.items.single.action, RestoreAction.add);
      final res = await svc.restore(plan);

      expect(res.success, isTrue, reason: res.error);
      expect(res.restored.single.id, a.id); // identity preserved
      expect(res.restored.single.title, 'Physics');
      expect(res.restored.single.subject, 'Sci');
      expect(
        (await contents(dst, a.id)).values.toList(),
        ['motion', 'force'],
      );
      expect(res.verification, isEmpty);
      expect((await IntegrityChecker(dst).checkLibrary()).isHealthy, isTrue);
      // staging folders were cleaned up
      expect(
        Directory(dst.booksRoot)
            .listSync()
            .where((e) => p.basename(e.path).startsWith('.'))
            .toList(),
        isEmpty,
      );
    });

    test('same books already present: default is skip, nothing changes',
        () async {
      final s = await openStore();
      final a = await addBook(s, 'Physics', ['motion']);
      final bytes = await makeBackup(s);
      final svc = LibraryBackupService(s);
      final plan = await svc.planRestore(bytes);
      expect(plan.items.single.conflict, ConflictKind.sameId);
      expect(plan.items.single.action, RestoreAction.skip);

      final res = await svc.restore(plan);
      expect(res.success, isTrue);
      expect(res.restored, isEmpty);
      expect(res.skippedCount, 1);
      expect((await s.listBooks()).single.id, a.id);
    });

    test('restore as copy: original untouched, copy gets new id and name',
        () async {
      final s = await openStore();
      final a = await addBook(s, 'Physics', ['motion']);
      final bytes = await makeBackup(s);
      // change the original AFTER the backup
      final pg = (await s.listPages(a.id)).single;
      await s.writePage(pg.copyWith(content: 'newer text'));

      final svc = LibraryBackupService(s);
      final plan = await svc.planRestore(bytes);
      plan.items.single.action = RestoreAction.add;
      final res = await svc.restore(plan);

      expect(res.success, isTrue, reason: res.error);
      final books = await s.listBooks();
      expect(books.length, 2);
      final copy = res.restored.single;
      expect(copy.id, isNot(a.id));
      expect(p.basename(copy.folderRef), isNot(p.basename(a.folderRef)));
      expect((await contents(s, a.id)).values.single, 'newer text');
      expect((await contents(s, copy.id)).values.single, 'motion');
    });

    test('different book with the same title is flagged and added alongside',
        () async {
      final src = await openStore();
      await addBook(src, 'Physics', ['from backup']);
      final bytes = await makeBackup(src);
      final dst = await openStore();
      final mine = await addBook(dst, 'Physics', ['mine']);
      final svc = LibraryBackupService(dst);
      final plan = await svc.planRestore(bytes);
      expect(plan.items.single.conflict, ConflictKind.sameTitle);
      expect(plan.items.single.action, RestoreAction.add);
      final res = await svc.restore(plan);
      expect(res.success, isTrue, reason: res.error);
      expect((await dst.listBooks()).length, 2);
      expect((await contents(dst, mine.id)).values.single, 'mine');
    });

    test('replace: old version goes to Trash, id kept, text from backup',
        () async {
      final s = await openStore();
      final a = await addBook(s, 'Physics', ['original']);
      final bytes = await makeBackup(s);
      await s.writePage(
        (await s.listPages(a.id)).single.copyWith(content: 'edited later'),
      );

      final svc = LibraryBackupService(s);
      final plan = await svc.planRestore(bytes);
      expect(plan.items.single.canReplace, isTrue);
      plan.items.single.action = RestoreAction.replace;
      final res = await svc.restore(plan);

      expect(res.success, isTrue, reason: res.error);
      expect(res.replacedCount, 1);
      expect(res.restored.single.id, a.id);
      expect((await contents(s, a.id)).values.single, 'original');
      final trash = await s.listTrash();
      expect(trash.length, 1);
      expect(trash.single.canRestore, isTrue);
      // the replaced version is still recoverable
      final back = await s.restoreFromTrash(trash.single.id);
      expect((await contents(s, back.id)).values.single, 'edited later');
    });

    test('a damaged book is skipped; healthy ones are still restored',
        () async {
      final src = await openStore();
      await addBook(src, 'Good', ['g']);
      await addBook(src, 'Bad', ['b']);
      final bytes = rezip(await makeBackup(src), (f) {
        final key =
            f.keys.firstWhere((k) => k.contains('/Bad/') && k.endsWith('.txt'));
        f[key] = utf8.encode('tampered');
      });
      final dst = await openStore();
      final svc = LibraryBackupService(dst);
      final plan = await svc.planRestore(bytes);
      expect(plan.items.where((i) => i.valid).length, 1);
      final res = await svc.restore(plan);
      expect(res.success, isTrue, reason: res.error);
      expect((await dst.listBooks()).single.title, 'Good');
    });

    test('interrupted restore rolls back every book it had restored', () async {
      final src = await openStore();
      await addBook(src, 'One', ['1']);
      await addBook(src, 'Two', ['2']);
      final bytes = await makeBackup(src);

      final fault = FaultInjectingBackend(const IoBackend());
      final dst = await openStore(backend: fault);
      var moves = 0;
      fault.hook = (op, ref, name) {
        if (op == 'moveFolder' && ++moves == 2) {
          throw const StorageException(StorageErrorKind.io, 'disk full (test)');
        }
      };
      final svc = LibraryBackupService(dst);
      final res = await svc.restore(await svc.planRestore(bytes));

      expect(res.success, isFalse);
      expect(res.rolledBack, isTrue, reason: res.rollbackErrors.join());
      expect(await dst.listBooks(), isEmpty);
      expect(Directory(dst.booksRoot).listSync(), isEmpty);
      expect(
        dst.recoveryEvents.any((e) => e.kind == RecoveryKind.restoreRolledBack),
        isTrue,
      );
    });

    test('failure while staging leaves the library untouched', () async {
      final src = await openStore();
      await addBook(src, 'One', ['1']);
      final bytes = await makeBackup(src);
      final fault = FaultInjectingBackend(const IoBackend());
      final dst = await openStore(backend: fault);
      await addBook(dst, 'Existing', ['keep']);
      fault.hook = (op, ref, name) {
        if (op == 'writeBytes' && name == 'Page-001.txt') {
          throw const StorageException(StorageErrorKind.io, 'no space (test)');
        }
      };
      final svc = LibraryBackupService(dst);
      final res = await svc.restore(await svc.planRestore(bytes));
      expect(res.success, isFalse);
      expect(res.error, contains('nothing was changed'));
      expect((await dst.listBooks()).single.title, 'Existing');
      expect(
        Directory(dst.booksRoot)
            .listSync()
            .where((e) => p.basename(e.path).startsWith('.restore-')),
        isEmpty,
      );
    });

    test('cancel before commit changes nothing', () async {
      final src = await openStore();
      await addBook(src, 'One', ['1']);
      final bytes = await makeBackup(src);
      final dst = await openStore();
      final svc = LibraryBackupService(dst);
      await expectLater(
        svc.restore(await svc.planRestore(bytes), isCancelled: () => true),
        throwsA(isA<OperationCancelled>()),
      );
      expect(await dst.listBooks(), isEmpty);
    });

    test(
        'leftover staging folder from a crash is removed at start-up, never adopted',
        () async {
      final root = p.join(tmp.path, 'crash', 'BookNotes');
      final staging = Directory(p.join(root, 'Books', '.restore-123-abcd'))
        ..createSync(recursive: true);
      File(p.join(staging.path, 'a-001.txt')).writeAsStringSync('half');
      final s = BookStore(backend: const IoBackend(), libraryRoot: root);
      stores.add(s);
      await s.ready;
      expect(staging.existsSync(), isFalse);
      expect(await s.listBooks(), isEmpty);
      expect(
        s.recoveryEvents.any((e) => e.kind == RecoveryKind.stagingCleaned),
        isTrue,
      );
    });

    test('large library: 40 books x 8 pages backs up and restores intact',
        () async {
      final src = await openStore();
      for (var i = 0; i < 40; i++) {
        await addBook(
          src,
          'Book $i',
          [for (var j = 0; j < 8; j++) 'book $i page $j ${'x' * 2000}'],
        );
      }
      final bytes = await makeBackup(src, 'large.zip');
      final dst = await openStore();
      final svc = LibraryBackupService(dst);
      final plan = await svc.planRestore(bytes);
      expect(plan.validation.validBooks, 40);
      final res = await svc.restore(plan);
      expect(res.success, isTrue, reason: res.error);
      expect(res.restored.length, 40);
      expect((await dst.listBooks()).length, 40);
      final first = (await src.listBooks()).first;
      expect(await contents(dst, first.id), await contents(src, first.id));
    }, timeout: const Timeout(Duration(minutes: 3)));
  });

  test('crc32Of matches the standard check value', () {
    expect(crc32Of(utf8.encode('123456789')), 0xCBF43926);
    expect(crc32Of(const []), 0);
  });
}
