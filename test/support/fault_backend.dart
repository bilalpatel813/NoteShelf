// Test helper: wraps a real backend and fails chosen operations, like a
// revoked SAF grant, a locked Windows file or a provider error.
import 'dart:typed_data';

import 'package:booknotes/data/storage/storage_backend.dart';
import 'package:path/path.dart' as p;

class FaultInjectingBackend implements StorageBackend {
  FaultInjectingBackend(this.inner);

  final StorageBackend inner;

  /// Folders (and everything below them) that fail with permissionDenied.
  final denied = <String>{};

  /// Called before every operation: `op` is the method name. Throw a
  /// [StorageException] to fail it. Return normally to let it through.
  void Function(String op, String ref, String? name)? hook;

  void _gate(String op, String ref, [String? name]) {
    if (denied.any((d) => ref == d || p.isWithin(d, ref))) {
      throw StorageException(
        StorageErrorKind.permissionDenied,
        'denied (test)',
        ref: ref,
      );
    }
    hook?.call(op, ref, name);
  }

  @override
  Future<void> checkAccess(String r, {bool write = true}) async {
    _gate('checkAccess', r);
    return inner.checkAccess(r, write: write);
  }

  @override
  Future<String> displayName(String r) async {
    _gate('displayName', r);
    return inner.displayName(r);
  }

  @override
  Future<List<StorageEntry>> list(String r) async {
    _gate('list', r);
    return inner.list(r);
  }

  @override
  Future<StorageEntry?> stat(String r, String n) async {
    _gate('stat', r, n);
    return inner.stat(r, n);
  }

  @override
  Future<Uint8List> readBytes(String r, String n) async {
    _gate('readBytes', r, n);
    return inner.readBytes(r, n);
  }

  @override
  Future<StorageEntry> writeBytes(
    String r,
    String n,
    Uint8List b, {
    bool overwrite = false,
  }) async {
    _gate('writeBytes', r, n);
    return inner.writeBytes(r, n, b, overwrite: overwrite);
  }

  @override
  Future<void> delete(String r, String n) async {
    _gate('delete', r, n);
    return inner.delete(r, n);
  }

  @override
  Future<void> rename(String r, String n, String nn) async {
    _gate('rename', r, n);
    return inner.rename(r, n, nn);
  }

  @override
  Future<String> createFolder(String r, String n) async {
    _gate('createFolder', r, n);
    return inner.createFolder(r, n);
  }

  @override
  Future<void> moveFolder(String r, String dp, String dn) async {
    _gate('moveFolder', r, dn);
    return inner.moveFolder(r, dp, dn);
  }

  @override
  Future<void> deleteFolder(String r) async {
    _gate('deleteFolder', r);
    return inner.deleteFolder(r);
  }

  @override
  Future<Uint8List> readDocument(String r) async {
    _gate('readDocument', r);
    return inner.readDocument(r);
  }

  @override
  Future<void> writeDocument(
    String r,
    Uint8List b, {
    bool overwrite = false,
  }) async {
    _gate('writeDocument', r);
    return inner.writeDocument(r, b, overwrite: overwrite);
  }
}
