/// Phase 3 - booknotes.json schema versioning, validation and migration.
///
/// Pure functions only (no I/O) so they are cheap to unit-test. BookStore
/// decides when to call them and owns every file write.
///
/// Versions:
///  * 0  - no `schemaVersion` key (hand-made file, or written before the key
///         existed). Structurally identical to v1.
///  * 1  - current. Written by every NoteShelf build that knows about versions.
///  * >1 - written by a NEWER NoteShelf. We read it as far as we understand it
///         but never rewrite it (that would drop fields we do not know).
library;

import 'dart:convert';

/// Schema version this build writes.
const int currentMetaSchema = 1;

/// Top-level keys this build understands. Everything else is preserved
/// verbatim when the file is rewritten.
const Set<String> knownMetaKeys = {
  'schemaVersion',
  'id',
  'title',
  'subject',
  'createdAt',
  'modifiedAt',
  'cover',
  'lastOpenedPage',
  'lastOpenedAt',
  'preferredReadingMode',
  'fontSettings',
  'pages',
};

class MetaParseResult {
  const MetaParseResult.ok(this.map) : error = null;
  const MetaParseResult.failed(this.error) : map = null;

  final Map<String, Object?>? map;
  final String? error;
  bool get isOk => map != null;
}

/// Parses already-decoded JSON text. Never throws.
MetaParseResult parseMetaText(String text) {
  try {
    final decoded = jsonDecode(text);
    if (decoded is! Map) {
      return const MetaParseResult.failed('Metadata is not a JSON object');
    }
    return MetaParseResult.ok(Map<String, Object?>.from(decoded));
  } on FormatException catch (e) {
    return MetaParseResult.failed('Invalid JSON: ${e.message}');
  } catch (e) {
    return MetaParseResult.failed('Unreadable metadata: $e');
  }
}

/// 0 when the key is missing or not a non-negative number.
int metaSchemaOf(Map<String, Object?> j) {
  final v = j['schemaVersion'];
  if (v is num && v >= 0) return v.toInt();
  return 0;
}

bool isNewerMetaSchema(Map<String, Object?> j) =>
    metaSchemaOf(j) > currentMetaSchema;

class MetaProblem {
  const MetaProblem(this.code, this.message, {this.fatal = false, this.index});

  /// Stable machine-readable code, e.g. `missingId`, `invalidPageEntry`.
  final String code;
  final String message;

  /// A fatal problem means the metadata cannot be used as a page list at all.
  final bool fatal;

  /// Index into `pages` when the problem is about one entry.
  final int? index;
}

/// Structural validation of a parsed metadata map. Does not look at the
/// folder contents (the integrity checker does that).
List<MetaProblem> validateMeta(Map<String, Object?> j) {
  final out = <MetaProblem>[];
  final id = j['id'];
  if (id is! String || id.trim().isEmpty) {
    out.add(const MetaProblem('missingId', 'Book id is missing'));
  }
  final title = j['title'];
  if (title is! String || title.trim().isEmpty) {
    out.add(const MetaProblem('missingTitle', 'Book title is missing'));
  }
  final cover = j['cover'];
  if (cover != null && cover is! Map) {
    out.add(const MetaProblem('invalidCover', 'Cover entry is not an object'));
  }
  final pages = j['pages'];
  if (pages == null) {
    out.add(
      const MetaProblem('missingPages', 'Page list is missing', fatal: true),
    );
  } else if (pages is! List) {
    out.add(
      const MetaProblem(
        'pagesNotList',
        'Page list is not a list',
        fatal: true,
      ),
    );
  } else {
    final ids = <String>{};
    final files = <String>{};
    for (var i = 0; i < pages.length; i++) {
      final r = pages[i];
      if (r is! Map) {
        out.add(
          MetaProblem(
            'invalidPageEntry',
            'Page entry ${i + 1} is not an object',
            index: i,
          ),
        );
        continue;
      }
      final pid = r['id'];
      final file = r['file'];
      if (pid is! String || pid.isEmpty || file is! String || file.isEmpty) {
        out.add(
          MetaProblem(
            'invalidPageEntry',
            'Page entry ${i + 1} has no id or file name',
            index: i,
          ),
        );
        continue;
      }
      if (!ids.add(pid)) {
        out.add(
          MetaProblem(
            'duplicatePageId',
            'Page id "$pid" is used more than once',
            index: i,
          ),
        );
      }
      if (!files.add(file.toLowerCase())) {
        out.add(
          MetaProblem(
            'duplicatePageFile',
            'File "$file" is listed more than once',
            index: i,
          ),
        );
      }
    }
  }
  return out;
}

class MetaMigration {
  const MetaMigration({
    required this.data,
    required this.from,
    required this.to,
    required this.steps,
  });

  /// Migrated copy. The input map is never modified.
  final Map<String, Object?> data;
  final int from;
  final int to;
  final List<String> steps;
  bool get changed => from != to;
}

class MetaMigrationException implements Exception {
  const MetaMigrationException(this.message);
  final String message;
  @override
  String toString() => 'MetaMigrationException: $message';
}

typedef _MigrationStep = Map<String, Object?> Function(Map<String, Object?>);

/// from-version -> step that produces from+1. Add an entry here (and bump
/// [currentMetaSchema]) when the format really changes.
final Map<int, ({String label, _MigrationStep run})> _migrations = {
  0: (
    label: 'v0 -> v1: stamp schemaVersion (structure is unchanged)',
    run: (m) => {...m},
  ),
};

/// Migrates [input] up to [currentMetaSchema].
///
/// Throws [MetaMigrationException] when the file is newer than this build,
/// when a step is missing, or when the result fails validation. The caller
/// keeps the original file in that case.
MetaMigration migrateMeta(Map<String, Object?> input) {
  final from = metaSchemaOf(input);
  if (from > currentMetaSchema) {
    throw MetaMigrationException(
      'Metadata schema v$from is newer than this app understands '
      '(v$currentMetaSchema).',
    );
  }
  // Deep copy: migration steps must never mutate the original.
  var data = Map<String, Object?>.from(
    jsonDecode(jsonEncode(input)) as Map,
  );
  final steps = <String>[];
  var v = from;
  while (v < currentMetaSchema) {
    final step = _migrations[v];
    if (step == null) {
      throw MetaMigrationException('No migration from schema v$v.');
    }
    data = step.run(data);
    v++;
    data['schemaVersion'] = v;
    steps.add(step.label);
  }
  final fatal = validateMeta(data).where((p) => p.fatal).toList();
  if (fatal.isNotEmpty) {
    throw MetaMigrationException(
      'Migrated metadata is not valid: ${fatal.first.message}.',
    );
  }
  return MetaMigration(data: data, from: from, to: v, steps: steps);
}
