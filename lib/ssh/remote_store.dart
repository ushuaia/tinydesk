import 'tunnel_session.dart';

/// Creates [suffix] under the host's home directory, one segment at a time
/// (SFTP mkdir does not create missing parents) and returns the full path.
Future<String> ensureRemoteDir(TunnelSession session, String suffix) async {
  final home = await session.homeDirectory();
  var dir = home;
  for (final part in suffix.split('/').where((p) => p.isNotEmpty)) {
    dir = dir.endsWith('/') ? '$dir$part' : '$dir/$part';
    await session.createDirectory(dir);
  }
  return dir;
}

/// Reads a remote text file. Returns null when the file does not exist; any
/// other failure (dropped link, busy SFTP, permission) is rethrown so callers
/// can tell "nothing there yet" from "remote state unknown — do not
/// overwrite".
Future<String?> readRemoteText(TunnelSession session, String path) async {
  try {
    return await session.readText(path);
  } catch (error) {
    if (isRemoteNotFoundError(error)) return null;
    rethrow;
  }
}
