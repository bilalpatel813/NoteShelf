// Trash management tests (real temp directories, injectable clock).
import 'dart:io';

import 'package:booknotes/core/contracts/contracts.dart';
import 'package:booknotes/core/models/book.dart';
import 'package:booknotes/data/storage/book_store.dart';
import 'package:booknotes/data/storage/io_backend.dart';
import 'package:booknotes/data/storage/storage_backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tmp;
  late DateTime now;
  final stores = <BookStore>[];

  Future<BookStore> openStore() async {
    final s = BookStore(
      backend: const IoBackend(),
      libraryRoot: p.join(tmp.path, 'BookNotes'),
      clock: () => now,
    );
    stores.add(s);
    await s.ready;
    return s;
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('noteshelf_p3_trash_');
    now = DateTime(2026, 3, 1, 12);
  });

  tearDown(() async {
    for (final s in stores) {
      await s.flush();
      await s.dispose();
    }
    stores.clear();
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  Future<Book> book(BookStore s, String title, String text) async {
    final b = await s.createBook(NewBookRequest(title: title, subject: 'Sci'));
    await s.writePage(
      (await s.listPages(b.id)).single.copyWith(content: text),
    );
    return b;
  }

  group('trash', () {
    test('lists deleted book information', () async {
      final s = await openStore();
      final b = await book(s, 'Physics', 'hello');
      await s.deleteBook(b.id);
      final items = await s.listTrash();
      expect(items.length, 1);
      final t = items.single;
      expect(t.title, 'Physics');
      expect(t.subject, 'Sci');
      expect(t.pageCount, 1);
      expect(t.sizeBytes, greaterThan(0));
      expect(t.canRestore, isTrue);
      expect(t.deletedAt, now);
      expect(t.expiresAt, now.add(s.trashRetention));
    });

    test('restore brings back id, text and pages', () async {
      final s = await openStore();
      final b = await book(s, 'Physics', 'hello');
      await s.deleteBook(b.id);
      expect(await s.listBooks(), isEmpty);

      final back = await s.restoreFromTrash((await s.listTrash()).single.id);
      expect(back.id, b.id);
      expect(back.title, 'Physics');
      expect((await s.readPage(b.id, 1))!.content, 'hello');
      expect(await s.listTrash(), isEmpty);
      expect((await s.listBooks()).single.id, b.id);
    });

    test('restore with a duplicate name never overwrites', () async {
      final s = await openStore();
      final old = await book(s, 'Physics', 'old');
      await s.deleteBook(old.id);
      final fresh = await book(s, 'Physics', 'new');
      expect(p.basename(fresh.folderRef), 'Physics');

      final back = await s.restoreFromTrash((await s.listTrash()).single.id);
      expect(p.basename(back.folderRef), 'Physics (2)');
      expect((await s.readPage(fresh.id, 1))!.content, 'new');
      expect((await s.readPage(back.id, 1))!.content, 'old');
      expect((await s.listBooks()).length, 2);
    });

    test('restoring an id that is already in the library assigns a new id',
        () async {
      final s = await openStore();
      final b = await book(s, 'Physics', 'x');
      await s.deleteBook(b.id);
      final first = await s.restoreFromTrash((await s.listTrash()).single.id);
      expect(first.id, b.id);
      // copy the trashed folder back by hand: same id again
      final dup = Directory(
          p.join(s.trashRoot, 'Physics-${now.millisecondsSinceEpoch}'))
        ..createSync();
      for (final f in Directory(first.folderRef).listSync().whereType<File>()) {
        f.copySync(p.join(dup.path, p.basename(f.path)));
      }
      final second = await s.restoreFromTrash(p.basename(dup.path));
      expect(second.id, isNot(b.id));
    });

    test('permanent delete removes the folder and is idempotent', () async {
      final s = await openStore();
      final b = await book(s, 'Physics', 'x');
      await s.deleteBook(b.id);
      final id = (await s.listTrash()).single.id;
      await s.deleteFromTrash(id);
      expect(Directory(p.join(s.trashRoot, id)).existsSync(), isFalse);
      expect(await s.listTrash(), isEmpty);
      await s.deleteFromTrash(id); // already gone: no error
    });

    test('empty trash removes everything and reports the count', () async {
      final s = await openStore();
      for (final t in ['A', 'B', 'C']) {
        await s.deleteBook((await book(s, t, t)).id);
      }
      expect((await s.listTrash()).length, 3);
      expect(await s.emptyTrash(), 3);
      expect(Directory(s.trashRoot).listSync(), isEmpty);
    });

    test('retention: purged only after 30 days', () async {
      final s = await openStore();
      await s.deleteBook((await book(s, 'Physics', 'x')).id);
      now = now.add(const Duration(days: 29));
      expect(await s.purgeExpiredTrash(), 0);
      expect((await s.listTrash()).length, 1);
      now = now.add(const Duration(days: 2));
      expect(await s.purgeExpiredTrash(), 1);
      expect(await s.listTrash(), isEmpty);
    });

    test('damaged and unreadable entries are listed, deletable, not restorable',
        () async {
      final s = await openStore();
      Directory(p.join(s.trashRoot, 'Empty-1700000000000')).createSync();
      final junk = Directory(p.join(s.trashRoot, 'junk'))..createSync();
      File(p.join(junk.path, 'readme.md')).writeAsStringSync('no pages');

      final items = await s.listTrash();
      expect(items.length, 2);
      expect(items.every((t) => !t.canRestore), isTrue);
      expect(items.every((t) => t.problem != null), isTrue);
      // no timestamp => never auto-purged
      now = now.add(const Duration(days: 400));
      expect(
        (await s.purgeExpiredTrash()),
        1, // only the stamped one
      );
      await expectLater(
        s.restoreFromTrash('junk'),
        throwsA(
          isA<StorageException>().having(
            (e) => e.kind,
            'kind',
            StorageErrorKind.invalidData,
          ),
        ),
      );
      expect(junk.existsSync(), isTrue); // failed restore did not touch it
      await s.deleteFromTrash('junk');
      expect(junk.existsSync(), isFalse);
    });

    test('missing entry and unsafe ids are rejected', () async {
      final s = await openStore();
      await expectLater(
        s.restoreFromTrash('Nope-1700000000000'),
        throwsA(
          isA<StorageException>().having(
            (e) => e.kind,
            'kind',
            StorageErrorKind.notFound,
          ),
        ),
      );
      for (final bad in ['../x', 'a/b', '..', '']) {
        await expectLater(
          s.deleteFromTrash(bad),
          throwsA(isA<StorageException>()),
        );
        await expectLater(
          s.restoreFromTrash(bad),
          throwsA(isA<StorageException>()),
        );
      }
    });

    test('a book whose pages were lost still restores what is there', () async {
      final s = await openStore();
      final b = await s.createBook(const NewBookRequest(title: 'Two'));
      await s.createPage(b.id);
      await s.deleteBook(b.id);
      final dir = Directory(s.trashRoot).listSync().single.path;
      File(p.join(dir, 'Page-001.txt')).deleteSync();
      final item = (await s.listTrash()).single;
      expect(item.pageCount, 1);
      expect(item.canRestore, isTrue);
      final back = await s.restoreFromTrash(item.id);
      expect((await s.listPages(back.id)).length, 1);
    });

    test('deleting a linked book unlinks it and never touches the folder',
        () async {
      final s = await openStore();
      final src = Directory(p.join(tmp.path, 'ext', 'Mine'))
        ..createSync(recursive: true);
      File(p.join(src.path, 'a-001.txt')).writeAsStringSync('keep');
      final b = (await s.importFolder(src.path, mode: ImportMode.link)).single;
      await s.deleteBook(b.id);
      expect(await s.listBooks(), isEmpty);
      expect(await s.listTrash(), isEmpty);
      expect(File(p.join(src.path, 'a-001.txt')).readAsStringSync(), 'keep');
    });
  });
}
