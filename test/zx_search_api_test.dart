// The content index and search from the library (ZxArchive.index,
// indexStatus, search), as an app uses them; an index made once is kept
// up to date by ZxArchive.add.

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zx/zx.dart';

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('zx_search_api_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('index, search by words, by a picture, then add', () async {
    final src = Directory('${tmp.path}/src')..createSync();
    File('${src.path}/notes.txt')
        .writeAsStringSync('Digital voice on the two metre band');
    File('test/fixtures/images/a_1280.jpg').copySync('${src.path}/beach.jpg');
    File('test/fixtures/images/b_640.jpg').copySync('${src.path}/other.jpg');
    final path = '${tmp.path}/a.zx';
    await ZxArchive.create(path, [ZxSource(src.path)]);
    final z = await ZxArchive.open(path);

    expect(await z.indexStatus(), isEmpty);
    var r = await z.search(words: 'voice');
    expect(r.hits, isEmpty);
    expect(r.notes, contains(ZxSearchNote.noTextIndex));

    final done = await z.index();
    expect(done.files, 3);
    expect(
        (await z.indexStatus()).keys, containsAll(['sha1', 'text', 'image']));

    r = await z.search(words: '"digital voice"');
    expect(r.hits.map((h) => (h.path, h.match)),
        [('src/notes.txt', ZxMatch.text)]);
    expect(r.notes, isEmpty);

    // a smaller copy of the picture, in another format
    r = await z.search(
        bytes: File('test/fixtures/images/a_320_pal.png').readAsBytesSync());
    expect(r.hits.map((h) => (h.path, h.match)),
        [('src/beach.jpg', ZxMatch.image)]);
    expect(r.hits.single.distance, lessThanOrEqualTo(ZxPdq.matchDistance));

    // an add keeps the index up to date
    File('${tmp.path}/later.txt')
        .writeAsBytesSync(utf8.encode('a quokka smiles'));
    await z.add([ZxSource('${tmp.path}/later.txt')]);
    r = await z.search(words: 'quokka');
    expect(r.hits.map((h) => (h.path, h.match)), [('later.txt', ZxMatch.text)]);
    await z.close();
  });
}
