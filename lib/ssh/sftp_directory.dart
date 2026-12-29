import 'package:dartssh2/dartssh2.dart';

import '../data/remote_file.dart';

/// Builds file-browser entries from an SFTP directory listing.
///
/// SFTP `READDIR` reports a symlink's own attributes, so a link to a
/// directory would otherwise look like a file. Links are resolved to their
/// targets here (matching `listLocalDirectory`): linked folders behave like
/// folders, linked files carry the target's size/mtime, and broken links are
/// skipped instead of failing the listing.
Future<List<RemoteFile>> buildSftpDirectoryListing({
  required List<SftpName> names,
  required String Function(String name) pathOf,
  required Future<SftpFileAttrs> Function(String path) stat,
}) async {
  final files = <RemoteFile>[];
  for (final entry in names) {
    final name = entry.filename;
    if (name == '.' || name == '..') continue;
    final path = pathOf(name);
    var attrs = entry.attr;
    if (attrs.isSymbolicLink) {
      try {
        final target = await stat(path);
        attrs = SftpFileAttrs(
          size: target.size ?? attrs.size,
          mode: target.mode ?? attrs.mode,
          modifyTime: target.modifyTime ?? attrs.modifyTime,
        );
      } catch (_) {
        // Broken (or unreachable) symlink: hide just this entry.
        continue;
      }
    }
    final modifyTime = attrs.modifyTime;
    files.add(
      RemoteFile(
        name: name,
        path: path,
        isDirectory: attrs.isDirectory,
        size: attrs.size,
        modifiedAt: modifyTime == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(modifyTime * 1000),
      ),
    );
  }
  files.sort((a, b) {
    if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  });
  return files;
}

/// Resolves [path] through any symbolic links so an edit can be written to
/// the real target instead of replacing the link itself.
///
/// [lstat] must not follow links (`stat(..., followLink: false)`) and returns
/// null when the path does not exist or cannot be inspected. [readlink]
/// returns the link's raw target. Missing paths, non-link files, unreadable
/// links and loops fall back to [path].
Future<String> resolveSftpWriteTarget(
  String path, {
  required Future<SftpFileAttrs?> Function(String path) lstat,
  required Future<String> Function(String path) readlink,
}) async {
  final original = path;
  var current = path;
  for (var depth = 0; depth < 16; depth++) {
    final attrs = await lstat(current);
    if (attrs == null || !attrs.isSymbolicLink) return current;
    final String target;
    try {
      target = await readlink(current);
    } catch (_) {
      return current;
    }
    if (target.isEmpty) return current;
    if (target.startsWith('/')) {
      current = target;
    } else {
      final slash = current.lastIndexOf('/');
      final dir = slash <= 0 ? '/' : current.substring(0, slash);
      current = dir == '/' ? '/$target' : '$dir/$target';
    }
  }
  return original;
}
