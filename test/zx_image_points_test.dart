// Image search, levels good and best (docs/plan-find.md 5): the feature
// points find a picture cropped, in a frame or at another size, never an
// unrelated one; zx index -mindex=image:good / image:best keeps them, zx
// search finds by them, image:normal drops them; best asks first.
//
// The fixtures are synthetic: a_crop28.jpg is a_1280.jpg with 15% cut
// from its right and bottom (28% of it gone), a_framed.jpg the same
// picture at 70% inside a plain frame.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:zx/src/cli/main.dart';
import 'package:zx/src/db/index/content_image.dart';
import 'package:zx/src/db/index/content_index.dart';
import 'package:zx/src/image/features.dart';

const fixtures = 'test/fixtures/images';

Future<(int, String, String)> zx(List<String> args) async {
  final o = BytesBuilder(), e = BytesBuilder();
  final code = await runSevenZipCli(args, stdout: o.add, stderr: e.add);
  return (code, utf8.decode(o.takeBytes()), utf8.decode(e.takeBytes()));
}

ZxFeatures points(String name, ZxImageLevel level) =>
    ZxImagePointsExtractor.pointsOf(
        File('$fixtures/$name').readAsBytesSync(), level)!;

void main() {
  group('feature points', () {
    for (final level in ZxImageLevel.values) {
      test('${level.name}: crop, frame and size found, others not', () {
        final a = points('a_1280.jpg', level);
        expect(a.count, greaterThan(level.points ~/ 3));
        int agree(String q) => ZxFeaturePoints.inliers(points(q, level), a);
        expect(agree('a_1280.jpg'), greaterThanOrEqualTo(a.count ~/ 2));
        expect(agree('a_crop28.jpg'), greaterThanOrEqualTo(level.minInliers));
        expect(agree('a_framed.jpg'), greaterThanOrEqualTo(level.minInliers));
        expect(agree('a_400_prog.jpg'), greaterThanOrEqualTo(level.minInliers));
        expect(agree('b_640.jpg'), lessThan(level.minInliers));
        expect(points('flat.png', level).count, 0);
        expect(agree('flat.png'), 0);
      });
    }

    test('encode and decode keep every point', () {
      final a = points('a_1280.jpg', ZxImageLevel.good);
      final b = Uint8List(ZxFeatures.encodedSize(a.count) + 3);
      a.encode(b, 3);
      final c = ZxFeatures.decode(b, 3);
      expect([c.width, c.height, c.count], [a.width, a.height, a.count]);
      expect(c.desc, a.desc);
      expect(c.xy, a.xy);
    });

    test('the -mindex levels', () {
      expect(ZxContentIndexer.parseIds(null), ['sha1', 'text', 'image']);
      expect(ZxContentIndexer.parseIds('image:good'), ['image', 'image-good']);
      expect(ZxContentIndexer.parseIds('text,image:best'),
          ['text', 'image', 'image-best']);
      expect(ZxContentIndexer.parseIds('image:normal'), ['image']);
      expect(ZxContentIndexer.dropsOf('image:normal'),
          ['image-good', 'image-best']);
      expect(ZxContentIndexer.dropsOf('image:good'), ['image-best']);
      expect(ZxContentIndexer.dropsOf('image,text'), isEmpty);
    });
  });

  group('zx index and zx search', () {
    late Directory tmp;
    late String arc;

    setUpAll(() async {
      tmp = Directory.systemTemp.createTempSync('zx_points_');
      final src = Directory('${tmp.path}/pics')..createSync();
      for (final f in ['a_1280.jpg', 'b_640.jpg', 'flat.png']) {
        File('$fixtures/$f').copySync('${src.path}/$f');
      }
      arc = '${tmp.path}/p.zx';
      expect((await zx(['a', arc, src.path])).$1, 0);
    });
    tearDownAll(() => tmp.deleteSync(recursive: true));

    Future<List<Map<String, dynamic>>> search(String file) async {
      final r = await zx(['search', '-json', arc, '$fixtures/$file']);
      return [
        for (final l in const LineSplitter().convert(r.$2))
          if (l.startsWith('{')) jsonDecode(l) as Map<String, dynamic>
      ];
    }

    test('normal does not find the crop, good does', () async {
      expect((await zx(['index', '-mindex=image', arc])).$1, 0);
      expect(await search('a_crop28.jpg'), isEmpty);

      final r = await zx(['index', '-mindex=image:good', arc]);
      expect(r.$1, 0, reason: r.$3);
      expect(r.$2, contains('image-good: 3 files'));
      final st = await zx(['index', '-mstatus', arc]);
      expect(st.$2, contains('image-good: 3 files'));
      expect(st.$2, isNot(contains('image-best')));

      final hits = await search('a_crop28.jpg');
      expect(hits, hasLength(1));
      expect(hits.first['path'], 'pics/a_1280.jpg');
      expect(hits.first['match'], 'image points');
      expect(hits.first['points'], greaterThanOrEqualTo(8));
      final framed = await search('a_framed.jpg');
      expect(framed.map((h) => h['path']), ['pics/a_1280.jpg']);
    });

    test('best asks first, -y goes on', () async {
      final no = await zx(['index', '-mindex=image:best', arc]);
      expect(no.$1, 1);
      expect(no.$3, contains('image:best reads 3 pictures'));
      expect(no.$3, contains('Add -y'));
      final yes = await zx(['index', '-mindex=image:best', '-y', arc]);
      expect(yes.$1, 0, reason: yes.$3);
      expect(yes.$2, contains('image-best: 3 files'));
      final hits = await search('a_crop28.jpg');
      expect(hits.single['path'], 'pics/a_1280.jpg');
      expect(hits.single['points'], greaterThanOrEqualTo(10));
    });

    test('image:normal drops good and best', () async {
      final r = await zx(['index', '-mindex=image:normal', arc]);
      expect(r.$1, 0, reason: r.$3);
      expect(r.$2, contains('Dropped image-good, image-best'));
      final st = await zx(['index', '-mstatus', arc]);
      expect(st.$2, isNot(contains('image-good')));
      expect(st.$2, contains('image: 3 files'));
      expect(await search('a_crop28.jpg'), isEmpty);
    });
  });
}
