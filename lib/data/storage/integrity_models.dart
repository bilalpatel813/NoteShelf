/// Phase 3 - data model for the library integrity checker and its repairs.
///
/// Nothing here touches storage. [IntegrityChecker] (library_integrity.dart)
/// produces an [IntegrityReport]; [RepairPlan.fromIssues] turns the repairable
/// issues into a reviewable list of steps; BookStore applies a plan.
library;

enum IssueSeverity { info, warning, error }

enum IntegrityCode {
  // folder / access
  bookFolderMissing,
  linkedFolderMissing,
  linkedPermissionLost,
  folderUnreadable,
  duplicateLinkedFolder,
  unregisteredFolder,
  // metadata
  metadataMissing,
  metadataCorrupt,
  metadataLegacySchema,
  metadataNewerSchema,
  metadataMissingField,
  metadataIdMismatch,
  // pages
  invalidPageList,
  invalidPageEntry,
  duplicatePageId,
  duplicatePageFile,
  invalidPageReference,
  pageFileMissing,
  orphanPageFile,
  interruptedRename,
  pageNameOutOfSequence,
  // files
  strayTempFile,
  coverMissing,
  coverInvalid,
  unexpectedFile,
  corruptBackupPresent,
  // trash
  trashEntryDamaged,
}

enum RepairKind {
  /// Re-read the folder and reconcile booknotes.json with it.
  resyncBook,

  /// Rename page files so names match page positions.
  normalizeNames,

  /// Drop the reference to a cover image that no longer exists.
  clearMissingCover,

  /// Keep or tidy a leftover `*.txt.bntmp` file without losing its content.
  preserveTempFile,

  /// Register book folders found in Books/ but missing from the registry.
  adoptUnregisteredFolders,
}

extension IntegrityCodeInfo on IntegrityCode {
  IssueSeverity get severity => switch (this) {
        IntegrityCode.bookFolderMissing ||
        IntegrityCode.linkedFolderMissing ||
        IntegrityCode.linkedPermissionLost ||
        IntegrityCode.folderUnreadable ||
        IntegrityCode.metadataCorrupt ||
        IntegrityCode.pageFileMissing =>
          IssueSeverity.error,
        IntegrityCode.metadataLegacySchema ||
        IntegrityCode.pageNameOutOfSequence ||
        IntegrityCode.unexpectedFile ||
        IntegrityCode.corruptBackupPresent =>
          IssueSeverity.info,
        _ => IssueSeverity.warning,
      };

  /// The repair that fixes this problem, or null when it cannot be repaired
  /// without a decision only the user can make.
  RepairKind? get repair => switch (this) {
        IntegrityCode.metadataMissing ||
        IntegrityCode.metadataCorrupt ||
        IntegrityCode.metadataLegacySchema ||
        IntegrityCode.metadataMissingField ||
        IntegrityCode.invalidPageList ||
        IntegrityCode.invalidPageEntry ||
        IntegrityCode.duplicatePageId ||
        IntegrityCode.duplicatePageFile ||
        IntegrityCode.invalidPageReference ||
        IntegrityCode.pageFileMissing ||
        IntegrityCode.orphanPageFile ||
        IntegrityCode.interruptedRename ||
        IntegrityCode.coverInvalid =>
          RepairKind.resyncBook,
        IntegrityCode.pageNameOutOfSequence => RepairKind.normalizeNames,
        IntegrityCode.coverMissing => RepairKind.clearMissingCover,
        IntegrityCode.strayTempFile => RepairKind.preserveTempFile,
        IntegrityCode.unregisteredFolder => RepairKind.adoptUnregisteredFolders,
        _ => null,
      };

  String get title => switch (this) {
        IntegrityCode.bookFolderMissing => 'Book folder missing',
        IntegrityCode.linkedFolderMissing => 'Linked folder not found',
        IntegrityCode.linkedPermissionLost => 'Folder permission lost',
        IntegrityCode.folderUnreadable => 'Folder unreadable',
        IntegrityCode.duplicateLinkedFolder => 'Folder linked twice',
        IntegrityCode.unregisteredFolder => 'Folder not in library',
        IntegrityCode.metadataMissing => 'Metadata missing',
        IntegrityCode.metadataCorrupt => 'Metadata corrupt',
        IntegrityCode.metadataLegacySchema => 'Older metadata format',
        IntegrityCode.metadataNewerSchema => 'Newer metadata format',
        IntegrityCode.metadataMissingField => 'Metadata incomplete',
        IntegrityCode.metadataIdMismatch => 'Book id mismatch',
        IntegrityCode.invalidPageList => 'Page list invalid',
        IntegrityCode.invalidPageEntry => 'Page entry invalid',
        IntegrityCode.duplicatePageId => 'Duplicate page id',
        IntegrityCode.duplicatePageFile => 'Duplicate page file',
        IntegrityCode.invalidPageReference => 'Invalid page reference',
        IntegrityCode.pageFileMissing => 'Page file missing',
        IntegrityCode.orphanPageFile => 'Unlisted TXT file',
        IntegrityCode.interruptedRename => 'Interrupted rename',
        IntegrityCode.pageNameOutOfSequence => 'Page names out of order',
        IntegrityCode.strayTempFile => 'Leftover temporary file',
        IntegrityCode.coverMissing => 'Cover image missing',
        IntegrityCode.coverInvalid => 'Cover reference invalid',
        IntegrityCode.unexpectedFile => 'Unexpected file',
        IntegrityCode.corruptBackupPresent => 'Saved copy of damaged file',
        IntegrityCode.trashEntryDamaged => 'Damaged Trash entry',
      };
}

class IntegrityIssue {
  const IntegrityIssue({
    required this.code,
    required this.message,
    this.bookId,
    this.bookTitle,
    this.subject,
    this.repairNote,
  });

  final IntegrityCode code;
  final String message;

  /// Null for library-level issues (unregistered folder, Trash entries).
  final String? bookId;
  final String? bookTitle;

  /// File or folder name the issue is about.
  final String? subject;

  /// Extra explanation shown with the repair, e.g. what is kept.
  final String? repairNote;

  IssueSeverity get severity => code.severity;
  RepairKind? get repair => code.repair;
  bool get repairable => repair != null;

  /// Stable within one report; used to select issues for repair.
  String get id => '${bookId ?? '-'}|${code.name}|${subject ?? ''}';
}

class IntegrityReport {
  const IntegrityReport({
    required this.generatedAt,
    required this.booksChecked,
    required this.issues,
  });

  final DateTime generatedAt;
  final int booksChecked;
  final List<IntegrityIssue> issues;

  int count(IssueSeverity s) => issues.where((i) => i.severity == s).length;
  int get errorCount => count(IssueSeverity.error);
  int get warningCount => count(IssueSeverity.warning);
  int get infoCount => count(IssueSeverity.info);

  /// True when there is nothing worse than informational notes.
  bool get isHealthy => errorCount == 0 && warningCount == 0;

  List<IntegrityIssue> forBook(String bookId) =>
      issues.where((i) => i.bookId == bookId).toList();

  List<IntegrityIssue> get repairable =>
      issues.where((i) => i.repairable).toList();
  List<IntegrityIssue> get notRepairable =>
      issues.where((i) => !i.repairable).toList();

  bool get hasErrors => errorCount > 0;
}

class RepairStep {
  const RepairStep({
    required this.kind,
    required this.description,
    this.bookId,
    this.bookTitle,
    this.subject,
    this.issueIds = const [],
    this.removesReferences = false,
  });

  final RepairKind kind;
  final String description;
  final String? bookId;
  final String? bookTitle;

  /// Temp-file name for [RepairKind.preserveTempFile].
  final String? subject;
  final List<String> issueIds;

  /// True when the step drops metadata entries (page references whose file is
  /// gone). The files themselves are never deleted by any repair.
  final bool removesReferences;

  String get key => '${kind.name}|${bookId ?? ''}|${subject ?? ''}';
}

class RepairPlan {
  const RepairPlan(this.steps);

  final List<RepairStep> steps;
  bool get isEmpty => steps.isEmpty;
  bool get removesReferences => steps.any((s) => s.removesReferences);

  /// Builds the preview. [onlyIssueIds] limits it to the issues the user
  /// ticked; null means every repairable issue. Equal steps are merged, so
  /// applying a plan twice does the same as applying it once.
  factory RepairPlan.fromIssues(
    Iterable<IntegrityIssue> issues, {
    Set<String>? onlyIssueIds,
  }) {
    final byKey = <String, RepairStep>{};
    for (final issue in issues) {
      final kind = issue.repair;
      if (kind == null) continue;
      if (onlyIssueIds != null && !onlyIssueIds.contains(issue.id)) continue;
      final subject =
          kind == RepairKind.preserveTempFile ? issue.subject : null;
      final key = '${kind.name}|${issue.bookId ?? ''}|${subject ?? ''}';
      final removes = issue.code == IntegrityCode.pageFileMissing;
      final existing = byKey[key];
      if (existing == null) {
        byKey[key] = RepairStep(
          kind: kind,
          description: _describe(kind, subject),
          bookId: issue.bookId,
          bookTitle: issue.bookTitle,
          subject: subject,
          issueIds: [issue.id],
          removesReferences: removes,
        );
      } else {
        byKey[key] = RepairStep(
          kind: kind,
          description: existing.description,
          bookId: existing.bookId,
          bookTitle: existing.bookTitle,
          subject: existing.subject,
          issueIds: [...existing.issueIds, issue.id],
          removesReferences: existing.removesReferences || removes,
        );
      }
    }
    final steps = byKey.values.toList()
      ..sort((a, b) => a.kind.index.compareTo(b.kind.index));
    return RepairPlan(List.unmodifiable(steps));
  }

  static String _describe(RepairKind kind, String? subject) => switch (kind) {
        RepairKind.resyncBook =>
          'Re-read the folder and rebuild the page list. Entries whose file '
              'is gone are dropped from the list; TXT files that are not '
              'listed are added as pages. No page file is deleted or changed.',
        RepairKind.normalizeNames =>
          'Rename page files so every name matches its position '
              '(Heading-001.txt, ...). Page text is not changed.',
        RepairKind.clearMissingCover =>
          'Stop using the cover image that no longer exists; the generated '
              'cover is shown instead.',
        RepairKind.preserveTempFile =>
          'Handle the leftover file "${subject ?? ''}": removed only if it is '
              'identical to the page, otherwise kept as an extra page so '
              'nothing is lost.',
        RepairKind.adoptUnregisteredFolders =>
          'Add book folders found in the library but not registered.',
      };
}

class RepairOutcome {
  const RepairOutcome(this.step,
      {required this.success, required this.message});
  final RepairStep step;
  final bool success;
  final String message;
}

class RepairResult {
  const RepairResult(this.outcomes);
  final List<RepairOutcome> outcomes;
  bool get allSucceeded => outcomes.every((o) => o.success);
  int get succeeded => outcomes.where((o) => o.success).length;
  int get failed => outcomes.length - succeeded;
}

/// Thrown when the user cancels a long-running check, backup or restore.
class OperationCancelled implements Exception {
  const OperationCancelled([this.message = 'Cancelled']);
  final String message;
  @override
  String toString() => 'OperationCancelled: $message';
}
