// Image search, level normal (docs/plan-find.md 5): the PDQ port is bit
// for bit Meta's reference; the JPEG, PNG, GIF and BMP decoders give
// hashes close to the reference's on the same pictures; zx index and zx
// search find a picture at another size, format, compression, turned or
// mirrored, and not other pictures.
//
// The expected hashes come from the reference C++ (ThreatExchange
// pdq/cpp, pdqDihedralHash256esFromFloatLuma), on the same grey images
// for the exact ones, and on PIL's decode of each fixture for the others.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:zx/src/cli/main.dart';
import 'package:zx/src/image/image_luma.dart';
import 'package:zx/src/image/pdq.dart';

const fixtures = 'test/fixtures/images';

Uint8List hexBytes(String h) => Uint8List.fromList([
      for (var i = 0; i < h.length; i += 2)
        int.parse(h.substring(i, i + 2), radix: 16)
    ]);

ZxPdqHash hashOf(String name, [ZxPdqDihedral d = ZxPdqDihedral.original]) {
  final img = zxDecodeLuma(File('$fixtures/$name').readAsBytesSync());
  expect(img, isNotNull, reason: name);
  return ZxPdq.hashes(img!.data, img.height, img.width, [d])!.first;
}

Future<(int, String, String)> zx(List<String> args) async {
  final o = BytesBuilder(), e = BytesBuilder();
  final code = await runSevenZipCli(args, stdout: o.add, stderr: e.add);
  return (code, utf8.decode(o.takeBytes()), utf8.decode(e.takeBytes()));
}

void main() {
  group('PDQ is the reference, bit for bit', () {
    // (width, height): quality, original, rotate90, rotate270
    const expected = {
      (200, 150): (
        100,
        '1fff1ffd7ff0ffe0ffc0ff80ff80ff80fd00fc00fa007400f000fc00f800fc00',
        '13afe0023fef00007fc2406bf520547ff5000ffff0003fff8000bfff8000ffff',
        '46fb4aa86abaaaaa2897aac1a055bed5a055a555a5559555d5559555d5555555'
      ),
      (64, 64): (
        100,
        '4acf5eb85d6059479adfd09e91b015209563d54f954eb54cb65c9658b258b6d8',
        '1fff0bbf805fa028f8209e0bc89fcc0fce0547006380b1f0ccff6387dce0673f',
        '5baaa115550a2aaaad5534a89d5a66a59b54edaa36d51b5a992ac92dc9b5cd95'
      ),
      (37, 530): (
        100,
        '9d569fe66196d456df326dd29fdabf5c22a0cac2bdfc60cc80089fdc232c4034',
        'db6cc3ae25b224dbcf6420db4bc610d966f4288b48a340da033e0ec8fe40ffff',
        '8e39690670e78e719a318a711e93fa7333a1c6613df6ea70566ba462ab155555'
      ),
    };
    for (final MapEntry(key: (w, h), value: (q, orig, r90, r270))
        in expected.entries) {
      test('${w}x$h', () {
        final l = Float32List(w * h);
        for (var y = 0; y < h; y++) {
          for (var x = 0; x < w; x++) {
            l[y * w + x] =
                (((x * x + 3 * y * y + x * y) ~/ 8 + (x ^ y)) % 256).toDouble();
          }
        }
        final hs = ZxPdq.hashes(l, h, w, const [
          ZxPdqDihedral.original,
          ZxPdqDihedral.rotate90,
          ZxPdqDihedral.rotate270
        ])!;
        expect(hs.map((x) => x.hex), [orig, r90, r270]);
        expect(hs.first.quality, q);
      });
    }

    test('too small a picture has no hash', () {
      expect(ZxPdq.hash(Float32List(16), 4, 4), isNull);
    });
  });

  group('decoders', () {
    // the reference's hash of PIL's decode of each fixture
    const reference = {
      'a_1280.jpg':
          '31879784303d77404761fa184a3fab9f36778e73d16e4cae5ee0b3e0ea8c10d4',
      'a_320_pal.png':
          '31879704303d7f404761fa184a3fabdf36778e53f16e44ae5ee0b3e0ea8c10d4',
      'a_400_prog.jpg':
          '31879584313d7f404761fa184a3fab9f26778e73d16e4cae5ee0b3e0ea8c10d4',
      'a_400_rst.jpg':
          '31879584313d7f404761fa184a3fab9f26778e73d16e4cae5ee0b3e0ea8c10d4',
      'a_grey.png':
          '31879704303d77404761fa186a3fab9f36778e73d16e4cae5ee0b3e0ea8c10d4',
      'a_mirror.bmp':
          'e4d2c2d1646822153234af4d376afe8a43229b06a43b99fb1bb5ceb5bed9c581',
      'a_turned.gif':
          'c566e1c5b7220b52075ea7275fce06dbd11fe6122abcd83e27321c4c83f0543f',
      'b_640.jpg':
          'cf3163c6c6b1f83c0ff8473267ce3dc0c03c5c382fd3cf10780307e4a63c9c77',
    };
    for (final MapEntry(key: name, value: hex) in reference.entries) {
      test('$name is close to the reference', () {
        final d = ZxPdq.distance(hashOf(name).bytes, hexBytes(hex));
        expect(d, lessThanOrEqualTo(16));
      });
    }

    test('EXIF orientation: shown upright', () {
      // stored turned, with orientation 6: hashed as the upright picture
      final d = ZxPdq.distance(
          hashOf('a_exif6.jpg').bytes, hexBytes(reference['a_1280.jpg']!));
      expect(d, lessThanOrEqualTo(16));
    });

    test('a large JPEG is read from its DC terms, at most 512 a side', () {
      final img = zxDecodeLuma(File('$fixtures/a_1280.jpg').readAsBytesSync())!;
      expect((img.width, img.height), (160, 120));
      final small =
          zxDecodeLuma(File('$fixtures/a_400_prog.jpg').readAsBytesSync())!;
      expect((small.width, small.height), (400, 300));
    });

    test('a flat picture has a low quality', () {
      expect(hashOf('flat.png').quality, lessThan(ZxPdq.minQuality));
    });

    test('cut or broken files do not throw', () {
      for (final name in reference.keys) {
        final b = File('$fixtures/$name').readAsBytesSync();
        for (final cut in [16, b.length ~/ 3, b.length - 7]) {
          expect(() => zxDecodeLuma(Uint8List.sublistView(b, 0, cut)),
              returnsNormally,
              reason: '$name cut at $cut');
        }
        final bad = Uint8List.fromList(b);
        for (var i = bad.length ~/ 4; i < bad.length; i += 97) {
          bad[i] ^= 0x5a;
        }
        expect(() => zxDecodeLuma(bad), returnsNormally, reason: name);
      }
      expect(zxDecodeLuma(Uint8List.fromList(utf8.encode('not a picture'))),
          isNull);
    });
  });

  group('the same picture', () {
    test('in every file, size and orientation; not another one', () {
      final a = hashOf('a_1280.jpg');
      int best(String name) {
        final img = zxDecodeLuma(File('$fixtures/$name').readAsBytesSync())!;
        return ZxPdq.hashes(img.data, img.height, img.width)!
            .map((h) => h.distance(a))
            .reduce((x, y) => x < y ? x : y);
      }

      for (final n in [
        'a_320_pal.png',
        'a_400_prog.jpg',
        'a_400_rst.jpg',
        'a_grey.png',
        'a_mirror.bmp',
        'a_turned.gif',
        'a_exif6.jpg'
      ]) {
        expect(best(n), lessThanOrEqualTo(ZxPdq.matchDistance), reason: n);
      }
      expect(best('b_640.jpg'), greaterThan(2 * ZxPdq.matchDistance));
    });
  });

  test('zx index and zx search find a picture by how it looks', () async {
    final tmp = Directory.systemTemp.createTempSync('zx_image_');
    try {
      final src = Directory('${tmp.path}/photos')..createSync();
      for (final f in Directory(fixtures).listSync().whereType<File>()) {
        f.copySync('${src.path}/${f.uri.pathSegments.last}');
      }
      // named like a picture, but none
      File('${src.path}/fake.jpg').writeAsStringSync('this is no picture');
      final arc = '${tmp.path}/p.zx';
      var r = await zx(['a', arc, src.path]);
      expect(r.$1, 0, reason: r.$3);
      final query = '${tmp.path}/query.jpg';
      File('$fixtures/a_400_prog.jpg').copySync(query);

      r = await zx(['search', arc, query]);
      expect(r.$3, contains('no image index'));

      r = await zx(['index', arc, '-mindex=image']);
      expect(r.$1, 0, reason: '${r.$2}${r.$3}');
      r = await zx(['search', arc, query, '-json']);
      expect(r.$1, 0, reason: r.$3);
      final hits = {
        for (final l in LineSplitter.split(r.$2))
          (jsonDecode(l)['path'] as String).split('/').last:
              jsonDecode(l)['match'] as String
      };
      expect(hits['a_400_prog.jpg'], 'sha256');
      for (final n in [
        'a_1280.jpg',
        'a_320_pal.png',
        'a_400_rst.jpg',
        'a_grey.png',
        'a_exif6.jpg'
      ]) {
        expect(hits[n], 'image', reason: n);
      }
      expect(hits['a_turned.gif'], 'image turned');
      expect(hits['a_mirror.bmp'], 'image mirrored');
      expect(hits.containsKey('b_640.jpg'), isFalse);
      expect(hits.containsKey('flat.png'), isFalse);

      // a flat picture is not looked for by how it looks
      r = await zx(['search', arc, '$fixtures/flat.png']);
      expect(r.$3, contains('too plain'));
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });
}
