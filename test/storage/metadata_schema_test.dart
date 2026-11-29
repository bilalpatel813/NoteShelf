// Pure tests for metadata parsing, validation and migration (no I/O).
import 'package:booknotes/data/storage/metadata_schema.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> validMeta({int? version}) => {
      if (version != null) 'schemaVersion': version,
      'id': 'b1',
      'title': 'Physics',
      'pages': <Object?>[
        {'id': 'p1', 'file': 'Motion-001.txt', 'heading': 'Motion'},
        {'id': 'p2', 'file': 'Force-002.txt', 'heading': 'Force'},
      ],
      'futureField': {'keep': true},
    };

void main() {
  group('parseMetaText', () {
    test('accepts a JSON object', () {
      final r = parseMetaText('{"id":"x"}');
      expect(r.isOk, isTrue);
      expect(r.map!['id'], 'x');
    });
    test('rejects invalid JSON and non-objects without throwing', () {
      expect(parseMetaText('{ not json').isOk, isFalse);
      expect(parseMetaText('[1,2]').isOk, isFalse);
      expect(parseMetaText('').isOk, isFalse);
      expect(parseMetaText('{ not json').error, isNotNull);
    });
  });

  group('schema version', () {
    test('missing or bad version is 0', () {
      expect(metaSchemaOf({}), 0);
      expect(metaSchemaOf({'schemaVersion': 'one'}), 0);
      expect(metaSchemaOf({'schemaVersion': -3}), 0);
    });
    test('detects newer schemas', () {
      expect(
          isNewerMetaSchema({'schemaVersion': currentMetaSchema + 1}), isTrue);
      expect(isNewerMetaSchema({'schemaVersion': currentMetaSchema}), isFalse);
    });
  });

  group('validateMeta', () {
    test('a valid file has no problems', () {
      expect(validateMeta(validMeta(version: 1)), isEmpty);
    });
    test('reports missing id/title and unusable page list as fatal', () {
      final codes = validateMeta({'cover': 3}).map((p) => p.code).toSet();
      expect(codes, containsAll(['missingId', 'missingTitle', 'invalidCover']));
      expect(codes, contains('missingPages'));
      expect(
        validateMeta({'id': 'a', 'title': 't', 'pages': 'x'})
            .any((p) => p.fatal),
        isTrue,
      );
    });
    test('reports duplicate ids, duplicate files and broken entries', () {
      final m = validMeta(version: 1);
      (m['pages']! as List).addAll([
        {'id': 'p1', 'file': 'Other-003.txt'},
        {'id': 'p9', 'file': 'motion-001.txt'},
        'junk',
        {'id': '', 'file': 'x.txt'},
      ]);
      final codes = validateMeta(m).map((p) => p.code).toList();
      expect(codes, contains('duplicatePageId'));
      expect(codes, contains('duplicatePageFile'));
      expect(codes.where((c) => c == 'invalidPageEntry').length, 2);
    });
  });

  group('migrateMeta', () {
    test('v0 -> current stamps the version, keeps content, input untouched',
        () {
      final input = validMeta();
      final m = migrateMeta(input);
      expect(m.changed, isTrue);
      expect(m.from, 0);
      expect(m.to, currentMetaSchema);
      expect(m.data['schemaVersion'], currentMetaSchema);
      expect(m.data['title'], 'Physics');
      expect((m.data['pages']! as List).length, 2);
      expect(m.data['futureField'], {'keep': true});
      expect(input.containsKey('schemaVersion'), isFalse); // original intact
      expect(m.steps, isNotEmpty);
    });

    test('current version needs no migration', () {
      final m = migrateMeta(validMeta(version: currentMetaSchema));
      expect(m.changed, isFalse);
      expect(m.steps, isEmpty);
    });

    test('newer schema is refused, never downgraded', () {
      expect(
        () => migrateMeta(validMeta(version: currentMetaSchema + 1)),
        throwsA(isA<MetaMigrationException>()),
      );
    });

    test('a result that fails validation is refused', () {
      expect(
        () => migrateMeta({'id': 'a', 'title': 't'}), // no page list
        throwsA(isA<MetaMigrationException>()),
      );
    });
  });
}
