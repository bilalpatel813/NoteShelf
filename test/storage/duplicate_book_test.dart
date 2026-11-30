// Duplicate-book tests against the real BookStore + IoBackend in temp
// directories (no plugins, no device). Run: flutter test test/storage
import 'dart:convert';
import 'dart:io';

import 'package:booknotes/core/contracts/contracts.dart';
import 'package:booknotes/core/models/book.dart';
import 'package:booknotes/core/models/book_copy.dart';
import 'package:booknotes/core/models/book_design.dart';
import 'package:booknotes/data/storage/book_store.dart';
import 'package:booknotes/data/storage/io_backend.dart';
import 'package:booknotes/data/storage/storage_backend.dart';
import 'package:booknotes/data/storage/txt_repositories.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/fault_backend.dart';

void main() {
  late Directory tmp;
  late String root;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('noteshelf_dup_');
    root = p.join(tmp.path, 'library');
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<Book> seed(TxtStorage s) async {
    final design = BookDesign.preset(BookTheme.diary)
        .copyWith(subtitle: 'Sub', author: 'Ada');
    final b = await s.books.createBook(
      NewBookRequest(
        title: 'Physics',
        subject: 'Science',
        coverColorValue: 0xFFB66B76,
        design: design,
      ),
    );
    await s.pages.createPage(b.id);
    await s.pages.createPage(b.id);
    for (final n in [1, 2, 3]) {
      final page = (await s.pages.readPage(b.id, n))!;
      await s.pages.writePage(page.copyWith(content: 'page $n original'));
    }
    await s.store.setFontSettings(
      b.id,
      const FontSettings(family: 'Lora', size: 22),
    );
    await s.books.markOpened(b.id, page: 2);
    return (await s.books.listBooks()).firstWhere((x) => x.id == b.id);
  }

  test('copyTitle numbers repeated copies case-insensitively', () {
    expect(copyTitle('Notes', const ['Notes']), 'Copy of Notes');
    expect(
      copyTitle('Notes', const ['Notes', 'copy of notes']),
      'Copy of Notes (2)',
    );
    expect(
      copyTitle('Notes', const ['Copy of Notes', 'Copy of Notes (2)']),
      'Copy of Notes (3)',
    );
  });

  test('duplicate is a separate book with copied pages, theme and cover',
      () async {
    final s = await TxtStorage.open(libraryRoot: root);
    final original = await seed(s);
    final copy = await s.books.duplicateBook(original.id);

    expect(copy.id, isNot(original.id));
    expect(copy.title, 'Copy of Physics');
    expect(copy.subject, 'Science');
    expect(copy.folderRef, isNot(original.folderRef));
    expect(copy.pageCount, 3);
    expect(copy.cover.colorValue, 0xFFB66B76);
    expect(copy.cover.design!.theme, BookTheme.diary);
    expect(copy.cover.design!.author, 'Ada');
    expect(copy.cover.design!.subtitle, 'Sub');
    // Not copied: reading position.
    expect(copy.lastOpenedAt, isNull);
    expect(copy.lastOpenedPage, 1);
    expect((await s.store.getFontSettings(copy.id)).family, 'Lora');

    // Page identities are new, so nothing is shared with the original.
    final a = (await s.store.pageInfos(original.id)).map((x) => x.id).toSet();
    final b = (await s.store.pageInfos(copy.id)).map((x) => x.id).toSet();
    expect(a.intersection(b), isEmpty);
    expect(b, hasLength(3));

    for (final n in [1, 2, 3]) {
      expect((await s.pages.readPage(copy.id, n))!.content, 'page $n original');
    }
  });

  test('editing the copy never changes the original, and vice versa', () async {
    final s = await TxtStorage.open(libraryRoot: root);
    final original = await seed(s);
    final copy = await s.books.duplicateBook(original.id);

    final cp = (await s.pages.readPage(copy.id, 1))!;
    await s.pages.writePage(cp.copyWith(content: 'changed copy'));
    expect(
        (await s.pages.readPage(original.id, 1))!.content, 'page 1 original');

    final op = (await s.pages.readPage(original.id, 2))!;
    await s.pages.writePage(op.copyWith(content: 'changed original'));
    expect((await s.pages.readPage(copy.id, 2))!.content, 'page 2 original');

    await s.pages.createPage(copy.id);
    expect(
        (await s.books.listBooks())
            .firstWhere((x) => x.id == original.id)
            .pageCount,
        3);
  });

  test('original is preserved and both books survive a restart', () async {
    var s = await TxtStorage.open(libraryRoot: root);
    final original = await seed(s);
    final copy = await s.books.duplicateBook(original.id);
    await s.store.flush();

    s = await TxtStorage.open(libraryRoot: root);
    final books = await s.books.listBooks();
    expect(books.map((b) => b.id), containsAll([original.id, copy.id]));
    final o = books.firstWhere((b) => b.id == original.id);
    final c = books.firstWhere((b) => b.id == copy.id);
    expect(o.title, 'Physics');
    expect(o.pageCount, 3);
    expect(c.title, 'Copy of Physics');
    expect(c.cover.design!.theme, BookTheme.diary);
    expect((await s.pages.readPage(c.id, 3))!.content, 'page 3 original');
  });

  test('repeated and concurrent duplicates get unique ids, titles, folders',
      () async {
    final s = await TxtStorage.open(libraryRoot: root);
    final original = await seed(s);
    final copies = await Future.wait([
      s.books.duplicateBook(original.id),
      s.books.duplicateBook(original.id),
    ]);
    final third = await s.books.duplicateBook(copies.first.id);
    final all = [original, ...copies, third];
    expect(all.map((b) => b.id).toSet(), hasLength(4));
    expect(all.map((b) => b.folderRef).toSet(), hasLength(4));
    expect(
      copies.map((b) => b.title).toSet(),
      {'Copy of Physics', 'Copy of Physics (2)'},
    );
    expect(third.title, startsWith('Copy of Copy of Physics'));
  });

  test('an explicit title is used (trimmed)', () async {
    final s = await TxtStorage.open(libraryRoot: root);
    final original = await seed(s);
    final copy = await s.books.duplicateBook(original.id, title: '  Optics ');
    expect(copy.title, 'Optics');
  });

  test('cover artwork is copied as an independent file', () async {
    final s = await TxtStorage.open(libraryRoot: root);
    final original = await seed(s);
    final art = File(p.join(tmp.path, 'art.png'))..writeAsBytesSync([1, 2, 3]);
    await s.books.updateBook(
      original.copyWith(
        cover: BookCoverRef(
          imagePath: art.path,
          colorValue: original.cover.colorValue,
          design: original.cover.design,
        ),
      ),
    );
    final withArt =
        (await s.books.listBooks()).firstWhere((b) => b.id == original.id);
    final copy = await s.books.duplicateBook(original.id);
    expect(copy.cover.imagePath, isNotNull);
    expect(copy.cover.imagePath, isNot(withArt.cover.imagePath));
    expect(File(copy.cover.imagePath!).readAsBytesSync(), [1, 2, 3]);
    File(withArt.cover.imagePath!).deleteSync();
    expect(File(copy.cover.imagePath!).existsSync(), isTrue);
  });

  test('stale metadata, backups and unknown keys are not carried over',
      () async {
    var s = await TxtStorage.open(libraryRoot: root);
    final original = await seed(s);
    await s.store.flush();
    final metaFile = File(p.join(original.folderRef, metaFileName));
    final meta =
        jsonDecode(metaFile.readAsStringSync()) as Map<String, Object?>;
    meta['futureThing'] = 42;
    metaFile.writeAsStringSync(jsonEncode(meta));
    File(p.join(original.folderRef, '.booknotes.json.v1.bak'))
        .writeAsStringSync('old');
    File(p.join(original.folderRef, 'booknotes.json.corrupt-1'))
        .writeAsStringSync('junk');

    s = await TxtStorage.open(libraryRoot: root);
    final copy = await s.books.duplicateBook(original.id);

    final names = Directory(copy.folderRef)
        .listSync()
        .map((e) => p.basename(e.path))
        .toList();
    expect(names, contains(metaFileName));
    expect(names.where((n) => n.contains('.bak') || n.contains('corrupt')),
        isEmpty);
    expect(names.where((n) => n.endsWith('.bntmp')), isEmpty);
    final copied = jsonDecode(
      File(p.join(copy.folderRef, metaFileName)).readAsStringSync(),
    ) as Map<String, Object?>;
    expect(copied['id'], copy.id);
    expect(copied.containsKey('futureThing'), isFalse);
  });

  test('unknown book id fails cleanly and creates nothing', () async {
    final s = await TxtStorage.open(libraryRoot: root);
    await seed(s);
    await expectLater(
      s.books.duplicateBook('nope'),
      throwsA(isA<StorageException>()),
    );
    expect(await s.books.listBooks(), hasLength(1));
    expect(Directory(s.store.booksRoot).listSync(), hasLength(1));
  });

  test('a failure half-way leaves no partial copy behind', () async {
    final fault = FaultInjectingBackend(const IoBackend());
    final store = BookStore(backend: fault, libraryRoot: root);
    await store.ready;
    final b = await store.createBook(const NewBookRequest(title: 'Physics'));
    await store.createPage(b.id);
    await store.createPage(b.id);
    fault.hook = (op, ref, name) {
      if (op == 'writeBytes' &&
          ref.contains('Copy of Physics') &&
          name != null &&
          name.contains('-002')) {
        throw const StorageException(StorageErrorKind.io, 'disk full (test)');
      }
    };
    await expectLater(
      store.duplicateBook(b.id),
      throwsA(isA<StorageException>()),
    );
    expect(await store.listBooks(), hasLength(1));
    expect(Directory(store.booksRoot).listSync(), hasLength(1));
    await store.dispose();
  });
}
