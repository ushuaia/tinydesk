import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:tinydesk/data/remote_file.dart';
import 'package:tinydesk/data/shell_session.dart';
import 'package:tinydesk/opencode/opencode_client.dart';
import 'package:tinydesk/ssh/tunnel_session.dart';

/// In-memory host filesystem that mimics the TunnelSession surface used by
/// the todo store: list files with mtimes, read, write, create directories.
class FakeRemoteFs implements TunnelSession {
  FakeRemoteFs({this.home = '/home/test'});

  final String home;
  final Map<String, String> files = {};
  final Set<String> dirs = {'/home/test'};
  final Map<String, int> mtimes = {};

  int _clock = 1000;
  int reads = 0;
  int writes = 0;
  bool offline = false;

  /// Seeds a file as if another device had written it.
  void put(String path, String content) {
    files[path] = content;
    var dir = _parent(path);
    while (dir.isNotEmpty && dir != '/') {
      dirs.add(dir);
      dir = _parent(dir);
    }
    mtimes[path] = ++_clock;
  }

  String _parent(String path) {
    final index = path.lastIndexOf('/');
    return index <= 0 ? '/' : path.substring(0, index);
  }

  void _check() {
    if (offline) throw const SocketException('offline');
  }

  @override
  Future<List<RemoteFile>> listDirectory(String path) async {
    _check();
    final prefix = path.endsWith('/') ? path : '$path/';
    final out = <RemoteFile>[];
    for (final entry in files.entries) {
      if (!entry.key.startsWith(prefix)) continue;
      final rest = entry.key.substring(prefix.length);
      if (rest.isEmpty || rest.contains('/')) continue;
      out.add(
        RemoteFile(
          name: rest,
          path: entry.key,
          isDirectory: false,
          modifiedAt: DateTime.fromMillisecondsSinceEpoch(mtimes[entry.key]!),
        ),
      );
    }
    return out;
  }

  @override
  Future<String> readText(String path) async {
    _check();
    reads++;
    final value = files[path];
    if (value == null) {
      // Match LocalSession: a missing file is a PathNotFoundException.
      throw PathNotFoundException(
        path,
        const OSError('No such file or directory', 2),
      );
    }
    return value;
  }

  @override
  Future<void> writeText(String path, String content) async {
    _check();
    writes++;
    put(path, content);
  }

  @override
  Future<void> createDirectory(String path) async {
    _check();
    if (path == '/' || dirs.contains(path)) return;
    // SFTP-like: mkdir does not create missing parents.
    if (!dirs.contains(_parent(path))) {
      throw FileSystemException('parent directory missing', path);
    }
    dirs.add(path);
  }

  @override
  Future<String> homeDirectory() async => home;

  @override
  Future<DateTime?> statModified(String path) async {
    final value = mtimes[path];
    return value == null ? null : DateTime.fromMillisecondsSinceEpoch(value);
  }

  @override
  Future<ServerStatus> probe(String baseUrl) async => ServerStatus.online;

  @override
  Future<String> createPairLink(String localBaseUrl) async => '';

  @override
  Future<void> startService() async {}

  @override
  Future<Uint8List> readBytes(String path) async => Uint8List(0);

  @override
  Future<Uint8List> readHead(String path, int length) async => Uint8List(0);

  @override
  Future<String> runCommand(String command) async => '';

  @override
  Future<void> delete(String path) async {
    files.remove(path);
  }

  @override
  Future<void> downloadFile(String remotePath, File destination) async {}

  @override
  Future<ShellSession> openShell({int width = 80, int height = 24}) {
    throw UnimplementedError();
  }

  @override
  Future<void> get closed => Completer<void>().future;

  @override
  Future<void> keepAlive() async {}

  @override
  Future<void> close() async {}
}
