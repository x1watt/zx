// zxCheckSealsRemote: the seals of an archive checked through range reads
// alone, reading the Header, Footers, Seals and Indexes, never the data; with
// a trusted root only the generations after it.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:zx/zx.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('zx_seal_remote_'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('checks every version through small reads, then only the new ones', () async {
    final admin = nsecEncode(List<int>.generate(32, (i) => i + 1));
    final rnd = Random(2);
    final p = '${dir.path}/c.zx';
    File src(String n, int size) => File('${dir.path}/$n')
      ..writeAsBytesSync(List<int>.generate(size, (_) => rnd.nextInt(256)));
    final a = await ZxArchive.create(p, [ZxSource(src('a.bin', 4 << 20).path)],
        options: ZxOptions(signKey: admin));
    await a.add([ZxSource(src('b.bin', 4 << 20).path)], options: ZxOptions(signKey: admin));

    var fetched = 0;
    Future<Uint8List> fetch(int off, int len) async {
      fetched += len;
      final raf = File(p).openSync();
      try {
        raf.setPositionSync(off);
        return raf.readSync(len);
      } finally {
        raf.closeSync();
      }
    }

    final first = await zxCheckSealsRemote(fetch, File(p).lengthSync());
    expect(first.generations.map((g) => g.state), everyElement(ZxSealState.sealed));
    expect(first.newestValid, isNotNull);
    expect(fetched, lessThan(1 << 20), reason: 'read $fetched of ${File(p).lengthSync()} bytes');

    // A new version: from the trusted seal, only what came after it.
    await a.add([ZxSource(src('c.bin', 4 << 20).path)], options: ZxOptions(signKey: admin));
    fetched = 0;
    final next = await zxCheckSealsRemote(fetch, File(p).lengthSync(),
        trustedRoot: first.newestValid!.seal!.root);
    expect(next.generations.first.trusted, isTrue);
    expect(next.generations, hasLength(2));
    expect(next.generations.last.state, ZxSealState.sealed);
    expect(fetched, lessThan(1 << 20));

    // A version nobody signed (no key) is not valid.
    final d = File('${dir.path}/d.txt')..writeAsStringSync('d');
    await a.add([ZxSource(d.path)]);
    final open = await zxCheckSealsRemote(fetch, File(p).lengthSync(),
        trustedRoot: next.newestValid!.seal!.root);
    expect(open.newestValid, isNull);

    // A changed Index is caught.
    await a.close();
    final bytes = File(p).readAsBytesSync();
    final end = next.lastFooterEnd;
    final tampered = Uint8List.fromList(bytes.sublist(0, end));
    final mid = tampered.length - 300;
    tampered[mid] ^= 0xff;
    final t = '${dir.path}/t.zx';
    File(t).writeAsBytesSync(tampered);
    Future<Uint8List> fetchT(int off, int len) async =>
        Uint8List.sublistView(tampered, off, off + len);
    final bad = await zxCheckSealsRemote(fetchT, tampered.length);
    expect(bad.newestValid, isNull);
  }, timeout: const Timeout(Duration(minutes: 10)));
}
