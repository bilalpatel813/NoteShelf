// Integrity checker + repair tests. Real temp directories through IoBackend.
//
// NOTE: tests that corrupt files on disk keep using the SAME store instance
// afterwards. A freshly opened store would run its start-up refresh and quietly
// heal the book before the checker looked at it.
import 'dart:convert';
import 'dart:io';

import 'package:booknotes/core/contracts/contracts.dart';
import 'package:booknotes/core/models/book.dart';
import 'package:booknotes/data/storage/book_store.dart';
import 'package:booknotes/data/storage/integrity_models.dart';
import 'package:booknotes/data/storage/io_backend.dart';
import 'package:booknotes/data/storage/library_integrity.dart';
import 'package:booknotes/data/storage/storage_backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/fault_backend.dart';

void main() {
  late Directory tmp;
  final stores = <BookStore>[];

  Future<BookStore> openStore({StorageBackend? backend}) async {
    final s = BookStore(
      backend: backend ?? const IoBackend(),
      libraryRoot: p.join(tmp.path, 'BookNotes'),
    );
    stores.add(s);
    await s.ready;
    return s;
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('noteshelf_p3_integrity_');
  });

  tearDown(() async {
    for (final s in stores) {
      await s.flush();
      await s.dispose();
    }
    stores.clear();
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  Future<(BookStore, Book)> twoPageBook() async {
    final s = await openStore();
    final b = await s.createBook(const NewBookRequest(title: 'Physics'));
    await s.createPage(b.id, heading: 'Force');
    await s.flush();
    return (s, b);
  }

  Map<String, Object?> readMeta(Book b) => Map<String, Object?>.from(
        jsonDecode(
                File(p.join(b.folderRef, 'booknotes.json')).readAsStringSync())
            as Map,
      );

  void writeMeta(Book b, Map<String, Object?> m) => File(
        p.join(b.folderRef, 'booknotes.json'),
      ).writeAsStringSync(jsonEncode(m));

  Set<IntegrityCode> codes(IntegrityReport r) =>
      r.issues.map((i) => i.code).toSet();

  List<String> listing(Book b) =>
      Directory(b.folderRef).listSync().map((e) => p.basename(e.path)).toList()
        ..sort();

  group('checker', () {
    test('a healthy library reports nothing', () async {
      final (s, _) = await twoPageBook();
      final r = await IntegrityChecker(s).checkLibrary();
      expect(r.issues, isEmpty);
      expect(r.isHealthy, isTrue);
      expect(r.booksChecked, 1);
    });

    test('missing page file: error, repairable, nothing modified', () async {
      final (s, b) = await twoPageBook();
      File(p.join(b.folderRef, 'Force-002.txt')).deleteSync();
      final before = listing(b);
      final metaBefore =
          File(p.join(b.folderRef, 'booknotes.json')).readAsStringSync();

      final r = await IntegrityChecker(s).checkLibrary();
      final i = r.issues.single;
      expect(i.code, IntegrityCode.pageFileMissing);
      expect(i.severity, IssueSeverity.error);
      expect(i.repairable, isTrue);
      expect(i.bookId, b.id);
      expect(i.subject, 'Force-002.txt');

      expect(listing(b), before); // check is read-only
      expect(
        File(p.join(b.folderRef, 'booknotes.json')).readAsStringSync(),
        metaBefore,
      );
    });

    test('orphan TXT file is reported, not deleted', () async {
      final (s, b) = await twoPageBook();
      File(p.join(b.folderRef, 'Extra-009.txt')).writeAsStringSync('mine');
      final r = await IntegrityChecker(s).checkBook(b.id);
      expect(codes(r), {IntegrityCode.orphanPageFile});
      expect(File(p.join(b.folderRef, 'Extra-009.txt')).readAsStringSync(),
          'mine');
    });

    test('corrupt metadata: error, and the checker writes no .corrupt copy',
        () async {
      final (s, b) = await twoPageBook();
      File(p.join(b.folderRef, 'booknotes.json')).writeAsStringSync('{ nope');
      final r = await IntegrityChecker(s).checkBook(b.id);
      expect(codes(r), contains(IntegrityCode.metadataCorrupt));
      expect(listing(b).any((n) => n.contains('.corrupt-')), isFalse);
      expect(
        File(p.join(b.folderRef, 'booknotes.json')).readAsStringSync(),
        '{ nope',
      );
    });

    test('missing metadata is reported as repairable', () async {
      final (s, b) = await twoPageBook();
      File(p.join(b.folderRef, 'booknotes.json')).deleteSync();
      final r = await IntegrityChecker(s).checkBook(b.id);
      expect(codes(r), {IntegrityCode.metadataMissing});
      expect(r.issues.single.repairable, isTrue);
    });

    test('duplicate page ids', () async {
      final (s, b) = await twoPageBook();
      final m = readMeta(b);
      final pages = (m['pages']! as List).cast<Map>();
      pages[1]['id'] = pages[0]['id'];
      writeMeta(b, m);
      final r = await IntegrityChecker(s).checkBook(b.id);
      expect(codes(r), contains(IntegrityCode.duplicatePageId));
    });

    test('duplicate page file references', () async {
      final (s, b) = await twoPageBook();
      final m = readMeta(b);
      final pages = (m['pages']! as List).cast<Map>();
      pages[1]['file'] = pages[0]['file'];
      writeMeta(b, m);
      final r = await IntegrityChecker(s).checkBook(b.id);
      expect(codes(r), contains(IntegrityCode.duplicatePageFile));
    });

    test('incorrect page numbering is an info note, repairable', () async {
      final (s, b) = await twoPageBook();
      File(p.join(b.folderRef, 'Force-002.txt'))
          .renameSync(p.join(b.folderRef, 'Force-007.txt'));
      final m = readMeta(b);
      ((m['pages']! as List)[1] as Map)['file'] = 'Force-007.txt';
      writeMeta(b, m);
      final r = await IntegrityChecker(s).checkBook(b.id);
      expect(codes(r), {IntegrityCode.pageNameOutOfSequence});
      expect(r.issues.single.severity, IssueSeverity.info);
      expect(r.issues.single.repair, RepairKind.normalizeNames);
    });

    test('invalid page reference (path escape) is reported', () async {
      final (s, b) = await twoPageBook();
      final m = readMeta(b);
      ((m['pages']! as List)[1] as Map)['file'] = '../evil.txt';
      writeMeta(b, m);
      final r = await IntegrityChecker(s).checkBook(b.id);
      expect(codes(r), contains(IntegrityCode.invalidPageReference));
    });

    test('missing cover image', () async {
      final (s, b) = await twoPageBook();
      final m = readMeta(b);
      (m['cover']! as Map)['imagePath'] = 'cover.png';
      writeMeta(b, m);
      final r = await IntegrityChecker(s).checkBook(b.id);
      expect(codes(r), {IntegrityCode.coverMissing});
      expect(r.issues.single.repair, RepairKind.clearMissingCover);
    });

    test('newer schema is reported and is not repairable', () async {
      final (s, b) = await twoPageBook();
      final m = readMeta(b)..['schemaVersion'] = currentSchemaPlusOne();
      writeMeta(b, m);
      final r = await IntegrityChecker(s).checkBook(b.id);
      final i = r.issues.firstWhere(
        (x) => x.code == IntegrityCode.metadataNewerSchema,
      );
      expect(i.repairable, isFalse);
    });

    test('leftover temp file and unexpected file', () async {
      final (s, b) = await twoPageBook();
      File(p.join(b.folderRef, 'Page-001.txt.bntmp')).writeAsStringSync('new');
      File(p.join(b.folderRef, 'notes.docx')).writeAsStringSync('x');
      File(p.join(b.folderRef, '.hidden')).writeAsStringSync('x');
      final r = await IntegrityChecker(s).checkBook(b.id);
      expect(codes(r), {
        IntegrityCode.strayTempFile,
        IntegrityCode.unexpectedFile,
      });
      expect(
        r.issues
            .firstWhere((i) => i.code == IntegrityCode.unexpectedFile)
            .subject,
        'notes.docx',
      );
    });

    test('broken linked folder references', () async {
      final src = Directory(p.join(tmp.path, 'ext', 'Linked'))
        ..createSync(recursive: true);
      File(p.join(src.path, 'a-001.txt')).writeAsStringSync('a');
      final fault = FaultInjectingBackend(const IoBackend());
      final s = await openStore(backend: fault);
      final b = (await s.importFolder(src.path, mode: ImportMode.link)).single;

      fault.denied.add(src.path);
      var r = await IntegrityChecker(s).checkBook(b.id);
      expect(codes(r), {IntegrityCode.linkedPermissionLost});
      expect(r.issues.single.repairable, isFalse);

      fault.denied.clear();
      src.deleteSync(recursive: true);
      r = await IntegrityChecker(s).checkBook(b.id);
      expect(codes(r), {IntegrityCode.linkedFolderMissing});
      expect(r.issues.single.severity, IssueSeverity.error);
    });

    test('unregistered folders in Books/ are reported', () async {
      final s = await openStore();
      final d = Directory(p.join(s.booksRoot, 'Dropped'))..createSync();
      File(p.join(d.path, 'a-001.txt')).writeAsStringSync('a');
      final r = await IntegrityChecker(s).checkLibrary();
      expect(codes(r), {IntegrityCode.unregisteredFolder});
      expect(r.issues.single.bookId, isNull);
    });

    test('cancellation stops the check', () async {
      final (s, _) = await twoPageBook();
      await expectLater(
        IntegrityChecker(s).checkLibrary(isCancelled: () => true),
        throwsA(isA<OperationCancelled>()),
      );
    });
  });

  group('repair plan', () {
    test('only repairable issues become steps; duplicates are merged', () {
      const a = IntegrityIssue(
        code: IntegrityCode.orphanPageFile,
        message: 'x',
        bookId: 'b',
        subject: 'a.txt',
      );
      const b = IntegrityIssue(
        code: IntegrityCode.pageFileMissing,
        message: 'y',
        bookId: 'b',
        subject: 'c.txt',
      );
      const c = IntegrityIssue(
        code: IntegrityCode.metadataNewerSchema,
        message: 'z',
        bookId: 'b',
      );
      final plan = RepairPlan.fromIssues([a, b, c]);
      expect(plan.steps.length, 1);
      expect(plan.steps.single.kind, RepairKind.resyncBook);
      expect(plan.steps.single.issueIds.length, 2);
      expect(plan.removesReferences, isTrue);
      expect(RepairPlan.fromIssues([c]).isEmpty, isTrue);
      expect(
        RepairPlan.fromIssues([a, b], onlyIssueIds: {a.id}).removesReferences,
        isFalse,
      );
    });
  });
}

int currentSchemaPlusOne() => 99;
