part of 'book_store.dart';

bool _sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Phase 3 - applies a reviewed [RepairPlan].
///
/// Every step is idempotent (running it again on a healthy book changes
/// nothing) and non-destructive: no page file is ever deleted unless it is a
/// byte-identical duplicate of the page it was a temporary copy of.
extension BookStoreRepair on BookStore {
  Future<RepairResult> applyRepairPlan(
    RepairPlan plan, {
    void Function(int done, int total)? onProgress,
  }) async {
    await _ready;
    final outcomes = <RepairOutcome>[];
    var done = 0;
    for (final step in plan.steps) {
      try {
        final msg = await _lock.run(() => _runRepair(step));
        outcomes.add(RepairOutcome(step, success: true, message: msg));
      } on StorageException catch (x) {
        outcomes.add(RepairOutcome(step, success: false, message: x.message));
      } catch (x) {
        outcomes.add(RepairOutcome(step, success: false, message: '$x'));
      }
      done++;
      onProgress?.call(done, plan.steps.length);
    }
    final ok = outcomes.where((o) => o.success).length;
    await _lock.run(() async {
      _note(
        RecoveryKind.repairApplied,
        'Applied $ok of ${outcomes.length} repair step(s).',
      );
      await _flushRecoveryLog();
    });
    return RepairResult(outcomes);
  }

  Future<String> _runRepair(RepairStep step) async {
    switch (step.kind) {
      case RepairKind.adoptUnregisteredFolders:
        {
          final before = _entries.length;
          await _scanInternal();
          final added = _entries.length - before;
          if (added > 0) {
            _note(
              RecoveryKind.foldersAdopted,
              'Added $added unregistered book folder(s) to the library.',
            );
          }
          return added == 0
              ? 'Nothing to add.'
              : 'Added $added book(s) to the library.';
        }
      case RepairKind.resyncBook:
        {
          final e = _entry(step.bookId!);
          _requireWritableMeta(e);
          await backend.checkAccess(e.ref, write: false);
          e.metaLoaded = false;
          await _sync(e, strictSave: true);
          await _afterChange(e);
          return 'Page list rebuilt (${e.pages.length} pages).';
        }
      case RepairKind.normalizeNames:
        {
          final e = _entry(step.bookId!);
          _requireWritableMeta(e);
          e.metaLoaded = false; // act on what is on disk, not a stale view
          await _sync(e);
          await _normalize(e);
          return 'Page file names now match their positions.';
        }
      case RepairKind.clearMissingCover:
        {
          final e = _entry(step.bookId!);
          _requireWritableMeta(e);
          e.metaLoaded = false; // act on what is on disk, not a stale view
          await _sync(e);
          final c = e.coverName;
          if (c == null) return 'No cover reference to clear.';
          if (await backend.stat(e.ref, c) != null) {
            return 'The cover image exists; nothing changed.';
          }
          e.coverName = null;
          _applyCoverRef(e, e.book.cover.colorValue);
          await _commit(e);
          _note(
            RecoveryKind.coverReferenceCleared,
            'Cover image "$c" was missing; the reference was cleared.',
            entry: e,
          );
          return 'Cover reference cleared.';
        }
      case RepairKind.preserveTempFile:
        return _preserveTemp(step);
    }
  }

  Future<String> _preserveTemp(RepairStep step) async {
    final e = _entry(step.bookId!);
    _requireWritableMeta(e);
    e.metaLoaded = false; // act on what is on disk, not a stale view
    final tmp = step.subject;
    const suffix = '.bntmp';
    if (tmp == null || !tmp.endsWith(suffix) || tmp.startsWith('.')) {
      throw const StorageException(
        StorageErrorKind.invalidName,
        'Not a recoverable temporary file',
      );
    }
    validateEntryName(tmp);
    if (await backend.stat(e.ref, tmp) == null) return 'Already handled.';
    final target = tmp.substring(0, tmp.length - suffix.length);
    validateEntryName(target);
    final tmpBytes = await backend.readBytes(e.ref, tmp);

    if (await backend.stat(e.ref, target) == null) {
      // The interrupted write's target is gone: give the content its name back.
      await backend.rename(e.ref, tmp, target);
      _note(
        RecoveryKind.tempFilePreserved,
        'Restored "$target" from its leftover temporary file.',
        entry: e,
      );
      await _sync(e);
      await _afterChange(e);
      return 'Restored "$target".';
    }
    final targetBytes = await backend.readBytes(e.ref, target);
    if (_sameBytes(tmpBytes, targetBytes)) {
      await backend.delete(e.ref, tmp);
      _note(
        RecoveryKind.tempFileRemoved,
        'Removed leftover "$tmp": identical to "$target".',
        entry: e,
      );
      return 'Removed an identical leftover copy.';
    }
    final stem = p.basenameWithoutExtension(target);
    final name = uniqueName(
      sanitizeFileStem('$stem recovered', fallback: 'Recovered'),
      await _lowerNames(e.ref),
      ext: '.txt',
    );
    await backend.rename(e.ref, tmp, name);
    _note(
      RecoveryKind.tempFilePreserved,
      'Leftover "$tmp" differs from "$target"; kept as page file "$name".',
      entry: e,
    );
    await _sync(e);
    await _normalize(e);
    return 'Kept the different content as an extra page.';
  }
}
