import 'dart:io';

/// Keeps everything the app writes on the Vita in one folder.
///
/// The path_provider and shared_preferences plugins both work out their folders
/// from [Directory.systemTemp], so redirecting that moves them together. Call
/// this before anything reads or writes a file. It covers the main isolate only.
Future<void> useAbsorbFolder() async {
  const root = 'ux0:data/Absorb';
  // ux0:data/<title id>, read before the override below replaces it.
  final old = Directory.systemTemp.parent.path;
  IOOverrides.global = _AbsorbFolder('$root/tmp');
  try {
    await Directory('$root/tmp').create(recursive: true);
    if (old == root || !await Directory(old).exists()) return;
    // Carry over the login, settings and logs from earlier builds.
    for (final name in ['support', 'documents', 'cache']) {
      final from = Directory('$old/$name');
      if (await from.exists() && !await Directory('$root/$name').exists()) {
        await from.rename('$root/$name');
      }
    }
    final temp = Directory('$old/tmp');
    if (await temp.exists()) await temp.delete(recursive: true);
    // Only succeeds once the old folder is empty, so nothing is lost.
    await Directory(old).delete();
  } on FileSystemException catch (e) {
    stderr.writeln('Vita folder move: $e');
  }
}

final class _AbsorbFolder extends IOOverrides {
  _AbsorbFolder(this.temp);

  final String temp;

  @override
  Directory getSystemTempDirectory() => Directory(temp);
}
