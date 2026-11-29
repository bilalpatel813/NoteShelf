// Backend edge cases: Windows lock retries, error mapping, atomic replace,
// and the SAF backend driven through a mocked MethodChannel (no device).
import 'dart:io';
import 'dart:typed_data';

import 'package:booknotes/data/storage/io_backend.dart';
import 'package:booknotes/data/storage/saf_backend.dart';
import 'package:booknotes/data/storage/storage_backend.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

Uint8List bytes(String s) => Uint8List.fromList(s.codeUnits);

FileSystemException fsError(int code) =>
    FileSystemException('failed', 'x', OSError('os error', code));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('IoBackend.retryLocked (Windows file locking)', () {
    test('retries a sharing violation until it succeeds', () async {
      var calls = 0;
      final r = await IoBackend.retryLocked(
        () async {
          calls++;
          if (calls < 3) throw fsError(32);
          return 'ok';
        },
        windows: true,
        step: Duration.zero,
      );
      expect(r, 'ok');
      expect(calls, 3);
    });

    test('gives up after a bounded number of attempts', () async {
      var calls = 0;
      await expectLater(
        IoBackend.retryLocked<void>(
          () async {
            calls++;
            throw fsError(33);
          },
          windows: true,
          step: Duration.zero,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(calls, 5);
    });

    test('does not retry other errors or other platforms', () async {
      var calls = 0;
      await expectLater(
        IoBackend.retryLocked<void>(
          () async {
            calls++;
            throw fsError(2);
          },
          windows: true,
          step: Duration.zero,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(calls, 1);

      calls = 0;
      await expectLater(
        IoBackend.retryLocked<void>(
          () async {
            calls++;
            throw fsError(32);
          },
          windows: false,
          step: Duration.zero,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(calls, 1);
    });
  });

  group('IoBackend.mapError', () {
    test('typed dart:io errors', () {
      const os = OSError('x', 0);
      expect(
        IoBackend.mapError(PathNotFoundException('a', os), 'r').kind,
        StorageErrorKind.notFound,
      );
      expect(
        IoBackend.mapError(PathAccessException('a', os), 'r').kind,
        StorageErrorKind.permissionDenied,
      );
      expect(
        IoBackend.mapError(PathExistsException('a', os), 'r').kind,
        StorageErrorKind.alreadyExists,
      );
    });

    test('invalid paths map to invalidName', () {
      expect(
        IoBackend.mapError(ArgumentError('bad'), 'r').kind,
        StorageErrorKind.invalidName,
      );
    });

    test('a locked file is reported as in use (Windows) or access (POSIX)', () {
      final e = IoBackend.mapError(
        fsError(Platform.isWindows ? 32 : 13),
        'r',
      );
      expect(
        e.kind,
        Platform.isWindows
            ? StorageErrorKind.io
            : StorageErrorKind.permissionDenied,
      );
    });

    test('StorageException passes through unchanged', () {
      const original = StorageException(StorageErrorKind.conflict, 'c');
      expect(identical(IoBackend.mapError(original, 'r'), original), isTrue);
    });
  });

  group('IoBackend on a real folder', () {
    late Directory tmp;
    const b = IoBackend();
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('noteshelf_p3_io_');
    });
    tearDown(() async {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    Future<void> expectKind(Future<Object?> f, StorageErrorKind k) =>
        expectLater(
          f,
          throwsA(isA<StorageException>().having((e) => e.kind, 'kind', k)),
        );

    test('missing folder / file / unusable name', () async {
      final gone = p.join(tmp.path, 'nope');
      await expectKind(b.checkAccess(gone), StorageErrorKind.notFound);
      await expectKind(b.list(gone), StorageErrorKind.notFound);
      await expectKind(
        b.writeBytes(gone, 'a.txt', bytes('x')),
        StorageErrorKind.notFound,
      );
      await expectKind(
          b.readBytes(tmp.path, 'x.txt'), StorageErrorKind.notFound);
      await expectKind(
        b.readBytes(tmp.path, '../x.txt'),
        StorageErrorKind.invalidName,
      );
    });

    test('a file where a folder is expected is invalidData', () async {
      final f = File(p.join(tmp.path, 'f.txt'))..writeAsStringSync('x');
      await expectKind(b.checkAccess(f.path), StorageErrorKind.invalidData);
    });

    test('external deletion between stat and read surfaces as notFound',
        () async {
      await b.writeBytes(tmp.path, 'a.txt', bytes('x'));
      expect(await b.stat(tmp.path, 'a.txt'), isNotNull);
      File(p.join(tmp.path, 'a.txt')).deleteSync();
      await expectKind(
          b.readBytes(tmp.path, 'a.txt'), StorageErrorKind.notFound);
      expect(await b.stat(tmp.path, 'a.txt'), isNull);
    });

    test('exclusive create and rename never replace a different file',
        () async {
      await b.writeBytes(tmp.path, 'a.txt', bytes('A'));
      await b.writeBytes(tmp.path, 'b.txt', bytes('B'));
      await expectKind(
        b.writeBytes(tmp.path, 'a.txt', bytes('new')),
        StorageErrorKind.alreadyExists,
      );
      await expectKind(
        b.rename(tmp.path, 'a.txt', 'b.txt'),
        StorageErrorKind.alreadyExists,
      );
      expect(File(p.join(tmp.path, 'a.txt')).readAsStringSync(), 'A');
      expect(File(p.join(tmp.path, 'b.txt')).readAsStringSync(), 'B');
    });

    test('overwrite replaces atomically and leaves no temp file', () async {
      await b.writeBytes(tmp.path, 'a.txt', bytes('old'));
      await b.writeBytes(tmp.path, 'a.txt', bytes('new'), overwrite: true);
      expect(File(p.join(tmp.path, 'a.txt')).readAsStringSync(), 'new');
      expect(
        tmp.listSync().map((e) => p.basename(e.path)).toList(),
        ['a.txt'],
      );
    });

    test('a failed overwrite keeps the previous content', () async {
      await b.writeBytes(tmp.path, 'a.txt', bytes('old'));
      // make the temp-file name unusable: a directory sits where it is needed
      Directory(p.join(tmp.path, 'a.txt.bntmp')).createSync();
      await expectLater(
        b.writeBytes(tmp.path, 'a.txt', bytes('new'), overwrite: true),
        throwsA(isA<StorageException>()),
      );
      expect(File(p.join(tmp.path, 'a.txt')).readAsStringSync(), 'old');
    });

    test('folder move refuses an existing destination', () async {
      final src = await b.createFolder(tmp.path, 'src');
      await b.createFolder(tmp.path, 'dst');
      await expectKind(
        b.moveFolder(src, tmp.path, 'dst'),
        StorageErrorKind.alreadyExists,
      );
      expect(Directory(src).existsSync(), isTrue);
    });
  });

  group('SafBackend through a mocked channel', () {
    const channel = MethodChannel('com.booknotes/saf');
    late List<MethodCall> calls;
    var fileExists = true;
    PlatformException? failOn;
    String? failName;

    Map<String, Object?> entry(String name) => {
          'name': name,
          'ref': 'content://t/$name',
          'isDir': false,
          'size': 3,
          'modified': 1000,
        };

    void install() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        final args = Map<Object?, Object?>.from(call.arguments as Map? ?? {});
        switch (call.method) {
          case 'stat':
            return fileExists ? entry(args['name'] as String) : null;
          case 'writeBytes':
            if (failOn != null && args['name'] == failName) throw failOn!;
            return entry(args['name'] as String);
          case 'delete':
            return null;
        }
        return null;
      });
    }

    List<String> sequence() => [
          for (final c in calls)
            '${c.method}:${(c.arguments as Map?)?['name'] ?? ''}',
        ];

    setUp(() {
      calls = [];
      fileExists = true;
      failOn = null;
      failName = null;
      install();
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('overwrite keeps a complete copy first, then writes in place',
        () async {
      await SafBackend(channel).writeBytes(
        'content://t',
        'x.txt',
        bytes('new text'),
        overwrite: true,
      );
      expect(sequence(), [
        'stat:x.txt',
        'writeBytes:x.txt.bntmp',
        'writeBytes:x.txt',
        'delete:x.txt.bntmp',
      ]);
    });

    test('an interrupted in-place write leaves the full copy behind', () async {
      failOn = PlatformException(code: 'IO_ERROR', message: 'provider died');
      failName = 'x.txt';
      await expectLater(
        SafBackend(channel).writeBytes(
          'content://t',
          'x.txt',
          bytes('new text'),
          overwrite: true,
        ),
        throwsA(
          isA<StorageException>().having(
            (e) => e.kind,
            'kind',
            StorageErrorKind.io,
          ),
        ),
      );
      final s = sequence();
      expect(s, contains('writeBytes:x.txt.bntmp'));
      expect(s.any((e) => e.startsWith('delete:')), isFalse);
    });

    test('new files and exclusive writes skip the extra copy', () async {
      fileExists = false;
      await SafBackend(channel)
          .writeBytes('content://t', 'x.txt', bytes('a'), overwrite: true);
      expect(sequence(), ['stat:x.txt', 'writeBytes:x.txt']);

      calls.clear();
      await SafBackend(channel).writeBytes('content://t', 'y.txt', bytes('a'));
      expect(sequence(), ['writeBytes:y.txt']);
    });

    test('provider error codes map to storage errors', () async {
      final expected = {
        'PERMISSION_DENIED': StorageErrorKind.permissionDenied,
        'NOT_FOUND': StorageErrorKind.notFound,
        'ALREADY_EXISTS': StorageErrorKind.alreadyExists,
        'INVALID_NAME': StorageErrorKind.invalidName,
        'INVALID_DATA': StorageErrorKind.invalidData,
        'UNSUPPORTED': StorageErrorKind.unsupported,
        'SOMETHING_ELSE': StorageErrorKind.io,
      };
      for (final entry in expected.entries) {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
          throw PlatformException(code: entry.key, message: entry.key);
        });
        await expectLater(
          SafBackend(channel).list('content://t'),
          throwsA(
            isA<StorageException>().having(
              (e) => e.kind,
              entry.key,
              entry.value,
            ),
          ),
        );
      }
    });

    test('revoked permission asks the user to reconnect', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        throw PlatformException(code: 'PERMISSION_DENIED', message: 'revoked');
      });
      await expectLater(
        SafBackend(channel).checkAccess('content://t'),
        throwsA(
          isA<StorageException>().having(
            (e) => e.needsReconnect,
            'needsReconnect',
            isTrue,
          ),
        ),
      );
    });

    test('missing native plugin is reported, not a crash', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      await expectLater(
        SafBackend(channel).list('content://t'),
        throwsA(
          isA<StorageException>().having(
            (e) => e.kind,
            'kind',
            StorageErrorKind.unsupported,
          ),
        ),
      );
    });

    test('user cancelling a picker returns null', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => null);
      expect(await SafBackend(channel).pickTree(), isNull);
      expect(await SafBackend(channel).pickOpenDocument(['image/*']), isNull);
      expect(
        await SafBackend(channel)
            .pickCreateDocument('a.zip', 'application/zip'),
        isNull,
      );
    });

    test('moving folders is unsupported and names are validated', () async {
      final b = SafBackend(channel);
      // SafBackend.moveFolder throws synchronously, so pass a closure
      await expectLater(
        () => b.moveFolder('content://t', 'content://t', 'x'),
        throwsA(isA<StorageException>()),
      );
      await expectLater(
        b.readBytes('content://t', '../x'),
        throwsA(isA<StorageException>()),
      );
    });
  });
}
