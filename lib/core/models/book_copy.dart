/// Naming for duplicated books. Pure, so UI, storage and tests share one rule.
library;

/// "Copy of <title>", made unique among [existingTitles] (case-insensitive)
/// by appending " (2)", " (3)", ... when that name is already taken.
String copyTitle(String title, Iterable<String> existingTitles) {
  final taken = {for (final t in existingTitles) t.trim().toLowerCase()};
  final base = 'Copy of ${title.trim()}';
  if (!taken.contains(base.toLowerCase())) return base;
  for (var n = 2;; n++) {
    final candidate = '$base ($n)';
    if (!taken.contains(candidate.toLowerCase())) return candidate;
  }
}
