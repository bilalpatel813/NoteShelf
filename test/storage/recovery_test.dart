// Recovery, repair and metadata-migration tests (real temp directories).
import 'dart:convert';
import 'dart:io';

import 'package:booknotes/core/contracts/contracts.dart';
import 'package:booknotes/core/models/book.dart';
import 'package:booknotes/data/storage/book_store.dart';
import 'package:booknotes/data/storage/integrity_models.dart';
import 'package:booknotes/data/storage/io_backend.dart';
import 'package:booknotes/data/storage/library_integrity.dart';
import 'package:booknotes/data/storage/metadata_schema.dart';
import 'package:booknotes/data/storage/recovery_log.dart';
import 'package:booknotes/data/storage/storage_backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tmp;
  final stores = <BookStore>[];

  Future<BookStore> openStore() async {
    final s = BookStore(
      backend: const IoBackend(),
      libraryRoot: p.join(tmp.path, 'BookNotes'),
    );
    stores.add(s);
    await s.ready;
    return s;
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('noteshelf_p3_recovery_');
  });

  tearDown(() async {
    for (final s in stores) {
      await s.flush();
      await s.dispose();
    }
    stores.clear();
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  Future<(BookStore, Book)> bookWithText() async {
    final s = await openStore();
    final b = await s.createBook(const NewBookRequest(title: 'Physics'));
    await s.createPage(b.id, heading: 'Force');
    final pages = await s.listPages(b.id);
    await s.writePage(pages[0].copyWith(content: 'page one text'));
    await s.writePage(pages[1].copyWith(content: 'page two text'));
    await s.flush();
    return (s, b);
  }

  String text(Book b, String name) =>
      File(p.join(b.folderRef, name)).readAsStringSync();
  File meta(Book b) => File(p.join(b.folderRef, 'booknotes.json'));
  Map<String, Object?> readMeta(Book b) =>
      Map<String, Object?>.from(jsonDecode(meta(b).readAsStringSync()) as Map);

  Future<RepairResult> repairAll(BookStore s) async {
    final report = await IntegrityChecker(s).checkLibrary();
    return s.applyRepairPlan(RepairPlan.fromIssues(report.issues));
  }

  group('repair', () {
    test('missing page reference: only the list entry is dropped; idempotent',
        () async {
      final (s, b) = await bookWithText();
      File(p.join(b.folderRef, 'Force-002.txt')).deleteSync();

      final res = await repairAll(s);
      expect(res.allSucceeded, isTrue);
      expect((await s.pageInfos(b.id)).map((i) => i.heading), ['Page']);
      expect(text(b, 'Page-001.txt'), 'page one text');

      // second run: nothing left to do, nothing changes
      expect((await IntegrityChecker(s).checkLibrary()).issues, isEmpty);
      final again = await repairAll(s);
      expect(again.outcomes, isEmpty);
    });

    test('orphan file is adopted without touching its content', () async {
      final (s, b) = await bookWithText();
      File(p.join(b.folderRef, 'Extra-009.txt')).writeAsStringSync('mine');
      final res = await repairAll(s);
      expect(res.allSucceeded, isTrue);
      final pages = await s.listPages(b.id, withContent: true);
      expect(pages.length, 3);
      expect(pages.map((x) => x.content), contains('mine'));
      expect(pages.first.content, 'page one text');
    });

    test('corrupt metadata: copy kept, pages and text preserved, no data lost',
        () async {
      final (s, b) = await bookWithText();
      meta(b).writeAsStringSync('{ broken');

      final res = await repairAll(s);
      expect(res.allSucceeded, isTrue);

      final copies = Directory(b.folderRef)
          .listSync()
          .where((e) => p.basename(e.path).contains('booknotes.json.corrupt-'))
          .toList();
      expect(copies.length, 1);
      expect(File(copies.single.path).readAsStringSync(), '{ broken');

      expect(readMeta(b)['schemaVersion'], currentMetaSchema);
      expect(text(b, 'Page-001.txt'), 'page one text');
      expect(text(b, 'Force-002.txt'), 'page two text');
      expect(
          (await s.pageInfos(b.id)).map((i) => i.heading), ['Page', 'Force']);
      expect(
        s.recoveryEvents.any((e) => e.kind == RecoveryKind.metadataRebuilt),
        isTrue,
      );
    });

    test('missing metadata is rebuilt from the TXT files', () async {
      final (s, b) = await bookWithText();
      meta(b).deleteSync();
      final res = await repairAll(s);
      expect(res.allSucceeded, isTrue);
      expect(meta(b).existsSync(), isTrue);
      expect((await s.listPages(b.id)).length, 2);
    });

    test('leftover temp: identical copy is removed', () async {
      final (s, b) = await bookWithText();
      File(p.join(b.folderRef, 'Page-001.txt.bntmp'))
          .writeAsStringSync('page one text');
      final res = await repairAll(s);
      expect(res.allSucceeded, isTrue);
      expect(File(p.join(b.folderRef, 'Page-001.txt.bntmp')).existsSync(),
          isFalse);
      expect(text(b, 'Page-001.txt'), 'page one text');
    });

    test('leftover temp with different text is kept as an extra page',
        () async {
      final (s, b) = await bookWithText();
      File(p.join(b.folderRef, 'Page-001.txt.bntmp'))
          .writeAsStringSync('unsaved newer text');
      final res = await repairAll(s);
      expect(res.allSucceeded, isTrue);
      // the real page is untouched
      expect(text(b, 'Page-001.txt'), 'page one text');
      final pages = await s.listPages(b.id, withContent: true);
      expect(pages.length, 3);
      expect(pages.map((x) => x.content), contains('unsaved newer text'));
      expect(
        Directory(b.folderRef).listSync().any((e) => e.path.endsWith('.bntmp')),
        isFalse,
      );
    });

    test('leftover temp whose target vanished is restored under its name',
        () async {
      final (s, b) = await bookWithText();
      File(p.join(b.folderRef, 'Force-002.txt')).deleteSync();
      File(p.join(b.folderRef, 'Force-002.txt.bntmp'))
          .writeAsStringSync('rescued');
      final res = await repairAll(s);
      expect(res.allSucceeded, isTrue);
      expect(text(b, 'Force-002.txt'), 'rescued');
      expect(
          (await s.pageInfos(b.id)).map((i) => i.heading), ['Page', 'Force']);
    });

    test('missing cover reference is cleared', () async {
      final (s, b) = await bookWithText();
      final m = readMeta(b);
      (m['cover']! as Map)['imagePath'] = 'cover.png';
      meta(b).writeAsStringSync(jsonEncode(m));
      final res = await repairAll(s);
      expect(res.allSucceeded, isTrue);
      expect(((readMeta(b)['cover']) as Map)['imagePath'], isNull);
    });

    test('unregistered folder is adopted by the repair step', () async {
      final s = await openStore();
      final d = Directory(p.join(s.booksRoot, 'Dropped'))..createSync();
      File(p.join(d.path, 'a-001.txt')).writeAsStringSync('a');
      final res = await repairAll(s);
      expect(res.allSucceeded, isTrue);
      expect((await s.listBooks()).single.title, 'Dropped');
      expect(File(p.join(d.path, 'a-001.txt')).readAsStringSync(), 'a');
    });

    test('a valid book is never changed by a repair run', () async {
      final (s, b) = await bookWithText();
      final before = meta(b).readAsStringSync();
      final res = await s.applyRepairPlan(
        const RepairPlan([
          RepairStep(
            kind: RepairKind.clearMissingCover,
            description: 'x',
          ),
        ]),
      );
      // a step without a book id fails cleanly instead of touching anything
      expect(res.allSucceeded, isFalse);
      expect(meta(b).readAsStringSync(), before);
    });
  });

  group('metadata versioning', () {
    test('legacy metadata is migrated once, original kept, content preserved',
        () async {
      final (s1, b) = await bookWithText();
      await s1.flush();
      final m = readMeta(b)..remove('schemaVersion');
      final legacy = jsonEncode(m);
      meta(b).writeAsStringSync(legacy);

      final s2 = await openStore();
      expect((await s2.pageInfos(b.id)).length, 2);
      await s2.flush();

      expect(readMeta(b)['schemaVersion'], currentMetaSchema);
      final bak = File(p.join(b.folderRef, '.booknotes.json.v0.bak'));
      expect(bak.existsSync(), isTrue);
      expect(bak.readAsStringSync(), legacy);
      expect(text(b, 'Page-001.txt'), 'page one text');
      expect(
        s2.recoveryEvents.any((e) => e.kind == RecoveryKind.metadataMigrated),
        isTrue,
      );

      // already current: no new migration event on a further start
      final s3 = await openStore();
      await s3.pageInfos(b.id);
      expect(
        s3.recoveryEvents
            .where((e) => e.kind == RecoveryKind.metadataMigrated)
            .length,
        1, // only the persisted one from before
      );
    });

    test('recovery events persist across restarts', () async {
      final (s, b) = await bookWithText();
      meta(b).writeAsStringSync('{ broken');
      await repairAll(s);
      await s.flush();
      final s2 = await openStore();
      expect(
        s2.recoveryEvents.any((e) => e.kind == RecoveryKind.metadataRebuilt),
        isTrue,
      );
      expect(
          File(p.join(tmp.path, 'BookNotes', 'recovery-log.json')).existsSync(),
          isTrue);
    });

    test(
        'newer schema: never rewritten, structure edits refused, text editable',
        () async {
      final (s, b) = await bookWithText();
      final m = readMeta(b)
        ..['schemaVersion'] = currentMetaSchema + 5
        ..['brandNewField'] = {'x': 1};
      final original = jsonEncode(m);
      meta(b).writeAsStringSync(original);

      final s2 = await openStore();
      final infos = await s2.pageInfos(b.id); // read works
      expect(infos.length, 2);
      await s2.flush();
      expect(meta(b).readAsStringSync(), original); // untouched

      await expectLater(
        s2.createPage(b.id),
        throwsA(
          isA<StorageException>().having(
            (e) => e.kind,
            'kind',
            StorageErrorKind.unsupported,
          ),
        ),
      );
      await expectLater(
          s2.deletePage(b.id, 1), throwsA(isA<StorageException>()));
      await expectLater(
          s2.movePage(b.id, 1, 2), throwsA(isA<StorageException>()));
      await expectLater(
        s2.renamePage(b.id, 1, 'New'),
        throwsA(isA<StorageException>()),
      );

      // page text is still editable and no file was renamed
      final pages = await s2.listPages(b.id);
      await s2.writePage(pages[0].copyWith(content: 'edited'));
      expect(text(b, 'Page-001.txt'), 'edited');
      expect(meta(b).readAsStringSync(), original);

      // opening the book records the position without touching the file
      await s2.markOpened(b.id, page: 2);
      expect(meta(b).readAsStringSync(), original);
    });

    test('unknown fields in the current schema survive a rewrite', () async {
      final (s, b) = await bookWithText();
      final m = readMeta(b)..['futureNote'] = 'keep me';
      meta(b).writeAsStringSync(jsonEncode(m));

      final s2 = await openStore();
      await s2.renamePage(b.id, 1, 'Intro'); // rewrites booknotes.json
      expect(readMeta(b)['futureNote'], 'keep me');
      expect(readMeta(b)['schemaVersion'], currentMetaSchema);
    });

    test('registry from a newer version is backed up', () async {
      final (s, _) = await bookWithText();
      await s.flush();
      final reg = File(p.join(tmp.path, 'BookNotes', 'library.json'));
      final j = jsonDecode(reg.readAsStringSync()) as Map<String, Object?>;
      j['version'] = 7;
      final text = jsonEncode(j);
      reg.writeAsStringSync(text);

      await openStore();
      final bak =
          File(p.join(tmp.path, 'BookNotes', 'library.json.newer-v7.bak'));
      expect(bak.existsSync(), isTrue);
      expect(bak.readAsStringSync(), text);
    });
  });
}
