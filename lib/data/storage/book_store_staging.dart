part of 'book_store.dart';

/// One book as it is read for a library backup.
class BackupSource {
  const BackupSource({
    required this.book,
    required this.ref,
    required this.linked,
    required this.fileNames,
  });

  final Book book;
  final String ref;
  final bool linked;

  /// Page files, booknotes.json and the cover - never temp/corrupt/hidden files.
  final List<String> fileNames;
}

/// A book a backup could not include (e.g. an unavailable linked folder).
class SkippedBook {
  const SkippedBook({
    required this.bookId,
    required this.title,
    required this.reason,
  });

  final String bookId;
  final String title;
  final String reason;
}

class CommittedBook {
  const CommittedBook({
    required this.book,
    this.replacedBookId,
    this.replacedTrashId,
  });

  final Book book;

  /// Set when an existing book was replaced; it is in Trash under
  /// [replacedTrashId] and can be restored.
  final String? replacedBookId;
  final String? replacedTrashId;
}

/// Phase 3 - building blocks for staged imports and restores.
///
/// Files are first written into a hidden `Books/.restore-*` folder. The book
/// scan ignores dot-folders and start-up deletes leftovers, so a crash can
/// never leave a half-copied book in the library. Only a complete, verified
/// folder is renamed into place.
extension BookStoreStaging on BookStore {
  /// Runs [body] while holding the store lock, with every reachable book
  /// synced and listed. The files cannot change underneath [body], so the
  /// backup it builds is consistent.
  ///
  /// [body] must only use [BookStore.backend]; calling any other BookStore
  /// method from inside it would wait for the lock it is holding.
  Future<T> withLibrarySnapshot<T>(
    Future<T> Function(List<BackupSource> sources, List<SkippedBook> skipped)
        body,
  ) =>
      _lock.run(() async {
        final sources = <BackupSource>[];
        final skipped = <SkippedBook>[];
        for (final e in List.of(_entries)) {
          try {
            await backend.checkAccess(e.ref, write: false);
            await _sync(e);
            if (!e.metaNewer) {
              try {
                await _saveMeta(e);
              } on StorageException catch (x) {
                if (x.kind != StorageErrorKind.permissionDenied) rethrow;
              }
            }
            final names = <String>[for (final pg in e.pages) pg.fileName];
            if (await backend.stat(e.ref, metaFileName) != null) {
              names.add(metaFileName);
            }
            final c = e.coverName;
            if (c != null && await backend.stat(e.ref, c) != null) {
              names.add(c);
            }
            sources.add(
              BackupSource(
                book: e.book,
                ref: e.ref,
                linked: e.linked,
                fileNames: names,
              ),
            );
          } on StorageException catch (x) {
            skipped.add(
              SkippedBook(
                bookId: e.book.id,
                title: e.book.title,
                reason: x.message,
              ),
            );
          }
        }
        return body(sources, skipped);
      });

  /// Creates an empty hidden staging folder inside Books/.
  Future<String> createStagingFolder() => _lock.run(() async {
        final name = '$_stagingPrefix${_now().millisecondsSinceEpoch}-'
            '${_uuid.v4().substring(0, 8)}';
        return backend.createFolder(booksRoot, name);
      });

  /// Deletes a staging folder made by [createStagingFolder]. Refuses to touch
  /// anything else. Missing folders are fine.
  Future<void> discardStagingFolder(String stagedRef) => _lock.run(() async {
        if (!p.basename(stagedRef).startsWith(_stagingPrefix) ||
            !p.equals(p.dirname(stagedRef), booksRoot)) {
          throw StorageException(
            StorageErrorKind.invalidName,
            'Not a staging folder',
            ref: stagedRef,
          );
        }
        try {
          await backend.deleteFolder(stagedRef);
        } on StorageException catch (x) {
          if (x.kind != StorageErrorKind.notFound) rethrow;
        }
      });

  /// Moves a complete staging folder into Books/ under a unique name and
  /// registers it. With [replaceBookId] the existing internal book is moved to
  /// Trash first (so it stays recoverable) and the new copy keeps its id. On
  /// any failure the previous state is put back.
  Future<CommittedBook> commitStagedFolder(
    String stagedRef,
    String desiredName, {
    String? replaceBookId,
  }) =>
      _lock.run(() async {
        if (!p.basename(stagedRef).startsWith(_stagingPrefix) ||
            !p.equals(p.dirname(stagedRef), booksRoot)) {
          throw StorageException(
            StorageErrorKind.invalidName,
            'Not a staging folder',
            ref: stagedRef,
          );
        }
        if (!_looksLikeBook(await backend.list(stagedRef))) {
          throw StorageException(
            StorageErrorKind.invalidData,
            'No TXT pages found',
            ref: stagedRef,
          );
        }
        _Entry? replaced;
        var replacedIdx = -1;
        String? trashName;
        if (replaceBookId != null) {
          replacedIdx = _entries.indexWhere((x) => x.book.id == replaceBookId);
          if (replacedIdx < 0) {
            throw const StorageException(
              StorageErrorKind.notFound,
              'The book to replace no longer exists.',
            );
          }
          replaced = _entries[replacedIdx];
          if (replaced.linked) {
            throw const StorageException(
              StorageErrorKind.unsupported,
              'A linked book cannot be replaced by a restore.',
            );
          }
          trashName =
              '${replaced.internalName}-${_now().millisecondsSinceEpoch}';
          await backend.moveFolder(replaced.ref, trashRoot, trashName);
          _entries.removeAt(replacedIdx);
        }
        String? finalName;
        var moved = false;
        try {
          finalName = uniqueName(
            sanitizeFileStem(desiredName, fallback: 'Book'),
            await _lowerNames(booksRoot),
          );
          await backend.moveFolder(stagedRef, booksRoot, finalName);
          moved = true;
          final book = await _registerFolder(
            p.join(booksRoot, finalName),
            linked: false,
            internalName: finalName,
          );
          return CommittedBook(
            book: book,
            replacedBookId: replaceBookId,
            replacedTrashId: trashName,
          );
        } catch (_) {
          if (moved && finalName != null) {
            try {
              await backend.deleteFolder(p.join(booksRoot, finalName));
            } catch (_) {}
          }
          if (replaced != null && trashName != null) {
            try {
              await backend.moveFolder(
                p.join(trashRoot, trashName),
                booksRoot,
                replaced.internalName!,
              );
              _entries.insert(replacedIdx, replaced);
              await _persistRegistry();
              _emit();
            } catch (_) {}
          }
          rethrow;
        }
      });

  /// Rollback helper for an interrupted restore: permanently removes a book
  /// that THE SAME restore run just created. Not for general use - ordinary
  /// deletion goes through [BookStore.deleteBook] and Trash.
  Future<void> rollbackRestoredBook(String bookId) => _lock.run(() async {
        final idx = _entries.indexWhere((x) => x.book.id == bookId);
        if (idx < 0) return;
        final e = _entries[idx];
        if (e.linked) return;
        try {
          await backend.deleteFolder(e.ref);
        } on StorageException catch (x) {
          if (x.kind != StorageErrorKind.notFound) rethrow;
        }
        _entries.removeAt(idx);
        for (final pg in e.pages) {
          _known.remove(pg.id);
        }
        await _persistRegistry();
        _emit();
      });

  /// Records a restore/rollback outcome in the recovery log.
  Future<void> recordRecovery(RecoveryKind kind, String message) =>
      _lock.run(() async {
        _note(kind, message);
        await _flushRecoveryLog();
      });
}
