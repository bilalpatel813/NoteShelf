// T2 storage tests. They use real temp directories through IoBackend; no
// Flutter plugins or devices are needed. Run: flutter test test/storage
//
// SAF (Android) is NOT covered here: it needs a device (see report).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:booknotes/core/contracts/contracts.dart';
import 'package:booknotes/core/models/book.dart';
import 'package:booknotes/data/storage/book_store.dart';
import 'package:booknotes/data/storage/book_transfer.dart';
import 'package:booknotes/data/storage/io_backend.dart';
import 'package:booknotes/data/storage/storage_backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

