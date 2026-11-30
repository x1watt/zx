// ZxRangeReader: an archive opened once in a worker isolate for many range
// reads; reload() sees a generation written since.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:zx/zx.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('zx_range_reader_'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('reads ranges from one open archive, and sees new generations after reload',
      () async {
    final rnd = Random(1);
    final data = Uint8List.fromList(List<int>.generate(8 << 20, (_) => rnd.nextInt(256)));
    final src = File('${dir.path}/film.mp4')..writeAsBytesSync(data);
    final p = '${dir.path}/a.zx';
    final a = await ZxArchive.create(p, [ZxSource(src.path)]);
    final r = await ZxRangeReader.open(p);

    expect(await r.read('film.mp4', 5000000, 100), data.sublist(5000000, 5000100));
    expect(await r.read('film.mp4', data.length - 10, 100), data.sublist(data.length - 10));
    expect(await r.read('film.mp4', data.length + 5, 10), isEmpty);
    expect(await r.read('nothing.bin', 0, 10), isNull);

    // Many pieces: one open, against ZxArchive.readRange opening per call.
    const piece = 256 << 10;
    var sw = Stopwatch()..start();
    final ats = [for (var i = 0; i < 32; i++) rnd.nextInt(data.length - piece)];
    final got = <Uint8List?>[];
    for (final at in ats) {
      got.add(await r.read('film.mp4', at, piece));
    }
    final kept = sw.elapsedMilliseconds;
    for (var i = 0; i < ats.length; i++) {
      expect(_same(got[i]!, data, ats[i]), isTrue);
    }
    sw = Stopwatch()..start();
    for (var i = 0; i < 8; i++) {
      await a.readRange('film.mp4', rnd.nextInt(data.length - piece), piece);
    }
    final reopened = sw.elapsedMilliseconds * 4;
    // ignore: avoid_print
    print('32 pieces of 256 KiB: kept open $kept ms, reopened per call ~$reopened ms');
    expect(kept, lessThan(reopened));

    final more = File('${dir.path}/more.txt')..writeAsStringSync('more');
    await a.add([ZxSource(more.path)]);
    expect(await r.read('more.txt', 0, 10), isNull);
    await r.reload();
    expect(await r.read('more.txt', 0, 10), 'more'.codeUnits);
    expect(await r.paths(), containsAll(['film.mp4', 'more.txt']));
    await r.close();
    await a.close();
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('a missing archive is an error at open', () async {
    expect(ZxRangeReader.open('${dir.path}/none.zx'), throwsStateError);
  });
}

bool _same(Uint8List part, Uint8List data, int at) {
  for (var i = 0; i < part.length; i++) {
    if (part[i] != data[at + i]) return false;
  }
  return true;
}
