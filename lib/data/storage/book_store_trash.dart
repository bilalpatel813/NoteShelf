part of 'book_store.dart';

enum TrashStatus { ok, damaged }

/// One entry in the internal Trash (a deleted internal book).
class TrashItem {
  const TrashItem({
    required this.id,
    required this.originalName,
    required this.title,
    required this.pageCount,
    required this.sizeBytes,
    required this.status,
    this.subject,
    this.deletedAt,
    this.expiresAt,
    this.problem,
  });

  /// Folder name inside Trash/. Pass it to restore/delete.
  final String id;
  final String originalName;
  final String title;
  final String? subject;
  final int pageCount;
  final int sizeBytes;
  final TrashStatus status;

  /// Null for entries without a timestamp in their name (never auto-purged).
  final DateTime? deletedAt;
  final DateTime? expiresAt;
  final String? problem;

  bool get canRestore => status == TrashStatus.ok;
}

/// Phase 3 - user-facing Trash management on top of the existing Trash/
/// folder and 30-day retention. Linked folders never appear here: deleting a
/// linked book only unlinks it and never touches the user's files.
extension BookStoreTrash on BookStore {
  Duration get trashRetention => _trashRetention;

  Future<List<TrashItem>> listTrash() => _lock.run(_listTrash);

  Future<List<TrashItem>> _listTrash() async {
    final out = <TrashItem>[];
    final dirs = (await backend.list(trashRoot)).where((d) => d.isDirectory);
    for (final d in dirs) {
      final m = RegExp(r'^(.*)-(\d{10,})$').firstMatch(d.name);
      final original = m?.group(1) ?? d.name;
      DateTime? deleted;
      if (m != null) {
        final ms = int.tryParse(m.group(2)!);
        if (ms != null) deleted = DateTime.fromMillisecondsSinceEpoch(ms);
      }
      var pages = 0;
      var size = 0;
      var hasMeta = false;
      String? title;
      String? subject;
      String? problem;
      try {
        final inner = await backend.list(d.ref);
        for (final f in inner) {
          if (f.isDirectory) continue;
          size += f.size;
          if (isSupportedPageFile(f.name)) pages++;
          if (f.name == metaFileName) hasMeta = true;
        }
        if (hasMeta) {
          final parsed = parseMetaText(
            decodeText(await backend.readBytes(d.ref, metaFileName)),
          );
          final j = parsed.map;
          if (j != null) {
            if (j['title'] is String &&
                (j['title'] as String).trim().isNotEmpty) {
              title = (j['title'] as String).trim();
            }
            if (j['subject'] is String &&
                (j['subject'] as String).trim().isNotEmpty) {
              subject = (j['subject'] as String).trim();
            }
          }
        }
        if (pages == 0) problem = 'No page files were found in this entry.';
      } on StorageException catch (x) {
        problem = 'Could not be read: ${x.message}';
      }
      out.add(
        TrashItem(
          id: d.name,
          originalName: original,
          title: title ?? original,
          subject: subject,
          pageCount: pages,
          sizeBytes: size,
          status: problem == null ? TrashStatus.ok : TrashStatus.damaged,
          deletedAt: deleted,
          expiresAt: deleted?.add(_trashRetention),
          problem: problem,
        ),
      );
    }
    out.sort((a, b) {
      final x = a.deletedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final y = b.deletedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      return y.compareTo(x);
    });
    return out;
  }

  /// Moves a deleted book back into the library. A name clash gets a
  /// " (2)" suffix; a book id clash gets a fresh id. Nothing is overwritten.
  Future<Book> restoreFromTrash(String trashId) => _lock.run(() async {
        validateEntryName(trashId);
        final src = await backend.stat(trashRoot, trashId);
        if (src == null || !src.isDirectory) {
          throw StorageException(
            StorageErrorKind.notFound,
            'That Trash entry no longer exists.',
            ref: trashRoot,
          );
        }
        if (!_looksLikeBook(await backend.list(src.ref))) {
          throw StorageException(
            StorageErrorKind.invalidData,
            'This Trash entry has no page files and cannot be restored. '
            'You can still delete it permanently.',
            ref: src.ref,
          );
        }
        final m = RegExp(r'^(.*)-(\d{10,})$').firstMatch(trashId);
        final original = m?.group(1) ?? trashId;
        final name = uniqueName(
          sanitizeFileStem(original, fallback: 'Book'),
          await _lowerNames(booksRoot),
        );
        await backend.moveFolder(src.ref, booksRoot, name);
        try {
          final book = await _registerFolder(
            p.join(booksRoot, name),
            linked: false,
            internalName: name,
          );
          _note(
            RecoveryKind.trashRestored,
            'Restored "${book.title}" from Trash.',
            entry: _entries.where((x) => x.book.id == book.id).firstOrNull,
          );
          await _flushRecoveryLog();
          return book;
        } catch (_) {
          // Put it back so it is not left half-registered.
          try {
            await backend.moveFolder(
                p.join(booksRoot, name), trashRoot, trashId);
          } catch (_) {}
          rethrow;
        }
      });

  /// Permanently deletes one Trash entry. Idempotent: an entry that is
  /// already gone is not an error. Throws if it could not be fully removed.
  Future<void> deleteFromTrash(String trashId) => _lock.run(() async {
        await _deleteTrashEntry(trashId);
        await _flushRecoveryLog();
      });

  Future<bool> _deleteTrashEntry(String trashId) async {
    validateEntryName(trashId);
    final st = await backend.stat(trashRoot, trashId);
    if (st == null) return false;
    if (!st.isDirectory) {
      await backend.delete(trashRoot, trashId);
    } else {
      await backend.deleteFolder(st.ref);
    }
    if (await backend.stat(trashRoot, trashId) != null) {
      throw StorageException(
        StorageErrorKind.io,
        '"$trashId" could not be fully deleted.',
        ref: st.ref,
      );
    }
    _note(RecoveryKind.trashDeleted,
        'Permanently deleted Trash entry "$trashId".');
    return true;
  }

  /// Permanently deletes everything in Trash. Returns how many entries were
  /// removed; if some could not be, they are kept and a [StorageException]
  /// listing them is thrown after the rest were deleted.
  Future<int> emptyTrash() => _lock.run(() async {
        var deleted = 0;
        final failed = <String>[];
        for (final d in await backend.list(trashRoot)) {
          try {
            if (await _deleteTrashEntry(d.name)) deleted++;
          } on StorageException {
            failed.add(d.name);
          }
        }
        await _flushRecoveryLog();
        if (failed.isNotEmpty) {
          throw StorageException(
            StorageErrorKind.io,
            'Deleted $deleted item(s), but ${failed.length} could not be '
            'deleted: ${failed.join(', ')}',
            ref: trashRoot,
          );
        }
        return deleted;
      });

  /// Applies the 30-day retention now (it also runs in the background after
  /// start-up). Returns the number of entries purged.
  Future<int> purgeExpiredTrash() => _lock.run(_purgeTrash);
}
