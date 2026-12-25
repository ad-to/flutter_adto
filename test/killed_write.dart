import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Runs [body] so that every write is cut short halfway and fails, as when the
/// process is killed while writing.
Future<void> killedWhileWriting(Future<void> Function() body) =>
    IOOverrides.runZoned(
      body,
      createFile: (path) => _CutShortFile(Zone.root.run(() => File(path))),
    );

class _CutShortFile implements File {
  _CutShortFile(this._file);
  final File _file;

  @override
  String get path => _file.path;

  @override
  Future<bool> exists() => _file.exists();

  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      _file.readAsString(encoding: encoding);

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    await _file.writeAsString(contents.substring(0, contents.length ~/ 2));
    throw const FileSystemException('killed');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
