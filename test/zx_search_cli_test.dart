// The command line teaches how to use zx index and zx search: help with
// examples, a suggestion for a mistyped switch or index, the next command
// to type when something is missing, NOT to leave a word out, and plain
// words (words, pictures, good, best) for the index.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:zx/src/cli/cli_hints.dart';
import 'package:zx/src/cli/main.dart';
import 'package:zx/src/db/index/content_index.dart';
import 'package:zx/src/util/edit_distance.dart';

Future<(int, String, String)> zx(List<String> args) async {
  final o = BytesBuilder(), e = BytesBuilder();
  final code = await runSevenZipCli(args, stdout: o.add, stderr: e.add);
  return (code, utf8.decode(o.takeBytes()), utf8.decode(e.takeBytes()));
}

void main() {
  test('edit distance and the nearest word', () {
    expect(editDistance('mindex', 'mindex'), 0);
    expect(editDistance('minedx', 'mindex'), 1); // two letters swapped
    expect(editDistance('imgae', 'image'), 1);
    expect(editDistance('', 'abc'), 3);
    expect(closestWord('-jsno', ['-json', '-n=']), '-json');
    expect(closestWord('-colour', ['-json', '-n=']), isNull);
    expect(unknownOptionMessage('-minedx=text', ['-mindex='], 'zx index -help'),
        contains('Did you mean -mindex=text ?'));
  });

  test('plain words for what to index', () {
    expect(ZxContentIndexer.parseIds('words'), ['text']);
    expect(ZxContentIndexer.parseIds('pictures'), ['image']);
    expect(ZxContentIndexer.parseIds('words,good'),
        ['text', 'image', 'image-good']);
    expect(ZxContentIndexer.parseIds('best'), ['image', 'image-best']);
    expect(ZxContentIndexer.dropsOf('normal'), ['image-good', 'image-best']);
    expect(
        () => ZxContentIndexer.parseIds('imgae'),
        throwsA(isA<ArgumentError>().having(
            (e) => '${e.message}', 'message', contains('did you mean image'))));
  });

  test('the help teaches with examples', () async {
    final s = await zx(['search', '-help']);
    expect(s.$1, 0);
    for (final x in [
      '"digital voice"',
      'radio OR antenna',
      'radio NOT antenna',
      'ante*',
      'zx search photos.zx holiday.jpg',
      'image points 40',
      'zx index docs.zx',
    ]) {
      expect(s.$2, contains(x));
    }
    final i = await zx(['index', '-help']);
    expect(i.$1, 0);
    for (final x in [
      'zx index photos.zx -mindex=image:good',
      'image:best',
      '-mstatus',
      'zx a -mindex photos.zx new/',
    ]) {
      expect(i.$2, contains(x));
    }
  });

  group('guiding messages', () {
    late Directory tmp;
    late String arc;
    setUpAll(() async {
      tmp = Directory.systemTemp.createTempSync('zx_search_cli_');
      final src = Directory('${tmp.path}/notes')..createSync();
      File('${src.path}/log.txt')
          .writeAsStringSync('radio check on the dipole antenna\n');
      File('${src.path}/list.txt').writeAsStringSync('radio and a camera\n');
      arc = '${tmp.path}/n.zx';
      expect((await zx(['a', arc, src.path])).$1, 0);
    });
    tearDownAll(() => tmp.deleteSync(recursive: true));

    test('nothing to search, or no archive', () async {
      var r = await zx(['search']);
      expect(r.$1, 2);
      expect(r.$3, contains('zx search docs.zx antenna'));
      r = await zx(['search', arc]);
      expect(r.$1, 2);
      expect(r.$3, contains('What to look for in'));
      r = await zx(['search', '${tmp.path}/missing.zx', 'radio']);
      expect(r.$3, contains('no such archive'));
      r = await zx(['index']);
      expect(r.$3, contains('For example: zx index docs.zx'));
    });

    test('a missing index says what to type', () async {
      final r = await zx(['search', arc, 'dipole']);
      expect(r.$1, 1);
      expect(r.$3, contains('index it once: zx index $arc'));
      expect(r.$3, contains('Nothing found.'));
    });

    test('mistyped switches get a suggestion', () async {
      var r = await zx(['search', arc, '-jsno', 'radio']);
      expect(r.$1, 2);
      expect(r.$3, contains('Did you mean -json ?'));
      r = await zx(['search', arc, 'radio', '-antenna']);
      expect(r.$3, contains('NOT antenna'));
      r = await zx(['index', arc, '-minedx=text']);
      expect(r.$3, contains('Did you mean -mindex=text ?'));
      r = await zx(['index', arc, '-mindex']);
      expect(r.$3, contains('-mindex=image:good'));
    });

    test('--index=words and NOT', () async {
      final i = await zx(['index', arc, '--index=words']);
      expect(i.$1, 0, reason: i.$3);
      final r = await zx(['search', '-json', arc, 'radio', 'NOT', 'antenna']);
      expect(r.$1, 0);
      final paths = [
        for (final l in const LineSplitter().convert(r.$2))
          (jsonDecode(l) as Map)['path']
      ];
      expect(paths, ['notes/list.txt']);
    });
  });
}
