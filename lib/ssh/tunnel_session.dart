import 'dart:convert';

import '../core/app_language.dart';

import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import '../data/host.dart';
import '../data/remote_file.dart';
import '../opencode/opencode_client.dart';
import '../data/shell_session.dart';
import '../opencode/opencode_errors.dart';
import 'async_cache.dart';
import 'atomic_write.dart';
import 'port_forward.dart';
import 'remote_tree.dart';
import 'sftp_directory.dart';
import 'ssh_connector.dart';

/// 0644, used when the server reports a file without permission bits.
const _defaultFileMode = 0x1A4;

/// A shell command on the host exited with a non-zero status.
class TunnelCommandException implements Exception {
  const TunnelCommandException(
    this.command, {
    required this.exitCode,
    this.stderr = '',
  });

  final String command;
  final int exitCode;
  final String stderr;

  @override
  String toString() {
    final detail = stderr.trim();
    if (detail.isEmpty) {
      return AppL10n.t.commandFailedCode(exitCode.toString(), command);
    }
    return detail;
  }
}

/// A host session that can bind extra loopback forwards on demand (used by
/// agent backends such as DeepSeek Harness). Implemented by the real SSH and
/// local sessions; test doubles may omit it.
abstract class AgentForwardSupport {
  Future<void> openAgentForward({
    required int localPort,
    required int remotePort,
  });
}

/// Capabilities needed by the OpenCode backend on a real host session.
abstract class OpencodeHostSupport implements AgentForwardSupport {
  /// Discovers the port an opencode server is listening on, if any.
  Future<int?> findOpencodePort();

  /// Starts the host's opencode service through the opencode CLI.
  Future<void> startOpencodeService();
}

abstract class TunnelSession {
  Future<ServerStatus> probe(String baseUrl);

  /// Returns a one-time pairing link. The login itself happens in the
  /// embedded WebView, so the app never parses the auth response.
  Future<String> createPairLink(String localBaseUrl);

  Future<void> startService();

  Future<List<RemoteFile>> listDirectory(String path);

  Future<String> readText(String path);

  Future<Uint8List> readBytes(String path);

  /// Reads at most [length] bytes from the start of [path], without loading
  /// the whole file (used to sniff binary content before opening a tab).
  Future<Uint8List> readHead(String path, int length);

  Future<void> writeText(String path, String content);

  /// Deletes a file or directory (directories are removed recursively).
  Future<void> delete(String path);

  /// Runs a shell command on the host and returns its stdout.
  /// Throws [TunnelCommandException] when the command exits non-zero.
  Future<String> runCommand(String command);

  Future<void> createDirectory(String path);

  Future<void> downloadFile(String remotePath, File destination);

  Future<String> homeDirectory();

  /// Returns the file's last-modified time, or null when the file does not
  /// exist or the platform cannot report it.
  Future<DateTime?> statModified(String path);

  Future<ShellSession> openShell({int width = 80, int height = 24});

  /// 底层 SSH 连接结束时完成。
  Future<void> get closed;

  /// 发送一次轻量命令，用于检测连接是否还活着。
  Future<void> keepAlive();

  Future<void> close();
}

typedef TunnelOpener = Future<TunnelSession> Function(
  Host host,
  String privateKey,
  String? passphrase,
  UnknownHostKeyHandler onUnknownHostKey,
  HostKeyChangedHandler onHostKeyChanged,
);

/// True when [error] reports that a remote path does not exist, as opposed to
/// a transport failure (dropped link, busy SFTP) whose state is unknown.
bool isRemoteNotFoundError(Object error) {
  if (error is PathNotFoundException) return true;
  if (error is FileSystemException) {
    return error.osError?.errorCode == 2; // ENOENT
  }
  if (error is SftpStatusError) {
    return error.code == SftpStatusCode.noSuchFile;
  }
  return false;
}

/// A stable [TunnelSession] handle whose target is swapped when the
/// connection reconnects.
///
/// Long-lived consumers (open document handles and their editors/readers)
/// capture the session once when created; handing them this wrapper lets
/// them follow a reconnect and keep saving through the new tunnel.
class SwappableTunnelSession implements TunnelSession {
  SwappableTunnelSession(this.current);

  TunnelSession current;

  @override
  Future<ServerStatus> probe(String baseUrl) => current.probe(baseUrl);

  @override
  Future<String> createPairLink(String localBaseUrl) =>
      current.createPairLink(localBaseUrl);

  @override
  Future<void> startService() => current.startService();

  @override
  Future<List<RemoteFile>> listDirectory(String path) =>
      current.listDirectory(path);

  @override
  Future<String> readText(String path) => current.readText(path);

  @override
  Future<Uint8List> readBytes(String path) => current.readBytes(path);

  @override
  Future<Uint8List> readHead(String path, int length) =>
      current.readHead(path, length);

  @override
  Future<void> writeText(String path, String content) =>
      current.writeText(path, content);

  @override
  Future<void> delete(String path) => current.delete(path);

  @override
  Future<String> runCommand(String command) => current.runCommand(command);

  @override
  Future<void> createDirectory(String path) => current.createDirectory(path);

  @override
  Future<void> downloadFile(String remotePath, File destination) =>
      current.downloadFile(remotePath, destination);

  @override
  Future<String> homeDirectory() => current.homeDirectory();

  @override
  Future<DateTime?> statModified(String path) => current.statModified(path);

  @override
  Future<ShellSession> openShell({int width = 80, int height = 24}) =>
      current.openShell(width: width, height: height);

  @override
  Future<void> get closed => current.closed;

  @override
  Future<void> keepAlive() => current.keepAlive();

  @override
  Future<void> close() => current.close();
}

class SshTunnelSession implements TunnelSession, OpencodeHostSupport {
  SshTunnelSession(this._client, {LocalForward? forward})
    : _opencode = OpencodeClient(),
      _forwards = {} {
    if (forward != null) _forwards[forward.localPort] = forward;
  }

  final SSHClient _client;
  final OpencodeClient _opencode;
  final Map<int, LocalForward> _forwards;
  final Map<int, int> _forwardRemotePorts = {};

  /// One SFTP subsystem for the whole tunnel. Concurrent directory loads must
  /// not each open their own (the server allows 10 sessions per connection and
  /// the extras could never be closed).
  late final AsyncCache<SftpClient> _sftp = AsyncCache(_client.sftp);

  Future<SftpClient> get _sftpClient => _sftp.value;

  @override
  Future<ServerStatus> probe(String baseUrl) => _opencode.probe(baseUrl);

  @override
  Future<String> createPairLink(String localBaseUrl) =>
      _opencode.pairViaSsh(_client, localBaseUrl: localBaseUrl);

  @override
  Future<void> startService() => _opencode.startService(_client);

  @override
  Future<int?> findOpencodePort() => _opencode.detectServerPort(_client);

  @override
  Future<void> startOpencodeService() => _opencode.startService(_client);

  @override
  Future<void> openAgentForward({
    required int localPort,
    required int remotePort,
  }) async {
    if (_forwards.containsKey(localPort)) {
      if (_forwardRemotePorts[localPort] == remotePort) return;
      // The service moved to another port (e.g. dsh restarted): replace the
      // listener so new connections reach the new port.
      final old = _forwards.remove(localPort);
      _forwardRemotePorts.remove(localPort);
      if (old != null) {
        try {
          await old.close();
        } catch (_) {}
      }
    }
    final forward = await PortForwarder().start(
      _client,
      localPort: localPort,
      remotePort: remotePort,
    );
    _forwards[localPort] = forward;
    _forwardRemotePorts[localPort] = remotePort;
  }

  @override
  Future<List<RemoteFile>> listDirectory(String path) async {
    final sftp = await _sftpClient;
    final resolved = path == '~' ? await homeDirectory() : path;
    final names = await sftp.listdir(resolved);
    return buildSftpDirectoryListing(
      names: names,
      pathOf: (name) => _joinPath(resolved, name),
      stat: (path) => sftp.stat(path),
    );
  }

  @override
  Future<DateTime?> statModified(String path) async {
    try {
      final sftp = await _sftpClient;
      final attrs = await sftp.stat(path);
      final mtime = attrs.modifyTime;
      if (mtime == null) return null;
      return DateTime.fromMillisecondsSinceEpoch(mtime * 1000);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String> homeDirectory() async {
    final result = await _client.run(r'printf %s "$HOME"');
    return utf8.decode(result).trim();
  }

  /// Opens a loopback listener forwarding to an arbitrary intranet host
  /// through this tunnel (`ssh -L localPort:remoteHost:remotePort`).
  Future<LocalForward> openSiteForward({
    required String remoteHost,
    required int remotePort,
    required int localPort,
  }) {
    return PortForwarder().start(
      _client,
      localPort: localPort,
      remotePort: remotePort,
      remoteHost: remoteHost,
    );
  }

  @override
  Future<ShellSession> openShell({int width = 80, int height = 24}) async {
    final shell = await _client.shell(
      pty: SSHPtyConfig(width: width, height: height),
    );
    return SshShellSession(shell);
  }

  String _joinPath(String dir, String name) =>
      dir.endsWith('/') ? '$dir$name' : '$dir/$name';

  @override
  Future<String> readText(String path) async =>
      utf8.decode(await readBytes(path));

  @override
  Future<Uint8List> readBytes(String path) async {
    final sftp = await _sftpClient;
    final file = await sftp.open(path);
    try {
      return await file.readBytes();
    } finally {
      await file.close();
    }
  }

  @override
  Future<Uint8List> readHead(String path, int length) async {
    final sftp = await _sftpClient;
    final file = await sftp.open(path);
    try {
      final bytes = <int>[];
      await for (final chunk in file.read(length: length)) {
        bytes.addAll(chunk);
        if (bytes.length >= length) break;
      }
      return Uint8List.fromList(bytes);
    } finally {
      await file.close();
    }
  }

  @override
  Future<void> writeText(String path, String content) async {
    final sftp = await _sftpClient;
    // Saving through a symlink edits its target; the link itself must stay in
    // place instead of being renamed aside by the atomic swap.
    final writePath = await resolveSftpWriteTarget(
      path,
      lstat: (candidate) async {
        try {
          return await sftp
              .stat(candidate, followLink: false)
              .timeout(const Duration(seconds: 2));
        } on SftpStatusError catch (error) {
          if (error.code == SftpStatusCode.noSuchFile) return null;
          rethrow;
        }
      },
      readlink: sftp.readlink,
    );
    await writeRemoteAtomically(
      writePath,
      utf8.encode(content),
      modeOf: (target) async {
        try {
          return (await sftp.stat(target)).mode?.value ?? _defaultFileMode;
        } on SftpStatusError catch (error) {
          if (error.code == SftpStatusCode.noSuchFile) return null;
          rethrow;
        }
      },
      writeFile: (target, bytes) async {
        final file = await sftp.open(
          target,
          mode:
              SftpFileOpenMode.create |
              SftpFileOpenMode.write |
              SftpFileOpenMode.truncate,
        );
        try {
          await file.writeBytes(Uint8List.fromList(bytes));
        } finally {
          await file.close();
        }
      },
      setMode: (target, mode) =>
          sftp.setStat(target, SftpFileAttrs(mode: SftpFileMode.value(mode))),
      rename: sftp.rename,
      remove: sftp.remove,
    );
  }

  @override
  Future<String> runCommand(String command) async {
    final result = await _client.runWithResult(command);
    final exitCode = result.exitCode;
    if (exitCode != null && exitCode != 0) {
      throw TunnelCommandException(
        command,
        exitCode: exitCode,
        stderr: utf8.decode(result.stderr),
      );
    }
    return utf8.decode(result.stdout);
  }

  @override
  Future<void> delete(String path) async {
    final sftp = await _sftpClient;
    // Unlink a symlink itself; never recurse through it into its target.
    try {
      final attrs = await sftp.stat(path, followLink: false);
      if (attrs.isSymbolicLink) {
        await sftp.remove(path);
        return;
      }
    } catch (_) {
      // Fall through so removeRemoteTree reports the underlying failure.
    }
    await removeRemoteTree(
      path,
      listChildren: (dir) async => [
        for (final name in await sftp.listdir(dir))
          if (name.filename != '.' && name.filename != '..')
            _joinPath(dir, name.filename),
      ],
      removeFile: sftp.remove,
      removeDir: sftp.rmdir,
    );
  }

  @override
  Future<void> createDirectory(String path) async {
    final sftp = await _sftpClient;
    try {
      await sftp.stat(path);
    } catch (_) {
      await sftp.mkdir(path);
    }
  }

  @override
  Future<void> downloadFile(String remotePath, File destination) async {
    final sftp = await _sftpClient;
    final sink = destination.openWrite();
    try {
      await sftp.download(remotePath, sink, closeDestination: true);
    } catch (error) {
      try {
        await sink.close();
      } catch (_) {}
      rethrow;
    }
  }

  @override
  Future<void> get closed => _client.done;

  /// How long one heartbeat probe may take before we fall back to the other
  /// check (the controller's own timeout is larger).
  static const _probeTimeout = Duration(seconds: 8);

  /// A refused session channel (the server's `MaxSessions` is full) is not a
  /// dead link. Only when the transport also stops answering a global request
  /// — which needs no session slot — should the controller reconnect.
  @override
  Future<void> keepAlive() async {
    try {
      await _client.run('true').timeout(_probeTimeout);
    } catch (_) {
      await _client.ping().timeout(_probeTimeout);
    }
  }

  @override
  Future<void> close() async {
    final pending = _sftp.pending;
    _sftp.clear();
    if (pending != null) {
      try {
        final sftp = await pending.timeout(const Duration(seconds: 2));
        await sftp.close();
      } catch (_) {}
    }
    final forwards = _forwards.values.toList();
    _forwards.clear();
    _forwardRemotePorts.clear();
    for (final forward in forwards) {
      try {
        await forward.close();
      } catch (_) {}
    }
    _client.close();
  }
}

/// Opens the raw host transport for SSH connections: authentication + SFTP +
/// shell only. Agent backends start their own service and bind forwards on
/// top of this session.
Future<TunnelSession> openSshHostTunnel(
  Host host,
  String privateKey,
  String? passphrase,
  UnknownHostKeyHandler onUnknownHostKey,
  HostKeyChangedHandler onHostKeyChanged,
) async {
  final client = await SshConnector().connect(
    host,
    privateKey: privateKey,
    passphrase: passphrase,
    onUnknownHostKey: onUnknownHostKey,
    onHostKeyChanged: onHostKeyChanged,
  );
  return SshTunnelSession(client);
}

/// Convenience opener for the OpenCode backend and compatibility callers.
Future<TunnelSession> openSshTunnel(
  Host host,
  String privateKey,
  String? passphrase,
  UnknownHostKeyHandler onUnknownHostKey,
  HostKeyChangedHandler onHostKeyChanged,
) async {
  final session = await openSshHostTunnel(
    host,
    privateKey,
    passphrase,
    onUnknownHostKey,
    onHostKeyChanged,
  );
  try {
    final support = session as OpencodeHostSupport;
    var remotePort = await support.findOpencodePort();
    if (remotePort == null) {
      await support.startOpencodeService();
      remotePort = await support.findOpencodePort();
    }
    if (remotePort == null) {
      throw ServerUnreachable(AppL10n.t.remoteOpencodeUnreachable);
    }
    await support.openAgentForward(
      localPort: host.localPort,
      remotePort: remotePort,
    );
    return session;
  } catch (error) {
    await session.close();
    rethrow;
  }
}
