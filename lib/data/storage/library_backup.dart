/// Phase 3 - full-library backup and staged restore.
///
/// Backup format (one ZIP, no extra infrastructure):
///
///   noteshelf-backup.json         manifest: format, version, createdAt and,
///                                 per book, id/title/subject/folder and every
///                                 file with its size and CRC-32
///   Books/<Folder>/booknotes.json the book exactly as BookStore keeps it
///   Books/<Folder>/<Page>.txt     (pages, cover image, customisation all live
///   Books/<Folder>/cover.png       in these files)
///
/// The per-book layout is the same as the single-book export, so a backup can
/// also be unpacked by hand and any book folder imported on its own.
///
/// Create: the library is snapshotted under the store lock (no writes can slip
/// in), temp/corrupt/hidden files are never included, the archive is written
/// through the storage backend and then re-read and re-validated.
///
/// Restore is staged and never overwrites anything unless the user picks
/// "replace" (and then the old book goes to Trash first):
///   1 validate  2 stage into hidden folders  3 verify staged files
///   4 detect conflicts (done in the plan)    5 commit (atomic rename)
///   6 verify with the integrity checker      7 clean up staging
/// If any commit fails, every book committed by that run is rolled back.
///
/// Memory: `archive` decodes ZIPs in memory, so the whole archive is held at
/// once. A size guard rejects archives beyond [maxBackupBytes] instead of
/// running out of memory. Text notebooks are far below that.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import '../../core/models/book.dart';
import 'book_store.dart';
import 'integrity_models.dart';
import 'library_integrity.dart';
import 'recovery_log.dart';
import 'storage_backend.dart';

const backupFormat = 'noteshelf-library-backup';
const backupFormatVersion = 1;
const backupManifestName = 'noteshelf-backup.json';
const backupBooksPrefix = 'Books/';

/// Largest total uncompressed size accepted for a backup (create or restore).
const maxBackupBytes = 512 * 1024 * 1024;
const _maxBackupEntries = 50000;

// ---------------------------------------------------------------- CRC-32

final List<int> _crcTable = () {
  final t = List<int>.filled(256, 0);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    }
    t[n] = c;
  }
  return t;
}();

/// Standard CRC-32 (same polynomial as ZIP).
int crc32Of(List<int> data) {
  var c = 0xFFFFFFFF;
  for (final b in data) {
    c = _crcTable[(c ^ b) & 0xFF] ^ (c >>> 8);
  }
  return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

// ---------------------------------------------------------------- manifest

class BackupFileEntry {
  const BackupFileEntry({
    required this.name,
    required this.size,
    required this.crc32,
  });

  final String name;
  final int size;
  final int crc32;

  Map<String, Object?> toJson() => {'name': name, 'size': size, 'crc32': crc32};

  factory BackupFileEntry.fromJson(Object? raw) {
    if (raw is! Map ||
        raw['name'] is! String ||
        raw['size'] is! num ||
        raw['crc32'] is! num) {
      throw const FormatException('invalid file entry');
    }
    return BackupFileEntry(
      name: raw['name'] as String,
      size: (raw['size'] as num).toInt(),
      crc32: (raw['crc32'] as num).toInt(),
    );
  }
}

class BackupBookEntry {
  const BackupBookEntry({
    required this.id,
    required this.title,
    required this.subject,
    required this.folder,
    required this.pageCount,
    required this.files,
  });

  final String id;
  final String title;
  final String subject;

  /// Folder inside `Books/` in the archive.
  final String folder;
  final int pageCount;
  final List<BackupFileEntry> files;

  int get totalBytes => files.fold(0, (a, f) => a + f.size);

  Map<String, Object?> toJson() => {
        'id': id,
        'title': title,
        'subject': subject,
        'folder': folder,
        'pageCount': pageCount,
        'files': [for (final f in files) f.toJson()],
      };

  factory BackupBookEntry.fromJson(Object? raw) {
    if (raw is! Map ||
        raw['id'] is! String ||
        raw['folder'] is! String ||
        raw['files'] is! List) {
      throw const FormatException('invalid book entry');
    }
    return BackupBookEntry(
      id: raw['id'] as String,
      title: raw['title'] is String ? raw['title'] as String : 'Book',
      subject: raw['subject'] is String ? raw['subject'] as String : 'General',
      folder: raw['folder'] as String,
      pageCount:
          raw['pageCount'] is num ? (raw['pageCount'] as num).toInt() : 0,
      files: [
        for (final f in raw['files'] as List) BackupFileEntry.fromJson(f)
      ],
    );
  }
}

class BackupManifest {
  const BackupManifest({
    required this.format,
    required this.version,
    required this.createdAt,
    required this.books,
  });

  final String format;
  final int version;
  final DateTime createdAt;
  final List<BackupBookEntry> books;

  Map<String, Object?> toJson() => {
        'format': format,
        'version': version,
        'createdAt': createdAt.toIso8601String(),
        'bookCount': books.length,
        'books': [for (final b in books) b.toJson()],
      };

  factory BackupManifest.fromJson(Object? raw) {
    if (raw is! Map) throw const FormatException('manifest is not an object');
    final created = raw['createdAt'] is String
        ? DateTime.tryParse(raw['createdAt'] as String)
        : null;
    final books = raw['books'];
    if (raw['format'] is! String || raw['version'] is! num || books is! List) {
      throw const FormatException('manifest is incomplete');
    }
    return BackupManifest(
      format: raw['format'] as String,
      version: (raw['version'] as num).toInt(),
      createdAt: created ?? DateTime.fromMillisecondsSinceEpoch(0),
      books: [for (final b in books) BackupBookEntry.fromJson(b)],
    );
  }
}

// ---------------------------------------------------------------- results

class OperationProgress {
  const OperationProgress(this.stage, this.done, this.total, [this.detail]);

  final String stage;
  final int done;
  final int total;
  final String? detail;
  double? get fraction => total <= 0 ? null : (done / total).clamp(0.0, 1.0);
}

class BackupResult {
  const BackupResult({
    required this.destination,
    required this.bookCount,
    required this.fileCount,
    required this.bytes,
    required this.skipped,
    required this.verified,
  });

  final String destination;
  final int bookCount;
  final int fileCount;
  final int bytes;

  /// Books that could not be included (e.g. an unavailable linked folder).
  final List<SkippedBook> skipped;
  final bool verified;
}

class BackupBookStatus {
  const BackupBookStatus(this.entry, this.problems);
  final BackupBookEntry entry;
  final List<String> problems;
  bool get valid => problems.isEmpty;
}

class BackupValidation {
  const BackupValidation({
    this.manifest,
    this.fatal = const [],
    this.warnings = const [],
    this.books = const [],
  });

  final BackupManifest? manifest;

  /// Problems that make the whole archive unusable.
  final List<String> fatal;
  final List<String> warnings;
  final List<BackupBookStatus> books;

  bool get ok => manifest != null && fatal.isEmpty;
  int get validBooks => books.where((b) => b.valid).length;
}

enum ConflictKind { none, sameId, sameTitle }

enum RestoreAction {
  /// Restore as a new book (fresh id / unique name if needed).
  add,

  /// Move the existing book to Trash and restore the backup's version.
  replace,
  skip,
}

class RestoreItem {
  RestoreItem({
    required this.entry,
    required this.valid,
    required this.problems,
    required this.conflict,
    required this.action,
    this.existingBookId,
    this.existingTitle,
    this.canReplace = false,
  });

  final BackupBookEntry entry;
  final bool valid;
  final List<String> problems;
  final ConflictKind conflict;
  final String? existingBookId;
  final String? existingTitle;

  /// Only internal (non-linked) books can be replaced.
  final bool canReplace;

  /// Chosen by the user; defaults are the safest option.
  RestoreAction action;
}

class RestorePlan {
  RestorePlan._(this.validation, this.items, this._files);

  final BackupValidation validation;
  final List<RestoreItem> items;
  final Map<String, ArchiveFile> _files;

  int get selectedCount =>
      items.where((i) => i.valid && i.action != RestoreAction.skip).length;
}

class RestoreResult {
  const RestoreResult({
    this.restored = const [],
    this.replacedCount = 0,
    this.skippedCount = 0,
    this.error,
    this.rolledBack = false,
    this.rollbackErrors = const [],
    this.verification = const [],
  });

  final List<Book> restored;
  final int replacedCount;
  final int skippedCount;

  /// Null on success.
  final String? error;
  final bool rolledBack;
  final List<String> rollbackErrors;

  /// Warnings/errors the integrity checker found in the restored books.
  final List<IntegrityIssue> verification;

  bool get success => error == null;
}

// ---------------------------------------------------------------- service

class _Opened {
  const _Opened(this.validation, this.files);
  final BackupValidation validation;
  final Map<String, ArchiveFile> files;
}

class LibraryBackupService {
  LibraryBackupService(this.store);

  final BookStore store;
  StorageBackend get _backend => store.backend;

  // -------------------------------------------------------------- create

  /// Writes a verified backup of every reachable book to [destDocRef] (a file
  /// path, or an Android document URI from the system "save as" dialog).
  ///
  /// With [overwrite] false an existing target raises alreadyExists. Throws
  /// [OperationCancelled] if [isCancelled] turns true; nothing is written then.
  Future<BackupResult> createBackup(
    String destDocRef, {
    bool overwrite = false,
    void Function(OperationProgress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    await store.ready;
    void check() {
      if (isCancelled?.call() ?? false) throw const OperationCancelled();
    }

    final built = await store.withLibrarySnapshot((sources, skipped) async {
      if (sources.isEmpty) {
        throw StorageException(
          StorageErrorKind.invalidData,
          skipped.isEmpty
              ? 'The library has no books to back up.'
              : 'None of the books could be read, so there is nothing to back '
                  'up (${skipped.first.reason}).',
        );
      }
      final archive = Archive();
      final entries = <BackupBookEntry>[];
      final folders = <String>{};
      var fileCount = 0;
      var total = 0;
      for (var i = 0; i < sources.length; i++) {
        check();
        final src = sources[i];
        onProgress?.call(
          OperationProgress('Reading books', i, sources.length, src.book.title),
        );
        final folder = uniqueName(
          sanitizeFileStem(src.book.title, fallback: 'Book'),
          folders,
        );
        folders.add(folder.toLowerCase());
        final files = <BackupFileEntry>[];
        for (final name in src.fileNames) {
          final Uint8List data;
          try {
            data = await _backend.readBytes(src.ref, name);
          } on StorageException catch (x) {
            throw StorageException(
              x.kind,
              'Could not read "$name" of "${src.book.title}": ${x.message}. '
              'No backup was written.',
              ref: x.ref,
              cause: x,
            );
          }
          total += data.length;
          if (total > maxBackupBytes) {
            throw const StorageException(
              StorageErrorKind.invalidData,
              'The library is too large to back up in one file.',
            );
          }
          archive.addFile(
            ArchiveFile('$backupBooksPrefix$folder/$name', data.length, data),
          );
          files.add(
            BackupFileEntry(
              name: name,
              size: data.length,
              crc32: crc32Of(data),
            ),
          );
          fileCount++;
        }
        entries.add(
          BackupBookEntry(
            id: src.book.id,
            title: src.book.title,
            subject: src.book.subject,
            folder: folder,
            pageCount: src.fileNames.where(isSupportedPageFile).length,
            files: files,
          ),
        );
      }
      final manifest = BackupManifest(
        format: backupFormat,
        version: backupFormatVersion,
        createdAt: DateTime.now(),
        books: entries,
      );
      final manifestBytes = Uint8List.fromList(
        utf8.encode(
            const JsonEncoder.withIndent('  ').convert(manifest.toJson())),
      );
      archive.addFile(
        ArchiveFile(backupManifestName, manifestBytes.length, manifestBytes),
      );
      final encoded = ZipEncoder().encode(archive);
      if (encoded == null) {
        throw const StorageException(
          StorageErrorKind.io,
          'Could not create the backup archive.',
        );
      }
      return (
        bytes: Uint8List.fromList(encoded),
        books: entries.length,
        files: fileCount,
        skipped: skipped,
      );
    });

    check();
    onProgress?.call(const OperationProgress('Writing backup', 0, 1));
    await _backend.writeDocument(destDocRef, built.bytes, overwrite: overwrite);

    onProgress?.call(const OperationProgress('Verifying backup', 0, 1));
    final Uint8List back;
    try {
      back = await _backend.readDocument(destDocRef);
    } on StorageException catch (x) {
      throw StorageException(
        x.kind,
        'The backup was written but could not be read back to verify it: '
        '${x.message}',
        ref: destDocRef,
        cause: x,
      );
    }
    final v = validateBytes(back);
    if (back.length != built.bytes.length ||
        !v.ok ||
        v.validBooks != built.books) {
      throw StorageException(
        StorageErrorKind.invalidData,
        'The backup file was written but did not verify '
        '(${v.fatal.isEmpty ? 'content differs' : v.fatal.first}). '
        'Do not rely on it; try again, preferably to another location.',
        ref: destDocRef,
      );
    }
    onProgress?.call(const OperationProgress('Done', 1, 1));
    return BackupResult(
      destination: destDocRef,
      bookCount: built.books,
      fileCount: built.files,
      bytes: built.bytes.length,
      skipped: built.skipped,
      verified: true,
    );
  }

  // -------------------------------------------------------------- validate

  /// Checks the archive without touching the library: ZIP structure, safe
  /// paths, manifest, and every file's presence, size and CRC-32.
  BackupValidation validateBytes(Uint8List bytes) => _open(bytes).validation;

  _Opened _open(Uint8List bytes) {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (_) {
      return const _Opened(
        BackupValidation(
          fatal: [
            'This is not a readable ZIP archive. The file may be damaged, '
                'incomplete or not a backup.',
          ],
        ),
        {},
      );
    }
    final fatal = <String>[];
    final warnings = <String>[];
    if (archive.files.length > _maxBackupEntries) {
      return _Opened(
        const BackupValidation(fatal: ['The archive has too many files.']),
        const {},
      );
    }
    final files = <String, ArchiveFile>{};
    var total = 0;
    for (final f in archive.files) {
      if (!f.isFile) continue;
      final name = f.name.replaceAll('\\', '/');
      final segs = name.split('/').where((s) => s.isNotEmpty).toList();
      if (name.startsWith('/') ||
          segs.isEmpty ||
          segs.any((s) => s == '..') ||
          RegExp(r'^[A-Za-z]:').hasMatch(segs.first)) {
        return _Opened(
          BackupValidation(fatal: ['Unsafe path in archive: ${f.name}']),
          const {},
        );
      }
      total += f.size;
      if (total > maxBackupBytes) {
        return const _Opened(
          BackupValidation(fatal: ['The archive is too large to restore.']),
          {},
        );
      }
      files[segs.join('/')] = f;
    }

    final mf = files[backupManifestName];
    if (mf == null) {
      return _Opened(
        const BackupValidation(
          fatal: [
            'This ZIP is not a NoteShelf library backup '
                '(noteshelf-backup.json is missing).',
          ],
        ),
        files,
      );
    }
    final BackupManifest manifest;
    try {
      manifest = BackupManifest.fromJson(
        jsonDecode(utf8.decode(mf.content as List<int>)),
      );
    } catch (e) {
      return _Opened(
        BackupValidation(fatal: ['The backup manifest is damaged ($e).']),
        files,
      );
    }
    if (manifest.format != backupFormat) {
      return _Opened(
        BackupValidation(
          manifest: manifest,
          fatal: const ['This ZIP is not a NoteShelf library backup.'],
        ),
        files,
      );
    }
    if (manifest.version > backupFormatVersion || manifest.version < 1) {
      return _Opened(
        BackupValidation(
          manifest: manifest,
          fatal: [
            'This backup uses format v${manifest.version}, which this version '
                'of NoteShelf cannot read. Update the app to restore it.',
          ],
        ),
        files,
      );
    }

    final statuses = <BackupBookStatus>[];
    final seenIds = <String>{};
    final seenFolders = <String>{};
    final referenced = <String>{backupManifestName};
    for (final b in manifest.books) {
      final problems = <String>[];
      if (b.id.trim().isEmpty) problems.add('The book has no id.');
      if (!seenIds.add(b.id)) problems.add('The book id appears twice.');
      if (!_safeSegment(b.folder) || !seenFolders.add(b.folder.toLowerCase())) {
        problems.add('Invalid or duplicate folder name "${b.folder}".');
      }
      if (!b.files.any((f) => isSupportedPageFile(f.name))) {
        problems.add('The backup holds no page files for this book.');
      }
      if (problems.isEmpty) {
        for (final fe in b.files) {
          if (!_safeSegment(fe.name)) {
            problems.add('Invalid file name "${fe.name}".');
            continue;
          }
          final key = '$backupBooksPrefix${b.folder}/${fe.name}';
          referenced.add(key);
          final af = files[key];
          if (af == null) {
            problems.add('"${fe.name}" is missing from the archive.');
            continue;
          }
          try {
            final data = af.content as List<int>;
            if (data.length != fe.size) {
              problems.add('"${fe.name}" has the wrong size.');
            } else if (crc32Of(data) != fe.crc32) {
              problems.add('"${fe.name}" is damaged (checksum mismatch).');
            }
          } catch (_) {
            problems.add('"${fe.name}" could not be unpacked.');
          }
        }
      }
      statuses.add(BackupBookStatus(b, problems));
    }
    for (final k in files.keys) {
      if (!referenced.contains(k)) {
        warnings.add('Ignored unexpected file in archive: $k');
      }
    }
    if (manifest.books.isEmpty) fatal.add('The backup contains no books.');
    return _Opened(
      BackupValidation(
        manifest: manifest,
        fatal: fatal,
        warnings: warnings,
        books: statuses,
      ),
      files,
    );
  }

  bool _safeSegment(String s) {
    try {
      validateEntryName(s);
      return true;
    } on StorageException {
      return false;
    }
  }

  // -------------------------------------------------------------- plan

  /// Reads and validates a backup from [docRef].
  Future<RestorePlan> planRestoreFromDocument(String docRef) async =>
      planRestore(await _backend.readDocument(docRef));

  /// Validates [bytes] and compares the backup's books with the library.
  /// Defaults are the safest choice: conflicting ids are skipped, same-title
  /// books are added next to the existing one, invalid books are skipped.
  Future<RestorePlan> planRestore(Uint8List bytes) async {
    await store.ready;
    final opened = _open(bytes);
    final locations = await store.locations();
    final items = <RestoreItem>[];
    for (final st in opened.validation.books) {
      final e = st.entry;
      BookLocation? same;
      for (final l in locations) {
        if (l.book.id == e.id) same = l;
      }
      BookLocation? title;
      if (same == null) {
        final t = e.title.trim().toLowerCase();
        for (final l in locations) {
          if (l.book.title.trim().toLowerCase() == t) title = l;
        }
      }
      final hit = same ?? title;
      final conflict = same != null
          ? ConflictKind.sameId
          : (title != null ? ConflictKind.sameTitle : ConflictKind.none);
      items.add(
        RestoreItem(
          entry: e,
          valid: st.valid,
          problems: st.problems,
          conflict: conflict,
          existingBookId: hit?.book.id,
          existingTitle: hit?.book.title,
          canReplace: hit != null && !hit.linked,
          action: !st.valid || conflict == ConflictKind.sameId
              ? RestoreAction.skip
              : RestoreAction.add,
        ),
      );
    }
    return RestorePlan._(opened.validation, items, opened.files);
  }

  // -------------------------------------------------------------- restore

  /// Restores the books selected in [plan]. Never throws for storage
  /// failures: the outcome (including a rollback) is in the [RestoreResult].
  /// Throws [OperationCancelled] only before anything was committed.
  Future<RestoreResult> restore(
    RestorePlan plan, {
    void Function(OperationProgress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (!plan.validation.ok) {
      return RestoreResult(
        error: plan.validation.fatal.isEmpty
            ? 'The backup is not valid.'
            : plan.validation.fatal.first,
      );
    }
    final todo = [
      for (final i in plan.items)
        if (i.valid && i.action != RestoreAction.skip) i,
    ];
    final skipped = plan.items.length - todo.length;
    if (todo.isEmpty) return RestoreResult(skippedCount: skipped);

    final stagedRefs = <String>[];
    final staged = <(RestoreItem, String)>[];
    final committed = <CommittedBook>[];
    try {
      // ---- stage + verify (nothing in the library changes yet)
      for (var i = 0; i < todo.length; i++) {
        if (isCancelled?.call() ?? false) throw const OperationCancelled();
        final item = todo[i];
        onProgress?.call(
          OperationProgress(
              'Preparing books', i, todo.length, item.entry.title),
        );
        final ref = await store.createStagingFolder();
        stagedRefs.add(ref);
        for (final fe in item.entry.files) {
          final af =
              plan._files['$backupBooksPrefix${item.entry.folder}/${fe.name}']!;
          final data = Uint8List.fromList(af.content as List<int>);
          await _backend.writeBytes(ref, fe.name, data);
        }
        for (final fe in item.entry.files) {
          final back = await _backend.readBytes(ref, fe.name);
          if (back.length != fe.size || crc32Of(back) != fe.crc32) {
            throw StorageException(
              StorageErrorKind.io,
              'Verification of "${fe.name}" in "${item.entry.title}" failed '
              'after copying. Nothing was restored.',
            );
          }
        }
        staged.add((item, ref));
      }

      // ---- commit (point of no return for cancellation)
      if (isCancelled?.call() ?? false) throw const OperationCancelled();
      for (var i = 0; i < staged.length; i++) {
        final (item, ref) = staged[i];
        onProgress?.call(
          OperationProgress(
              'Restoring books', i, staged.length, item.entry.title),
        );
        final replace = item.action == RestoreAction.replace &&
            item.canReplace &&
            item.existingBookId != null;
        final c = await store.commitStagedFolder(
          ref,
          item.entry.title,
          replaceBookId: replace ? item.existingBookId : null,
        );
        committed.add(c);
        stagedRefs.remove(ref);
      }

      // ---- verify what was restored
      onProgress?.call(OperationProgress('Verifying', 0, committed.length));
      final checker = IntegrityChecker(store);
      final problems = <IntegrityIssue>[];
      for (final c in committed) {
        final r = await checker.checkBook(c.book.id);
        problems
            .addAll(r.issues.where((x) => x.severity != IssueSeverity.info));
      }
      await store.recordRecovery(
        RecoveryKind.booksRestored,
        'Restored ${committed.length} book(s) from a backup.',
      );
      onProgress?.call(OperationProgress('Done', 1, 1));
      return RestoreResult(
        restored: [for (final c in committed) c.book],
        replacedCount: committed.where((c) => c.replacedTrashId != null).length,
        skippedCount: skipped,
        verification: problems,
      );
    } on OperationCancelled {
      if (committed.isNotEmpty) {
        return await _rollback(committed, 'Cancelled', skipped);
      }
      rethrow;
    } catch (e) {
      final msg = e is StorageException ? e.message : '$e';
      if (committed.isNotEmpty) return _rollback(committed, msg, skipped);
      return RestoreResult(
        error: 'Restore failed and nothing was changed: $msg',
        skippedCount: skipped,
      );
    } finally {
      for (final ref in stagedRefs) {
        try {
          await store.discardStagingFolder(ref);
        } catch (_) {
          // start-up cleans any leftover hidden staging folder
        }
      }
    }
  }

  Future<RestoreResult> _rollback(
    List<CommittedBook> committed,
    String reason,
    int skipped,
  ) async {
    final errors = <String>[];
    for (final c in committed.reversed) {
      try {
        await store.rollbackRestoredBook(c.book.id);
      } catch (e) {
        errors.add('Could not undo "${c.book.title}": $e');
      }
      final trashId = c.replacedTrashId;
      if (trashId != null) {
        try {
          await store.restoreFromTrash(trashId);
        } catch (e) {
          errors.add(
            'Could not bring back the replaced book "${c.book.title}" from '
            'Trash ($trashId): $e',
          );
        }
      }
    }
    try {
      await store.recordRecovery(
        RecoveryKind.restoreRolledBack,
        'Restore failed ($reason); ${committed.length} book(s) were rolled back.',
      );
    } catch (_) {}
    return RestoreResult(
      error: errors.isEmpty
          ? 'Restore failed ($reason). Everything it had restored was undone; '
              'your library is as it was.'
          : 'Restore failed ($reason) and could not be fully undone.',
      rolledBack: errors.isEmpty,
      rollbackErrors: errors,
      skippedCount: skipped,
    );
  }
}
