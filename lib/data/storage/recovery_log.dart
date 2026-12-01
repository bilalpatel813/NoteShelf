/// Phase 3 - a small record of everything the storage layer repaired or
/// recovered on its own (or on the user's request).
///
/// BookStore keeps the most recent events in memory and persists them to
/// `<library>/recovery-log.json` (best effort: a failing log write never fails
/// a user operation).
library;

enum RecoveryKind {
  metadataRebuilt,
  metadataMigrated,
  metadataMigrationFailed,
  metadataNewerSchema,
  missingPageReferenceDropped,
  orphanPageAdopted,
  interruptedRenameRecovered,
  registryNewerVersion,
  registryRebuilt,
  stagingCleaned,
  trashRestored,
  trashDeleted,
  tempFilePreserved,
  tempFileRemoved,
  coverReferenceCleared,
  foldersAdopted,
  booksRestored,
  restoreRolledBack,
  bookRelinked,
  bookRelocated,
  repairApplied,
}

class RecoveryEvent {
  const RecoveryEvent({
    required this.time,
    required this.kind,
    required this.message,
    this.bookId,
    this.bookTitle,
  });

  final DateTime time;
  final RecoveryKind kind;
  final String message;
  final String? bookId;
  final String? bookTitle;

  Map<String, Object?> toJson() => {
        'time': time.toIso8601String(),
        'kind': kind.name,
        'message': message,
        if (bookId != null) 'bookId': bookId,
        if (bookTitle != null) 'bookTitle': bookTitle,
      };

  /// Null when [raw] is not a usable record (the log file is advisory).
  static RecoveryEvent? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final time =
        raw['time'] is String ? DateTime.tryParse(raw['time'] as String) : null;
    final kind = RecoveryKind.values
        .where((k) => k.name == raw['kind'])
        .cast<RecoveryKind?>()
        .firstOrNull;
    final message = raw['message'];
    if (time == null || kind == null || message is! String) return null;
    return RecoveryEvent(
      time: time,
      kind: kind,
      message: message,
      bookId: raw['bookId'] is String ? raw['bookId'] as String : null,
      bookTitle: raw['bookTitle'] is String ? raw['bookTitle'] as String : null,
    );
  }
}

const int maxRecoveryEvents = 200;
