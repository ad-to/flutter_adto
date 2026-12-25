import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'identifier_channel.dart';

/// Write [contents] to a temporary file beside [file], then rename it over
/// [file]: the rename is atomic, so a process killed mid-write leaves the old
/// file whole. Callers write one at a time, as the temporary file is shared.
Future<void> writeAtomically(File file, String contents) async {
  final temp = File('${file.path}.tmp');
  await temp.writeAsString(contents, flush: true);
  await temp.rename(file.path);
}

/// The SDK's private, backup-excluded directory.
///
/// Every piece of SDK state — the install sentinel, the persisted SDK
/// state and the event queue — lives here. Earlier builds kept them in the app
/// documents directory, which Android Auto Backup and iCloud restore copy
/// onto a FRESH install: a restored `tracked` sentinel then suppressed the
/// install POST for good. AppsFlyer
/// excludes its preferences from backup and Adjust marks its state files
/// with `NSURLIsExcludedFromBackupKey`; this does the same:
///
///  - Android: `Context.getNoBackupFilesDir()` (via the identifier channel),
///    excluded from both key/value backup and Auto Backup by the platform.
///  - iOS: the Application Support directory with
///    `NSURLIsExcludedFromBackupKey` set on our subfolder (the key applies
///    to the folder's contents).
///  - elsewhere: the Application Support directory.
///
/// There is no fallback to another folder: a saved opt-out would not be
/// found there, and "nothing saved" would turn collection on. If this one
/// can't be resolved, [directory] throws and the next call tries again.
///
/// Resolved once per process; tests inject a temp directory.
class SdkStorage {
  SdkStorage._internal();
  static final SdkStorage _instance = SdkStorage._internal();

  factory SdkStorage() => _instance;

  static const String _subfolder = 'adto';

  Future<Directory>? _directory;
  Future<Directory> Function()? _override;

  /// Tests: take the Android path on the host machine.
  @visibleForTesting
  static bool? debugIsAndroid;

  /// The storage directory, created on first use.
  Future<Directory> directory() =>
      _directory ??= _resolve().onError<Object>((error, stack) {
        _directory = null;
        Error.throwWithStackTrace(error, stack);
      });

  Future<Directory> _resolve() async {
    final override = _override;
    if (override != null) return override();
    final Directory base;
    if (debugIsAndroid ?? Platform.isAndroid) {
      final noBackup = await IdentifierChannel().getNoBackupDirectory();
      if (noBackup == null) {
        throw const FileSystemException('The no-backup directory is unknown');
      }
      base = Directory(noBackup);
    } else {
      base = await getApplicationSupportDirectory();
    }
    final dir = Directory('${base.path}/$_subfolder');
    try {
      await dir.create(recursive: true);
    } catch (_) {}
    if (Platform.isIOS) {
      // Best effort: a failed flag leaves the files backed up, which is
      // what earlier builds did everywhere — never worse than before.
      await IdentifierChannel().excludeFromBackup(dir.path);
    }
    return dir;
  }

  /// Tests: point every store at a temp directory (null restores the
  /// platform resolution). Resets the cached resolution either way.
  @visibleForTesting
  void overrideForTest(Future<Directory> Function()? provider) {
    _override = provider;
    _directory = null;
  }
}
