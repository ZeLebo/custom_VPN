import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flclashx/common/archive.dart';

void main() {
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('archive-safety-'));
  tearDown(() => temp.deleteSync(recursive: true));
  test('rejects traversal, absolute paths and Windows drive paths', () {
    for (final name in [
      '../outside.txt',
      'profiles/../../outside',
      '/tmp/outside',
      r'C:\Users\outside',
      r'..\outside'
    ]) {
      expect(() => safeArchivePath(temp.path, name), throwsFormatException,
          reason: name);
    }
    expect(safeArchivePath(temp.path, 'profiles/provider/data.json'),
        '${temp.path}/profiles/provider/data.json');
  });
  test('rejects existing symlink parents before writing a file', () {
    final outside = Directory('${temp.path}/outside')..createSync();
    final root = Directory('${temp.path}/root')..createSync();
    Link('${root.path}/profiles').createSync(outside.path);
    expect(() => safeArchivePath(root.path, 'profiles/marker'),
        throwsFormatException);
    expect(outside.listSync(), isEmpty);
  });
}
