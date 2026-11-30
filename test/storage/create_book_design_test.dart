// New-book creation persistence: what the wizard hands to createBook must be
// stored in one step (theme, cover design, colour, artwork, first page).
import 'dart:convert';
import 'dart:io';

import 'package:booknotes/core/contracts/contracts.dart';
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
    tmp = await Directory.systemTemp.createTemp('noteshelf_create_');
    root = p.join(tmp.path, 'library');
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  final design = BookDesign.preset(BookTheme.medieval).copyWith(
    subtitle: 'Volume I',
    author: 'Ada',
    icon: CoverIcon.moon,
    decoration: CoverDecoration.frame,
    texture: BookTexture.ruled,
    bookmark: true,
  );

  test('theme, cover design, colour and first page persist across restart',
      () async {
    var s = await TxtStorage.open(libraryRoot: root);
    final created = await s.books.createBook(
      NewBookRequest(
        title: 'Atlas',
        subject: 'Maps',
        coverColorValue: 0xFF68432F,
        design: design,
      ),
    );
    expect(created.pageCount, 1);
    expect(created.cover.design!.toJson(), design.toJson());

    final page = await s.pages.readPage(created.id, 1);
    expect(page, isNotNull);
    expect(page!.content, isEmpty);

    final meta = jsonDecode(
      File(p.join(created.folderRef, metaFileName)).readAsStringSync(),
    ) as Map<String, Object?>;
    expect((meta['cover'] as Map)['design'], design.toJson());

    await s.store.flush();
    s = await TxtStorage.open(libraryRoot: root);
    final again = (await s.books.listBooks()).single;
    expect(again.id, created.id);
    expect(again.subject, 'Maps');
    expect(again.cover.colorValue, 0xFF68432F);
    expect(again.cover.design!.toJson(), design.toJson());
    expect(again.pageCount, 1);
  });

  test('cover artwork chosen in the wizard is imported into the book',
      () async {
    final s = await TxtStorage.open(libraryRoot: root);
    final art = File(p.join(tmp.path, 'cover.png'))
      ..writeAsBytesSync([9, 8, 7]);
    final book = await s.books.createBook(
      NewBookRequest(title: 'Art', coverImagePath: art.path, design: design),
    );
    expect(book.cover.imagePath, isNotNull);
    expect(p.isWithin(book.folderRef, book.cover.imagePath!), isTrue);
    expect(File(book.cover.imagePath!).readAsBytesSync(), [9, 8, 7]);
  });

  test('requests without a design still create a legacy book', () async {
    final s = await TxtStorage.open(libraryRoot: root);
    final book = await s.books.createBook(const NewBookRequest(title: 'Old'));
    expect(book.cover.design, isNull);
    expect(book.pageCount, 1);
  });

  test('blank title is rejected and nothing is created', () async {
    final s = await TxtStorage.open(libraryRoot: root);
    await expectLater(
      s.books.createBook(const NewBookRequest(title: '   ')),
      throwsA(isA<StorageException>()),
    );
    expect(await s.books.listBooks(), isEmpty);
    expect(Directory(s.store.booksRoot).listSync(), isEmpty);
  });

  test('a storage failure during creation leaves no half-made book', () async {
    final fault = FaultInjectingBackend(const IoBackend());
    final store = BookStore(backend: fault, libraryRoot: root);
    await store.ready;
    fault.hook = (op, ref, name) {
      if (op == 'writeBytes' && name == metaFileName) {
        throw const StorageException(StorageErrorKind.io, 'disk full (test)');
      }
    };
    await expectLater(
      store.createBook(NewBookRequest(title: 'Fails', design: design)),
      throwsA(isA<StorageException>()),
    );
    expect(await store.listBooks(), isEmpty);
    expect(Directory(store.booksRoot).listSync(), isEmpty);

    // The same request succeeds once the fault is gone: input is reusable.
    fault.hook = null;
    final ok =
        await store.createBook(NewBookRequest(title: 'Fails', design: design));
    expect(ok.cover.design!.theme, BookTheme.medieval);
    await store.dispose();
  });
}
