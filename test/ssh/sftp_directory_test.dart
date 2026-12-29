import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/ssh/sftp_directory.dart';

const _dirMode = 0x4000; // 040000
const _fileMode = 0x8000; // 100000
const _linkMode = 0xA000; // 120000

SftpFileAttrs _attrs(int mode, {int size = 0, int? modifyTime}) =>
    SftpFileAttrs(
      size: size,
      mode: SftpFileMode.value(mode),
      modifyTime: modifyTime,
    );

SftpName _entry(String name, int mode, {int size = 0, int? modifyTime}) =>
    SftpName(
      filename: name,
      longname: name,
      attr: _attrs(mode, size: size, modifyTime: modifyTime),
    );

void main() {
  group('buildSftpDirectoryListing', () {
    test('keeps plain files and directories without extra stats', () async {
      var statCalls = 0;
      final files = await buildSftpDirectoryListing(
        names: [
          _entry('.', _dirMode),
          _entry('..', _dirMode),
          _entry('Zeta', _dirMode, size: 4096, modifyTime: 100),
          _entry('b.txt', _fileMode, size: 5, modifyTime: 200),
          _entry('alpha', _dirMode, size: 4096, modifyTime: 150),
        ],
        pathOf: (name) => '/work/$name',
        stat: (path) async {
          statCalls++;
          throw StateError('regular entries must not be stated: $path');
        },
      );

      expect(files.map((f) => f.name), ['alpha', 'Zeta', 'b.txt']);
      expect(files[0].path, '/work/alpha');
      expect(files[0].isDirectory, isTrue);
      expect(files[1].isDirectory, isTrue);
      expect(files[2].isDirectory, isFalse);
      expect(files[2].size, 5);
      expect(files[2].modifiedAt, DateTime.fromMillisecondsSinceEpoch(200000));
      expect(statCalls, 0);
    });

    test('resolves a symlink to a directory as a directory', () async {
      final stated = <String>[];
      final files = await buildSftpDirectoryListing(
        names: [_entry('linkdir', _linkMode, size: 11, modifyTime: 50)],
        pathOf: (name) => '/work/$name',
        stat: (path) async {
          stated.add(path);
          return _attrs(_dirMode, size: 4096, modifyTime: 300);
        },
      );

      expect(stated, ['/work/linkdir']);
      final link = files.single;
      expect(link.name, 'linkdir');
      // The link path stays the path the user navigates through.
      expect(link.path, '/work/linkdir');
      expect(link.isDirectory, isTrue);
      expect(link.size, 4096);
      expect(link.modifiedAt, DateTime.fromMillisecondsSinceEpoch(300000));
    });

    test('skips symlinks whose target stat does not finish in time', () async {
      final files = await buildSftpDirectoryListing(
        names: [
          _entry('slow', _linkMode, size: 7),
          _entry('ok.txt', _fileMode, size: 2),
        ],
        pathOf: (name) => '/work/$name',
        stat: (path) async {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          return _attrs(_dirMode, size: 4096, modifyTime: 500);
        },
        statTimeout: const Duration(milliseconds: 30),
      );

      expect(files.map((f) => f.name), ['ok.txt']);
      expect(files.single.isDirectory, isFalse);
    });

    test('resolves a symlink to a file with the target metadata', () async {
      final files = await buildSftpDirectoryListing(
        names: [_entry('link.txt', _linkMode, size: 9, modifyTime: 50)],
        pathOf: (name) => '/work/$name',
        stat: (path) async => _attrs(_fileMode, size: 123, modifyTime: 400),
      );

      final link = files.single;
      expect(link.path, '/work/link.txt');
      expect(link.isDirectory, isFalse);
      expect(link.size, 123);
      expect(link.modifiedAt, DateTime.fromMillisecondsSinceEpoch(400000));
    });

    test('skips broken symlinks and keeps the rest of the listing', () async {
      final files = await buildSftpDirectoryListing(
        names: [
          _entry('broken', _linkMode, size: 7),
          _entry('ok.txt', _fileMode, size: 2),
          _entry('linkfile', _linkMode, size: 7),
        ],
        pathOf: (name) => '/work/$name',
        stat: (path) async {
          if (path == '/work/broken') {
            throw Exception('no such file');
          }
          return _attrs(_fileMode, size: 42, modifyTime: 500);
        },
      );

      expect(files.map((f) => f.name), ['linkfile', 'ok.txt']);
      expect(files.first.isDirectory, isFalse);
      expect(files.first.size, 42);
    });
  });

  group('resolveSftpWriteTarget', () {
    test('returns a regular file path unchanged', () async {
      final target = await resolveSftpWriteTarget(
        '/work/a.txt',
        lstat: (path) async => _attrs(_fileMode),
        readlink: (path) async => throw StateError('readlink not expected'),
      );

      expect(target, '/work/a.txt');
    });

    test('returns the path unchanged when it does not exist yet', () async {
      final target = await resolveSftpWriteTarget(
        '/work/new.txt',
        lstat: (path) async => null,
        readlink: (path) async => throw StateError('readlink not expected'),
      );

      expect(target, '/work/new.txt');
    });

    test('follows an absolute symlink to its target', () async {
      final target = await resolveSftpWriteTarget(
        '/work/link',
        lstat: (path) async =>
            path == '/work/link' ? _attrs(_linkMode) : _attrs(_fileMode),
        readlink: (path) async => '/etc/hosts',
      );

      expect(target, '/etc/hosts');
    });

    test('resolves a relative symlink against the link directory', () async {
      final target = await resolveSftpWriteTarget(
        '/work/sub/link',
        lstat: (path) async =>
            path == '/work/sub/link' ? _attrs(_linkMode) : _attrs(_fileMode),
        readlink: (path) async => 'target.txt',
      );

      expect(target, '/work/sub/target.txt');
    });

    test('follows a chain of symlinks to the final file', () async {
      const links = {'/work/a': 'b', '/work/b': '/work/real.txt'};
      final target = await resolveSftpWriteTarget(
        '/work/a',
        lstat: (path) async =>
            links.containsKey(path) ? _attrs(_linkMode) : _attrs(_fileMode),
        readlink: (path) async => links[path]!,
      );

      expect(target, '/work/real.txt');
    });

    test('falls back to the original path for a symlink loop', () async {
      const links = {'/a': 'b', '/b': 'a'};
      final target = await resolveSftpWriteTarget(
        '/a',
        lstat: (path) async =>
            links.containsKey(path) ? _attrs(_linkMode) : _attrs(_fileMode),
        readlink: (path) async => links[path]!,
      );

      expect(target, '/a');
    });
  });
}
