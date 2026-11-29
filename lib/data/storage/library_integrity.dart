/// Phase 3 - read-only consistency checker for books and the whole library.
///
/// The checker only READS: it never writes, renames or deletes anything, not
/// even a permission probe. It compares what booknotes.json says with what is
/// really in each folder and returns structured [IntegrityIssue]s. Repairs are
/// separate: [RepairPlan.fromIssues] previews them and
/// [BookStoreRepair.applyRepairPlan] applies them.
library;

import 'package:path/path.dart' as p;

import 'book_store.dart';
import 'integrity_models.dart';
import 'metadata_schema.dart';
import 'storage_backend.dart';

const _coverExts = {'.png', '.jpg', '.jpeg', '.webp', '.gif'};

class IntegrityChecker {
  IntegrityChecker(this.store);

  final BookStore store;
  StorageBackend get _b => store.backend;

  /// Checks every registered book plus library-level problems and Trash.
  Future<IntegrityReport> checkLibrary({
    void Function(int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    await store.ready;
    final locs = await store.locations();
    final issues = <IntegrityIssue>[];
    final total = locs.length + 1;
    var done = 0;
    for (final loc in locs) {
      if (isCancelled?.call() ?? false) throw const OperationCancelled();
      issues.addAll(await _checkLocation(loc));
      onProgress?.call(++done, total);
    }
    if (isCancelled?.call() ?? false) throw const OperationCancelled();
    issues.addAll(_duplicateLinked(locs));
    issues.addAll(await _unregisteredFolders(locs));
    issues.addAll(await _trashProblems());
    onProgress?.call(total, total);
    return IntegrityReport(
      generatedAt: DateTime.now(),
      booksChecked: locs.length,
      issues: List.unmodifiable(issues),
    );
  }

  /// Checks one book only (used to verify a restore or a repair).
  Future<IntegrityReport> checkBook(String bookId) async {
    await store.ready;
    final loc = (await store.locations())
        .where((l) => l.book.id == bookId)
        .firstOrNull;
    if (loc == null) {
      throw StorageException(
        StorageErrorKind.notFound,
        'Unknown book: $bookId',
      );
    }
    return IntegrityReport(
      generatedAt: DateTime.now(),
      booksChecked: 1,
      issues: List.unmodifiable(await _checkLocation(loc)),
    );
  }

  bool _validName(String n) {
    try {
      validateEntryName(n);
      return true;
    } on StorageException {
      return false;
    }
  }

  bool _isHiddenTemp(String n) => n.startsWith('.') && n.endsWith('.bntmp');

  Future<List<IntegrityIssue>> _checkLocation(BookLocation loc) async {
    final out = <IntegrityIssue>[];
    IntegrityIssue issue(
      IntegrityCode code,
      String message, {
      String? subject,
      String? note,
    }) =>
        IntegrityIssue(
          code: code,
          message: message,
          bookId: loc.book.id,
          bookTitle: loc.book.title,
          subject: subject,
          repairNote: note,
        );

    // ---- folder access
    final List<StorageEntry> listing;
    try {
      await _b.checkAccess(loc.ref, write: false);
      listing = await _b.list(loc.ref);
    } on StorageException catch (x) {
      if (x.kind == StorageErrorKind.permissionDenied) {
        out.add(
          issue(
            loc.linked
                ? IntegrityCode.linkedPermissionLost
                : IntegrityCode.folderUnreadable,
            loc.linked
                ? 'NoteShelf no longer has permission to use this linked '
                    'folder. Reconnect it by choosing the folder again.'
                : 'Access to the book folder was denied.',
          ),
        );
      } else if (x.kind == StorageErrorKind.notFound) {
        out.add(
          issue(
            loc.linked
                ? IntegrityCode.linkedFolderMissing
                : IntegrityCode.bookFolderMissing,
            loc.linked
                ? 'The linked folder was moved, renamed or deleted. '
                    'Reconnect it by choosing the folder again.'
                : 'The book folder is missing from the library.',
          ),
        );
      } else {
        out.add(
          issue(
            IntegrityCode.folderUnreadable,
            'The book folder could not be read: ${x.message}',
          ),
        );
      }
      return out;
    }

    final files = {
      for (final f in listing)
        if (!f.isDirectory) f.name: f,
    };
    final lowerFiles = {for (final n in files.keys) n.toLowerCase(): n};

    // ---- metadata file
    Map<String, Object?>? meta;
    if (!files.containsKey(metaFileName)) {
      out.add(
        issue(
          IntegrityCode.metadataMissing,
          'booknotes.json is missing. The page list can be rebuilt from the '
          'TXT files.',
          subject: metaFileName,
        ),
      );
    } else {
      try {
        final bytes = await _b.readBytes(loc.ref, metaFileName);
        final parsed = parseMetaText(decodeText(bytes));
        if (parsed.isOk) {
          meta = parsed.map;
        } else {
          out.add(
            issue(
              IntegrityCode.metadataCorrupt,
              'booknotes.json cannot be read (${parsed.error}).',
              subject: metaFileName,
              note: 'The damaged file is kept as a .corrupt copy before the '
                  'page list is rebuilt from the TXT files.',
            ),
          );
        }
      } on StorageException catch (x) {
        out.add(
          issue(
            IntegrityCode.folderUnreadable,
            'booknotes.json could not be read: ${x.message}',
            subject: metaFileName,
          ),
        );
      }
    }

    final listed = <({String id, String file, String heading})>[];
    var pageListUsable = false;
    String? validCoverName;
    if (meta != null) {
      final version = metaSchemaOf(meta);
      if (version > currentMetaSchema) {
        out.add(
          issue(
            IntegrityCode.metadataNewerSchema,
            'This book was saved by a newer NoteShelf (schema v$version; this '
            'app writes v$currentMetaSchema). Its structure is left '
            'untouched.',
            subject: metaFileName,
          ),
        );
      } else if (version < currentMetaSchema) {
        out.add(
          issue(
            IntegrityCode.metadataLegacySchema,
            'Metadata uses the older schema v$version and will be upgraded '
            'to v$currentMetaSchema.',
            subject: metaFileName,
            note: 'The original file is kept as a hidden .bak copy first.',
          ),
        );
      }
      for (final pr in validateMeta(meta)) {
        switch (pr.code) {
          case 'missingId':
          case 'missingTitle':
            out.add(
              issue(
                IntegrityCode.metadataMissingField,
                pr.message,
                subject: pr.code,
              ),
            );
          case 'missingPages':
          case 'pagesNotList':
            out.add(
              issue(
                IntegrityCode.invalidPageList,
                pr.message,
                subject: metaFileName,
              ),
            );
          case 'invalidPageEntry':
            out.add(
              issue(
                IntegrityCode.invalidPageEntry,
                pr.message,
                subject: 'entry ${(pr.index ?? 0) + 1}',
              ),
            );
          case 'duplicatePageId':
            out.add(
              issue(
                IntegrityCode.duplicatePageId,
                pr.message,
                subject: 'entry ${(pr.index ?? 0) + 1}',
              ),
            );
          case 'duplicatePageFile':
            out.add(
              issue(
                IntegrityCode.duplicatePageFile,
                pr.message,
                subject: 'entry ${(pr.index ?? 0) + 1}',
              ),
            );
          case 'invalidCover':
            out.add(
              issue(
                IntegrityCode.coverInvalid,
                pr.message,
                subject: 'cover',
              ),
            );
        }
      }
      final metaId = meta['id'];
      if (metaId is String && metaId.isNotEmpty && metaId != loc.book.id) {
        out.add(
          issue(
            IntegrityCode.metadataIdMismatch,
            'The folder holds metadata for a different book id than the '
            'library registry. Nothing is changed automatically.',
            subject: metaFileName,
          ),
        );
      }

      // ---- page references
      final raw = meta['pages'];
      if (raw is List) {
        pageListUsable = true;
        final seenIds = <String>{};
        final seenFiles = <String>{};
        for (final r in raw) {
          if (r is! Map) continue;
          final id = r['id'];
          final file = r['file'];
          if (id is! String || id.isEmpty || file is! String || file.isEmpty) {
            continue;
          }
          if (!_validName(file) ||
              !(isSupportedPageFile(file) || _isHiddenTemp(file))) {
            out.add(
              issue(
                IntegrityCode.invalidPageReference,
                'The page list refers to "$file", which is not a valid page '
                'file name.',
                subject: file,
              ),
            );
            continue;
          }
          if (!seenIds.add(id) || !seenFiles.add(file.toLowerCase())) continue;
          final h = r['heading'];
          listed.add((
            id: id,
            file: file,
            heading: h is String && h.trim().isNotEmpty
                ? h.trim()
                : parsePageFileName(file).heading,
          ));
        }
        for (final pg in listed) {
          if (lowerFiles.containsKey(pg.file.toLowerCase())) continue;
          final tmp = '.${pg.id}.bntmp';
          if (lowerFiles.containsKey(tmp.toLowerCase())) {
            out.add(
              issue(
                IntegrityCode.interruptedRename,
                'Page "${pg.file}" was left under a temporary name by an '
                'interrupted operation.',
                subject: pg.file,
                note: 'It is recovered under its proper name.',
              ),
            );
          } else {
            out.add(
              issue(
                IntegrityCode.pageFileMissing,
                'Page "${pg.file}" is listed but its file does not exist.',
                subject: pg.file,
                note: 'Only the list entry is removed. No other file is '
                    'changed or deleted.',
              ),
            );
          }
        }
      }

      // ---- cover
      final cover = meta['cover'];
      if (cover is Map && cover['imagePath'] != null) {
        final c = cover['imagePath'];
        if (c is! String ||
            !_validName(c) ||
            !_coverExts.contains(p.extension(c).toLowerCase())) {
          out.add(
            issue(
              IntegrityCode.coverInvalid,
              'The cover image reference is not a plain image file name.',
              subject: '$c',
            ),
          );
        } else if (!lowerFiles.containsKey(c.toLowerCase())) {
          out.add(
            issue(
              IntegrityCode.coverMissing,
              'The cover image "$c" no longer exists.',
              subject: c,
              note: 'The reference is cleared; the generated cover is used.',
            ),
          );
        } else {
          validCoverName = lowerFiles[c.toLowerCase()];
        }
      }
    }

    // ---- files that are not part of the book as described
    final listedLower = {for (final pg in listed) pg.file.toLowerCase()};
    final listedTmp = {for (final pg in listed) '.${pg.id}.bntmp'};
    for (final f in listing) {
      if (f.isDirectory) continue;
      final n = f.name;
      if (n == metaFileName || n == validCoverName) continue;
      if (isSupportedPageFile(n)) {
        if (pageListUsable && !listedLower.contains(n.toLowerCase())) {
          out.add(
            issue(
              IntegrityCode.orphanPageFile,
              '"$n" is in the folder but not in the page list.',
              subject: n,
              note: 'It is added as a page at the end. The file is not '
                  'changed or deleted.',
            ),
          );
        }
      } else if (n.contains('.corrupt-')) {
        out.add(
          issue(
            IntegrityCode.corruptBackupPresent,
            '"$n" is a saved copy of a damaged file. It is never deleted '
            'automatically.',
            subject: n,
          ),
        );
      } else if (n.endsWith('.bntmp')) {
        if (n.startsWith('.')) {
          if (!listedTmp.contains(n)) {
            out.add(
              issue(
                IntegrityCode.unexpectedFile,
                '"$n" is a temporary file from an interrupted page creation.',
                subject: n,
              ),
            );
          }
        } else if (n.endsWith('.txt.bntmp')) {
          out.add(
            issue(
              IntegrityCode.strayTempFile,
              '"$n" is left over from an interrupted save and may hold text '
              'that was not written to the page.',
              subject: n,
              note: 'Removed only if identical to the page; otherwise kept '
                  'as an extra page.',
            ),
          );
        } else {
          out.add(
            issue(
              IntegrityCode.unexpectedFile,
              '"$n" is a temporary file left by an interrupted save.',
              subject: n,
            ),
          );
        }
      } else if (n.startsWith('.')) {
        continue; // hidden bookkeeping (.bak copies, probes)
      } else if (_coverExts.contains(p.extension(n).toLowerCase())) {
        continue; // unused artwork is harmless
      } else {
        out.add(
          issue(
            IntegrityCode.unexpectedFile,
            '"$n" is not part of the book. It is ignored and never touched.',
            subject: n,
          ),
        );
      }
    }

    // ---- page numbering (only meaningful when the list is otherwise sound)
    final structural = out.any(
      (i) => const {
        IntegrityCode.pageFileMissing,
        IntegrityCode.orphanPageFile,
        IntegrityCode.interruptedRename,
        IntegrityCode.invalidPageReference,
        IntegrityCode.duplicatePageFile,
        IntegrityCode.duplicatePageId,
      }.contains(i.code),
    );
    if (pageListUsable && !structural) {
      var off = 0;
      for (var i = 0; i < listed.length; i++) {
        if (_isHiddenTemp(listed[i].file)) continue;
        if (parsePageFileName(listed[i].file).number != i + 1) off++;
      }
      if (off > 0) {
        out.add(
          issue(
            IntegrityCode.pageNameOutOfSequence,
            '$off page file name(s) do not match the page position.',
            subject: metaFileName,
            note: 'Files are renamed to Heading-NNN.txt; text is unchanged.',
          ),
        );
      }
    }
    return out;
  }

  List<IntegrityIssue> _duplicateLinked(List<BookLocation> locs) {
    final out = <IntegrityIssue>[];
    final seen = <String, BookLocation>{};
    for (final l in locs.where((x) => x.linked)) {
      final key = isSafRef(l.ref) ? l.ref : p.normalize(l.ref).toLowerCase();
      final first = seen[key];
      if (first == null) {
        seen[key] = l;
      } else {
        out.add(
          IntegrityIssue(
            code: IntegrityCode.duplicateLinkedFolder,
            message: '"${l.book.title}" and "${first.book.title}" are linked '
                'to the same folder.',
            bookId: l.book.id,
            bookTitle: l.book.title,
            subject: l.ref,
          ),
        );
      }
    }
    return out;
  }

  Future<List<IntegrityIssue>> _unregisteredFolders(
    List<BookLocation> locs,
  ) async {
    final out = <IntegrityIssue>[];
    final known = {
      for (final l in locs)
        if (!l.linked && l.internalName != null) l.internalName!.toLowerCase(),
    };
    try {
      for (final d in await _b.list(store.booksRoot)) {
        if (!d.isDirectory ||
            d.name.startsWith('.') ||
            known.contains(d.name.toLowerCase())) {
          continue;
        }
        try {
          final inner = await _b.list(d.ref);
          final looksLikeBook = inner.any(
            (f) =>
                !f.isDirectory &&
                (f.name == metaFileName || isSupportedPageFile(f.name)),
          );
          if (looksLikeBook) {
            out.add(
              IntegrityIssue(
                code: IntegrityCode.unregisteredFolder,
                message: 'The folder "${d.name}" looks like a book but is not '
                    'in the library.',
                subject: d.name,
              ),
            );
          }
        } on StorageException {
          continue;
        }
      }
    } on StorageException {
      // Books/ itself unreadable: surfaced by the per-book checks
    }
    return out;
  }

  Future<List<IntegrityIssue>> _trashProblems() async {
    try {
      return [
        for (final t in await store.listTrash())
          if (t.status == TrashStatus.damaged)
            IntegrityIssue(
              code: IntegrityCode.trashEntryDamaged,
              message: 'Trash entry "${t.title}": ${t.problem}',
              subject: t.id,
            ),
      ];
    } on StorageException {
      return const [];
    }
  }
}
