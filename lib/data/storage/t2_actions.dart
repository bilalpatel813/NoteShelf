/// T2 - New Book / Import Folder flows (+ export/import/reconnect helpers).
///
/// openBook is NOT implemented here: it is forwarded to the reader navigation
/// (T3's openReader) that main.dart passes in.
library;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/contracts/contracts.dart';
import '../../core/models/book.dart';
import '../../features/bookshelf/bookshelf_providers.dart';
import '../../features/bookshelf/new_book_wizard.dart';
import 'book_store.dart';
import 'storage_backend.dart';
import 'txt_repositories.dart';

/// Typed access to the T2 repositories from any provider/widget.
final txtBookRepositoryProvider = Provider<TxtBookRepository>((ref) {
  final r = ref.watch(bookRepositoryProvider);
  if (r is TxtBookRepository) return r;
  throw StateError(
    'bookRepositoryProvider must be overridden with TxtBookRepository',
  );
});

/// Extra storage API (rename heading, move page, fonts, relink, export...).
final bookStoreProvider = Provider<BookStore>(
  (ref) => ref.watch(txtBookRepositoryProvider).store,
);

/// User-facing text for a storage failure.
String describeStorageError(Object e) {
  if (e is! StorageException) return 'Something went wrong: $e';
  switch (e.kind) {
    case StorageErrorKind.permissionDenied:
      return 'BookNotes no longer has permission to use this folder. '
          'Reconnect it by choosing the folder again, or import it as a copy.';
    case StorageErrorKind.notFound:
      return 'The folder or file could not be found. It may have been moved or deleted.';
    case StorageErrorKind.alreadyExists:
      return 'A file with that name already exists, so nothing was overwritten.';
    case StorageErrorKind.conflict:
      return 'This page was changed outside BookNotes. Reload it before saving, '
          'or save anyway to replace the other version.';
    case StorageErrorKind.invalidData:
    case StorageErrorKind.invalidName:
    case StorageErrorKind.unsupported:
    case StorageErrorKind.io:
      return e.message;
  }
}

/// Subjects offered as quick picks in the new-book wizard: the most used ones
/// in the library (case-insensitive), or a few sensible defaults.
List<String> suggestedSubjects(Iterable<Book> books, {int limit = 6}) {
  final counts = <String, int>{};
  final display = <String, String>{};
  for (final b in books) {
    final s = b.subject.trim();
    if (s.isEmpty) continue;
    final key = s.toLowerCase();
    counts[key] = (counts[key] ?? 0) + 1;
    display.putIfAbsent(key, () => s);
  }
  if (counts.isEmpty) return const ['General', 'Notes', 'Study', 'Journal'];
  final keys = counts.keys.toList()
    ..sort((a, b) {
      final byCount = counts[b]!.compareTo(counts[a]!);
      return byCount != 0 ? byCount : a.compareTo(b);
    });
  return [for (final k in keys.take(limit)) display[k]!];
}

class T2Actions implements BookshelfActions {
  T2Actions(
    this._ref, {
    required Future<void> Function(BuildContext, Book) openBook,
  }) : _openBook = openBook;

  final Ref _ref;
  final Future<void> Function(BuildContext, Book) _openBook;

  TxtBookRepository get _repo => _ref.read(txtBookRepositoryProvider);

  // ---------------------------------------------------------------- shelf hooks

  /// Opens the guided wizard. Nothing is stored until its final "Create book";
  /// a failure keeps the wizard (and every entry) open so the user can retry.
  @override
  Future<void> newBook(BuildContext context) async {
    var subjects = const <String>[];
    try {
      subjects = suggestedSubjects(await _repo.listBooks());
    } catch (_) {
      // suggestions are optional
    }
    if (!context.mounted) return;
    final book = await showNewBookWizard(
      context,
      onCreate: _repo.createBook,
      pickImage: _repo.platform?.pickCoverImage,
      pickFolder: _repo.platform == null ? null : _pickBookFolder,
      subjectSuggestions: subjects,
      describeError: describeStorageError,
    );
    if (book == null || !context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Created "${book.title}"'),
        action: SnackBarAction(
          label: 'Open',
          onPressed: () {
            if (context.mounted) openBook(context, book);
          },
        ),
      ),
    );
  }

  @override
  Future<void> importFolder(BuildContext context) async {
    final platform = _repo.platform;
    if (platform == null) {
      throw StateError('TxtBookRepository has no StoragePlatform');
    }
    String? ref;
    await _guarded(context, () async => ref = await platform.pickFolder());
    final picked = ref;
    if (picked == null || !context.mounted) return;
    final mode = await showDialog<ImportMode>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('Import folder'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, ImportMode.copy),
            child: const ListTile(
              title: Text('Copy into BookNotes'),
              subtitle: Text(
                'Safe and always available. The original folder is left alone.',
              ),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, ImportMode.link),
            child: const ListTile(
              title: Text('Use the folder where it is'),
              subtitle: Text(
                'Edits are saved straight into that folder. '
                'Needs permission to read and write it.',
              ),
            ),
          ),
        ],
      ),
    );
    if (mode == null || !context.mounted) return;
    await _guarded(context, () async {
      final books = await _repo.importFolder(picked, mode: mode);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              books.length == 1
                  ? 'Imported "${books.first.title}"'
                  : 'Imported ${books.length} books',
            ),
          ),
        );
      }
    });
  }

  @override
  Future<void> openBook(BuildContext context, Book book) =>
      _guarded(context, () => _openBook(context, book));

  // ---------------------------------------------------------------- extra flows

  /// Export as a ZIP chosen via the system "save as" dialog.
  Future<void> exportBookAsZip(BuildContext context, Book book) async {
    final platform = _repo.platform!;
    final target = await platform.pickZipSaveTarget(
      '${sanitizeFileStem(book.title)}.zip',
    );
    if (target == null || !context.mounted) return;
    await _guarded(context, () async {
      await _repo.transfer.exportZipTo(
        book.id,
        target,
        overwrite: true,
      ); // OS confirmed
      if (context.mounted) _snack(context, 'Exported "${book.title}" as ZIP');
    });
  }

  /// Export as a plain folder (a new sub-folder is created; nothing is overwritten).
  Future<void> exportBookAsFolder(BuildContext context, Book book) async {
    final platform = _repo.platform!;
    final parent = await platform.pickFolder();
    if (parent == null || !context.mounted) return;
    await _guarded(context, () async {
      await _repo.transfer.exportFolder(book.id, parent);
      if (context.mounted) {
        _snack(context, 'Exported "${book.title}" to a folder');
      }
    });
  }

  Future<void> importZip(BuildContext context) async {
    final platform = _repo.platform!;
    final doc = await platform.pickZipToImport();
    if (doc == null || !context.mounted) return;
    await _guarded(context, () async {
      final book = await _repo.transfer.importZipFrom(doc);
      if (context.mounted) _snack(context, 'Imported "${book.title}"');
    });
  }

  /// For a linked book whose folder permission was revoked / moved: lets the
  /// user pick the folder again. Returns true when the book is reachable again.
  Future<bool> reconnectBook(BuildContext context, Book book) async {
    final platform = _repo.platform!;
    final ref = await platform.pickFolder();
    if (ref == null || !context.mounted) return false;
    var ok = false;
    await _guarded(context, () async {
      await _repo.store.relinkBook(book.id, ref);
      ok = true;
      if (context.mounted) _snack(context, 'Reconnected "${book.title}"');
    });
    return ok;
  }

  // ---------------------------------------------------------------- location

  /// Folder picker for "where should this book be stored". Validates the pick
  /// (permission, writability) BEFORE returning it, so a denied or unusable
  /// folder is reported at once and never silently replaced by another place.
  /// Returns null when the user cancels; throws a [StorageException] otherwise.
  Future<PickedFolder?> _pickBookFolder() async {
    final platform = _repo.platform!;
    final ref = await platform.pickFolder();
    if (ref == null) return null;
    await _repo.store.validateBookDestination(ref);
    final label = await _repo.store.backend.displayName(ref);
    return PickedFolder(ref: ref, label: label);
  }

  /// "Change storage location": pick a folder (or move back into app
  /// storage), confirm, then run the store's verified relocation.
  Future<void> changeBookLocation(BuildContext context, Book book) async {
    final store = _repo.store;
    final current = await store.locationLabel(book.id);
    final linked =
        (await store.locations()).any((l) => l.book.id == book.id && l.linked);
    if (!context.mounted) return;
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('Change storage location'),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
            child: Text('Currently stored in: $current'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, 'folder'),
            child: const ListTile(
              leading: Icon(Icons.folder_open),
              title: Text('Choose a folder…'),
              subtitle: Text(
                'The book is copied there and checked before anything changes.',
              ),
            ),
          ),
          if (linked)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, 'internal'),
              child: const ListTile(
                leading: Icon(Icons.phone_android),
                title: Text('Move into app storage'),
              ),
            ),
        ],
      ),
    );
    if (choice == null || !context.mounted) return;

    String? destRef;
    String destLabel = 'app storage';
    if (choice == 'folder') {
      PickedFolder? picked;
      await _guarded(context, () async => picked = await _pickBookFolder());
      final f = picked;
      if (f == null || !context.mounted) return;
      destRef = f.ref;
      destLabel = f.label;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Move this book?'),
        content: Text(
          '"${book.title}" will be copied to $destLabel and verified. '
          'Your current copy stays in place until the new one is confirmed'
          '${linked ? '' : ', then goes to Trash'}.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Move'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    await _guarded(context, () async {
      final r = await store.relocateBook(book.id, destParentRef: destRef);
      if (!context.mounted) return;
      final extra = r.cleanupMessage == null ? '' : ' ${r.cleanupMessage}';
      _snack(context, 'Moved "${book.title}" to $destLabel.$extra');
    });
  }

  // ---------------------------------------------------------------- helpers

  void _snack(BuildContext context, String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> _guarded(
    BuildContext context,
    Future<void> Function() body,
  ) async {
    try {
      await body();
    } catch (e) {
      if (!context.mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Could not complete that'),
          content: Text(describeStorageError(e)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('OK'),
            ),
          ],
        ),
      );
    }
  }
}
