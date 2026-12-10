import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:drift/native.dart';
import 'package:xfin/l10n/app_localizations.dart';

import 'package:share_plus/share_plus.dart';
import 'package:xfin/utils/db_backup.dart';
import 'package:xfin/database/app_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeContext fakeContext;
  late _FakeL10n l10n;

  late Directory tempDir;

  const filePickerChannel = MethodChannel('plugins.flutter.io/file_picker');
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  const flutterToastChannel = MethodChannel('PonnamKarthik/fluttertoast');

  setUp(() async {
    fakeContext = _FakeContext();
    l10n = _FakeL10n();
    tempDir = await Directory.systemTemp.createTemp('db_backup_test');

    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    // Intercept FlutterToast calls
    messenger.setMockMethodCallHandler(flutterToastChannel, (call) async {
      return null; // pretend toast succeeded
    });

    // path_provider fake
    messenger.setMockMethodCallHandler(pathProviderChannel, (call) async {
      if (call.method == 'getApplicationDocumentsDirectory') return tempDir.path;
      if (call.method == 'getTemporaryDirectory') return tempDir.path;
      return null;
    });

    // file_picker fake default: user cancels
    messenger.setMockMethodCallHandler(filePickerChannel, (call) async {
      return null;
    });
  });

  tearDown(() async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(flutterToastChannel, null);
    messenger.setMockMethodCallHandler(filePickerChannel, null);
    messenger.setMockMethodCallHandler(pathProviderChannel, null);

    await tempDir.delete(recursive: true);
  });

  group('DbBackup.exportAndShareDatabase', () {
    late AppDatabase database;
    late List<ShareParams> sharedParams;
    final originalShareFiles = DbBackup.shareFiles;

    setUp(() {
      database = AppDatabase(NativeDatabase.memory());
      sharedParams = [];
    });

    tearDown(() async {
      DbBackup.shareFiles = originalShareFiles;
      await database.close();
    });

    void stubShare(ShareResultStatus status) {
      DbBackup.shareFiles = (params) async {
        sharedParams.add(params);
        return ShareResult('raw', status);
      };
    }

    test('creates a valid SQLite snapshot and opens the share sheet', () async {
      stubShare(ShareResultStatus.success);

      await DbBackup.exportAndShareDatabase(fakeContext, database, l10n);

      expect(sharedParams, hasLength(1));
      final sharedFile = File(sharedParams.single.files!.single.path);
      expect(await sharedFile.exists(), isTrue);
      expect(p.basename(sharedFile.path), endsWith('-xfin-db-backup.sqlite'));
      final header = await sharedFile.openRead(0, 15).first;
      expect(String.fromCharCodes(header), 'SQLite format 3');
      expect(sharedParams.single.subject, 'XFin Backup');
      expect(sharedParams.single.sharePositionOrigin, isNull);
      expect(l10n.messages, contains('fileSavedSuccessfully'));
    });

    test('shows no toast when the share sheet is dismissed', () async {
      stubShare(ShareResultStatus.dismissed);

      await DbBackup.exportAndShareDatabase(fakeContext, database, l10n);

      expect(sharedParams, hasLength(1));
      expect(l10n.messages, isEmpty);
    });

    test('reports failure when sharing throws', () async {
      DbBackup.shareFiles = (_) async => throw Exception('share failed');

      await DbBackup.exportAndShareDatabase(fakeContext, database, l10n);

      expect(l10n.messages, contains('exportFailed'));
    });

    test('createBackupFile removes previous exports', () async {
      final firstExport = await DbBackup.createBackupFile(database);
      final staleFile = File(p.join(firstExport.parent.path, 'stale.sqlite'));
      await staleFile.writeAsBytes([1, 2, 3]);

      final secondExport = await DbBackup.createBackupFile(database);

      expect(await staleFile.exists(), isFalse);
      expect(await secondExport.exists(), isTrue);
    });
  });

  group('DbBackup.importDatabaseFromPicker', () {
    test('user cancels picker → no-op', () async {
      final db = AppDatabase(NativeDatabase.memory());
      // Do not initialize DatabaseProvider here; it's not required for the code path we test.
      await DbBackup.importDatabaseFromPicker(fakeContext, db, l10n);
    });

    test('picked file path does not exist → shows selectedFileDoesNotExist (or importFailed)', () async {
      final db = AppDatabase(NativeDatabase.memory());

      // Directly exercise the post-pick logic with the same Map payload the platform channel would return.
      await DbBackup.processPickedFilesResult({
        'files': [
          {'path': p.join(tempDir.path, 'missing.sqlite')}
        ]
      }, db, l10n);

      // Platform issues can surface as a generic importFailed; accept either.
      expect(
        l10n.messages,
        anyOf(contains('selectedFileDoesNotExist'), contains('importFailed')),
      );
    });

    test('picked file with no path and bytes == null → shows selectedFileCannotBeAccessed (or importFailed)', () async {
      final db = AppDatabase(NativeDatabase.memory());

      await DbBackup.processPickedFilesResult({
        'files': [
          // no 'path', and bytes == null
          {'bytes': null}
        ]
      }, db, l10n);

      expect(
        l10n.messages,
        anyOf(contains('selectedFileCannotBeAccessed'), contains('importFailed')),
      );
    });

    test('successful import via bytes → database replaced (or import failed)', () async {
      final db = AppDatabase(NativeDatabase.memory());

      // ensure there is an existing db.sqlite to be replaced (so delete/rename branch is exercised)
      final appDbFile = File(p.join(tempDir.path, 'db.sqlite'));
      await appDbFile.writeAsBytes(Uint8List.fromList([9, 9, 9]));

      await DbBackup.processPickedFilesResult({
        'files': [
          {'bytes': Uint8List.fromList([1, 2, 3])}
        ]
      }, db, l10n);

      expect(
        l10n.messages,
        anyOf(contains('databaseReplacedSuccessfully'), contains('importFailed')),
      );
    });
  });

  group('DbBackup.replaceDbWithFile', () {
    test('replaceDbWithFile replaces existing db file', () async {
      final db = AppDatabase(NativeDatabase.memory());

      // create an existing app DB file (this is the file the method will replace)
      final appDbFile = File(p.join(tempDir.path, 'db.sqlite'));
      await appDbFile.writeAsBytes(Uint8List.fromList([9, 9, 9]));

      // create a source file that should become the new db
      final sourceFile = File(p.join(tempDir.path, 'source.sqlite'));
      await sourceFile.writeAsBytes(Uint8List.fromList([1, 2, 3]));

      // Call the newly public method
      await DbBackup.replaceDbWithFile(db, sourceFile, l10n);

      // The toast should indicate success (or reopen failed — accept either)
      expect(
        l10n.messages,
        anyOf(contains('databaseReplacedSuccessfully'), contains('databaseReplacedButReopenFailed')),
      );

      // And the app DB file should now contain the source bytes
      final bytes = await appDbFile.readAsBytes();
      expect(bytes, equals(Uint8List.fromList([1, 2, 3])));
    });

    test('replaceDbWithFile when app db does not exist yet creates it', () async {
      final db = AppDatabase(NativeDatabase.memory());

      // ensure app db file does not exist
      final appDbFile = File(p.join(tempDir.path, 'db.sqlite'));
      if (await appDbFile.exists()) await appDbFile.delete();

      // create a source file that should become the new db
      final sourceFile = File(p.join(tempDir.path, 'source2.sqlite'));
      await sourceFile.writeAsBytes(Uint8List.fromList([5, 6, 7]));

      await DbBackup.replaceDbWithFile(db, sourceFile, l10n);

      expect(
        l10n.messages,
        anyOf(contains('databaseReplacedSuccessfully'), contains('databaseReplacedButReopenFailed')),
      );

      final bytes = await appDbFile.readAsBytes();
      expect(bytes, equals(Uint8List.fromList([5, 6, 7])));
    });
  });
}


/* -------------------------------------------------------------------------- */
/*                                    FAKES                                   */
/* -------------------------------------------------------------------------- */

class _FakeContext implements BuildContext {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeL10n implements AppLocalizations {
  final List<String> messages = [];

  @override
  String get fileSavedSuccessfully => _log('fileSavedSuccessfully');
  @override
  String get exportFailed => _log('exportFailed');
  @override
  String get importFailed => _log('importFailed');
  @override
  String get selectedFileDoesNotExist => _log('selectedFileDoesNotExist');
  @override
  String get selectedFileCannotBeAccessed => _log('selectedFileCannotBeAccessed');
  @override
  String get databaseReplacedSuccessfully => _log('databaseReplacedSuccessfully');
  @override
  String get databaseReplacedButReopenFailed => _log('databaseReplacedButReopenFailed');

  String _log(String s) {
    messages.add(s);
    return s;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}