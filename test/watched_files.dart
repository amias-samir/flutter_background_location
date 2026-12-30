import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Tells when code is waiting for a file.
///
/// Nothing else does: a question to the system about a file is answered on a
/// thread of its own, at a time that depends on how busy the computer is. A
/// test that only waits a few turns can go on while the code it tests still
/// reads a file, and then finds half of what that code was about to store.
final class WatchedFiles {
  /// Questions about a file that are not answered yet.
  int running = 0;

  /// Questions asked so far.
  int asked = 0;

  /// Runs [body], and counts what every [File] made in it asks the system.
  R run<R>(R Function() body) => IOOverrides.runZoned(
        body,
        createFile: (path) => _WatchedFile(this, unwatched(path)),
      );

  /// The file itself, for a look of the test's own that nothing counts.
  static File unwatched(String path) => Zone.root.run(() => File(path));

  Future<T> _wait<T>(Future<T> answer) {
    asked += 1;
    running += 1;
    return answer.whenComplete(() => running -= 1);
  }
}

final class _WatchedFile implements File {
  _WatchedFile(this._files, this._file);

  final WatchedFiles _files;
  final File _file;

  File _same(File file) => _WatchedFile(_files, file);

  Future<T> _wait<T>(Future<T> answer) => _files._wait(answer);

  @override
  String get path => _file.path;

  @override
  Uri get uri => _file.uri;

  @override
  bool get isAbsolute => _file.isAbsolute;

  @override
  File get absolute => _same(_file.absolute);

  @override
  Directory get parent => _file.parent;

  @override
  Future<bool> exists() => _wait(_file.exists());

  @override
  bool existsSync() => _file.existsSync();

  @override
  Future<FileStat> stat() => _wait(_file.stat());

  @override
  FileStat statSync() => _file.statSync();

  @override
  Future<String> resolveSymbolicLinks() => _wait(_file.resolveSymbolicLinks());

  @override
  String resolveSymbolicLinksSync() => _file.resolveSymbolicLinksSync();

  @override
  Stream<FileSystemEvent> watch({
    int events = FileSystemEvent.all,
    bool recursive = false,
  }) =>
      _file.watch(events: events, recursive: recursive);

  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) =>
      _wait(_file.create(recursive: recursive, exclusive: exclusive))
          .then(_same);

  @override
  void createSync({bool recursive = false, bool exclusive = false}) =>
      _file.createSync(recursive: recursive, exclusive: exclusive);

  @override
  Future<File> rename(String newPath) =>
      _wait(_file.rename(newPath)).then(_same);

  @override
  File renameSync(String newPath) => _same(_file.renameSync(newPath));

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      _wait(_file.delete(recursive: recursive));

  @override
  void deleteSync({bool recursive = false}) =>
      _file.deleteSync(recursive: recursive);

  @override
  Future<File> copy(String newPath) => _wait(_file.copy(newPath)).then(_same);

  @override
  File copySync(String newPath) => _same(_file.copySync(newPath));

  @override
  Future<int> length() => _wait(_file.length());

  @override
  int lengthSync() => _file.lengthSync();

  @override
  Future<DateTime> lastAccessed() => _wait(_file.lastAccessed());

  @override
  DateTime lastAccessedSync() => _file.lastAccessedSync();

  @override
  Future<dynamic> setLastAccessed(DateTime time) =>
      _wait<dynamic>(_file.setLastAccessed(time));

  @override
  void setLastAccessedSync(DateTime time) => _file.setLastAccessedSync(time);

  @override
  Future<DateTime> lastModified() => _wait(_file.lastModified());

  @override
  DateTime lastModifiedSync() => _file.lastModifiedSync();

  @override
  Future<dynamic> setLastModified(DateTime time) =>
      _wait<dynamic>(_file.setLastModified(time));

  @override
  void setLastModifiedSync(DateTime time) => _file.setLastModifiedSync(time);

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      _wait(_file.open(mode: mode))
          .then((opened) => _WatchedAccess(_files, opened));

  @override
  RandomAccessFile openSync({FileMode mode = FileMode.read}) =>
      _WatchedAccess(_files, _file.openSync(mode: mode));

  // Nobody can tell when somebody stops listening to or writing these.
  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      _file.openRead(start, end);

  @override
  IOSink openWrite(
          {FileMode mode = FileMode.write, Encoding encoding = utf8}) =>
      _file.openWrite(mode: mode, encoding: encoding);

  @override
  Future<Uint8List> readAsBytes() => _wait(_file.readAsBytes());

  @override
  Uint8List readAsBytesSync() => _file.readAsBytesSync();

  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      _wait(_file.readAsString(encoding: encoding));

  @override
  String readAsStringSync({Encoding encoding = utf8}) =>
      _file.readAsStringSync(encoding: encoding);

  @override
  Future<List<String>> readAsLines({Encoding encoding = utf8}) =>
      _wait(_file.readAsLines(encoding: encoding));

  @override
  List<String> readAsLinesSync({Encoding encoding = utf8}) =>
      _file.readAsLinesSync(encoding: encoding);

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) =>
      _wait(_file.writeAsBytes(bytes, mode: mode, flush: flush)).then(_same);

  @override
  void writeAsBytesSync(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) =>
      _file.writeAsBytesSync(bytes, mode: mode, flush: flush);

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) =>
      _wait(
        _file.writeAsString(
          contents,
          mode: mode,
          encoding: encoding,
          flush: flush,
        ),
      ).then(_same);

  @override
  void writeAsStringSync(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) =>
      _file.writeAsStringSync(
        contents,
        mode: mode,
        encoding: encoding,
        flush: flush,
      );

  @override
  String toString() => '$_file';
}

final class _WatchedAccess implements RandomAccessFile {
  _WatchedAccess(this._files, this._file);

  final WatchedFiles _files;
  final RandomAccessFile _file;

  Future<T> _wait<T>(Future<T> answer) => _files._wait(answer);

  /// The file answers with itself where it could be asked again.
  Future<RandomAccessFile> _again(Future<RandomAccessFile> answer) =>
      _wait(answer).then((_) => this);

  @override
  String get path => _file.path;

  @override
  Future<void> close() => _wait(_file.close());

  @override
  void closeSync() => _file.closeSync();

  @override
  Future<int> readByte() => _wait(_file.readByte());

  @override
  int readByteSync() => _file.readByteSync();

  @override
  Future<Uint8List> read(int count) => _wait(_file.read(count));

  @override
  Uint8List readSync(int count) => _file.readSync(count);

  @override
  Future<int> readInto(List<int> buffer, [int start = 0, int? end]) =>
      _wait(_file.readInto(buffer, start, end));

  @override
  int readIntoSync(List<int> buffer, [int start = 0, int? end]) =>
      _file.readIntoSync(buffer, start, end);

  @override
  Future<RandomAccessFile> writeByte(int value) =>
      _again(_file.writeByte(value));

  @override
  int writeByteSync(int value) => _file.writeByteSync(value);

  @override
  Future<RandomAccessFile> writeFrom(
    List<int> buffer, [
    int start = 0,
    int? end,
  ]) =>
      _again(_file.writeFrom(buffer, start, end));

  @override
  void writeFromSync(List<int> buffer, [int start = 0, int? end]) =>
      _file.writeFromSync(buffer, start, end);

  @override
  Future<RandomAccessFile> writeString(
    String string, {
    Encoding encoding = utf8,
  }) =>
      _again(_file.writeString(string, encoding: encoding));

  @override
  void writeStringSync(String string, {Encoding encoding = utf8}) =>
      _file.writeStringSync(string, encoding: encoding);

  @override
  Future<int> position() => _wait(_file.position());

  @override
  int positionSync() => _file.positionSync();

  @override
  Future<RandomAccessFile> setPosition(int position) =>
      _again(_file.setPosition(position));

  @override
  void setPositionSync(int position) => _file.setPositionSync(position);

  @override
  Future<RandomAccessFile> truncate(int length) =>
      _again(_file.truncate(length));

  @override
  void truncateSync(int length) => _file.truncateSync(length);

  @override
  Future<int> length() => _wait(_file.length());

  @override
  int lengthSync() => _file.lengthSync();

  @override
  Future<RandomAccessFile> flush() => _again(_file.flush());

  @override
  void flushSync() => _file.flushSync();

  @override
  Future<RandomAccessFile> lock([
    FileLock mode = FileLock.exclusive,
    int start = 0,
    int end = -1,
  ]) =>
      _again(_file.lock(mode, start, end));

  @override
  void lockSync([
    FileLock mode = FileLock.exclusive,
    int start = 0,
    int end = -1,
  ]) =>
      _file.lockSync(mode, start, end);

  @override
  Future<RandomAccessFile> unlock([int start = 0, int end = -1]) =>
      _again(_file.unlock(start, end));

  @override
  void unlockSync([int start = 0, int end = -1]) =>
      _file.unlockSync(start, end);

  @override
  String toString() => '$_file';
}
