import 'dart:convert';
import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:path/path.dart';

const customVpnBackupFiles = [
  'app-rules.json',
  'site-rules.json',
  'vpn-slots.json',
  'site-dependencies.json'
];

String safeArchivePath(String root, String entry) {
  final name = entry.replaceAll('\\', '/');
  if (name.isEmpty ||
      isAbsolute(name) ||
      RegExp(r'^[A-Za-z]:').hasMatch(name) ||
      name.split('/').contains('..')) {
    throw const FormatException('Архив содержит небезопасный путь');
  }
  root = normalize(absolute(root));
  final target = normalize(join(root, name));
  if (!isWithin(root, target))
    throw const FormatException('Файл архива выходит за каталог назначения');
  var current = target;
  while (isWithin(root, current)) {
    if (FileSystemEntity.typeSync(current, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const FormatException(
          'Распаковка через символическую ссылку запрещена');
    }
    current = dirname(current);
  }
  return target;
}

extension ArchiveExt on Archive {
  void addDirectoryToArchive(String dirPath, String parentPath) {
    final dir = Directory(dirPath);
    final entities = dir.listSync(recursive: false);
    for (final entity in entities) {
      final relativePath = relative(entity.path, from: parentPath);
      if (entity is File) {
        final data = entity.readAsBytesSync();
        final archiveFile = ArchiveFile.bytes(relativePath, data);
        addFile(archiveFile);
      } else if (entity is Directory) {
        addDirectoryToArchive(entity.path, parentPath);
      }
    }
  }

  void addJson<T>(String name, T raw) {
    final jsonString = json.encode(raw);
    final data = utf8.encode(jsonString);
    addFile(
      ArchiveFile.bytes(name, data),
    );
  }
}
