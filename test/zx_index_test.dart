// The content index (docs/plan-find.md, phase 1): `zx index` adds SHA-1
// to an existing archive without rewriting its data, reads only what is
// new, resumes after an interruption, and `zx search` finds files by
// SHA-256, SHA-1, TLSH and as a file.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:zx/src/cli/main.dart';
import 'package:zx/src/crypto/sha1.dart';
import 'package:zx/src/db/index/content_index.dart';
import 'package:zx/src/db/meta/meta_store.dart';
import 'package:zx/src/db/system/archive_view.dart';
import 'package:zx/src/db/zxdb.dart';

class Run {
  final int code;
  final String out, err;
  Run(this.code, this.out, this.err);
  @override
  String toString() => 'exit $code\n--- out\n$out--- err\n$err';
}

Future<Run> zx(List<String> args) async {
  final o = BytesBuilder(), e = BytesBuilder();
  final code = await runSevenZipCli(args, stdout: o.add, stderr: e.add);
  return Run(code, utf8.decode(o.takeBytes()), utf8.decode(e.takeBytes()));
}

String hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Uint8List text(int lines, [String extra = '']) =>
    Uint8List.fromList(utf8.encode(
        [for (var i = 0; i < lines; i++) 'line $i of the file'].join('\n') +
            extra));

void main() {
  late Directory tmp;
  late String arc, src;

  void write(String rel, List<int> bytes) {
    final f = File('$src/$rel');
    f.parent.createSync(recursive: true);
    f.writeAsBytesSync(bytes);
  }

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('zx_index_');
    arc = '${tmp.path}/a.zx';
    src = '${tmp.path}/src';
    write('a.txt', text(3000));
    write('sub/copy.txt', text(3000));
    write('b.txt', text(3000, '\nextra'));
    write('c.txt', text(500, 'other'));
    write('empty.txt', []);
    final r = await zx(['a', arc, src]);
    expect(r.code, 0, reason: '$r');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('zx index adds SHA-1 without rewriting the data', () async {
    final before = File(arc).readAsBytesSync();
    var r = await zx(['index', arc, '-mstatus']);
    expect(r.out, contains('sha1: not indexed'));
    r = await zx(['index', arc]);
    expect(r.code, 0, reason: '$r');
    // a.txt and sub/copy.txt are one content
    expect(r.out, contains('sha1: 4 files'));
    final after = File(arc).readAsBytesSync();
    // appended: the old bytes up to the old end are unchanged
    expect(after.length, greaterThan(before.length));
    final v = ZxArchiveView.open(arc)!;
    final oldEnd = v.reader.generations.first.index!.offset;
    v.close();
    expect(after.sublist(0, oldEnd), before.sublist(0, oldEnd));

    r = await zx(['index', arc, '-mstatus']);
    expect(r.out, contains('up to date'));
    // nothing new: nothing read, no generation written
    final len = File(arc).lengthSync();
    r = await zx(['index', arc]);
    expect(r.out, contains('0 files'));
    expect(File(arc).lengthSync(), len);
  });

  test('zx search by SHA-1, SHA-256, TLSH and as a file', () async {
    final a = File('$src/a.txt').readAsBytesSync();
    var r = await zx(['search', arc, '-sha1=${hex(Sha1.hash(a))}']);
    expect(r.code, 1);
    expect(r.err, contains('no SHA-1 index'));
    await zx(['index', arc, '-mindex=sha1']);
    r = await zx(['search', arc, '-sha1=${hex(Sha1.hash(a))}']);
    expect(r.code, 0, reason: '$r');
    expect(r.out, contains('src/a.txt'));
    expect(r.out, contains('src/sub/copy.txt'));
    expect(r.out, isNot(contains('b.txt')));

    r = await zx(['search', arc, '$src/a.txt', '-json']);
    final hits = [for (final l in LineSplitter.split(r.out)) jsonDecode(l)];
    final byPath = {for (final h in hits) h['path']: h};
    expect(byPath['src/a.txt']['match'], 'sha256');
    expect(byPath['src/sub/copy.txt']['match'], 'sha256');
    expect(byPath['src/b.txt']['match'], 'tlsh');
    expect(byPath['src/b.txt']['distance'], lessThan(30));

    r = await zx(['search', arc, '-sha256=${'0' * 64}']);
    expect(r.code, 1);
    r = await zx(['search', arc, '-sha1=zz']);
    expect(r.code, 2);
  });

  test('only new content is read; deleted files stay found as of before',
      () async {
    await zx(['index', arc]);
    write('new.txt', text(100, 'new'));
    await zx(['u', arc, src]);
    var r = await zx(['index', arc]);
    expect(r.out, contains('1 files'), reason: '$r');
    final c = File('$src/c.txt').readAsBytesSync();
    await zx(['d', arc, 'src/c.txt']);
    r = await zx(['search', arc, '-sha1=${hex(Sha1.hash(c))}']);
    expect(r.code, 1, reason: '$r');
    r = await zx(['search', arc, '-sha1=${hex(Sha1.hash(c))}', '-mversion=1']);
    expect(r.code, 0, reason: '$r');
    expect(r.out, contains('src/c.txt'));
  });

  test('an interrupted run keeps its batches and resumes', () {
    final db = ZxDatabase.open(arc);
    final v = ZxArchiveView.open(arc)!;
    try {
      var n = 0;
      expect(
          () => ZxContentIndexer.run(db, v, [ZxSha1Extractor()], batchFiles: 1,
                  onProgress: (p) {
                if (++n == 3) throw StateError('stop');
              }),
          throwsStateError);
      // two batches were committed before the third file
      final done =
          ZxMetaDb(db.readSnapshot()).scan(ZxMetaSchema.fingerprints).length;
      expect(done, 2);
      final r = ZxContentIndexer.run(db, v, [ZxSha1Extractor()]);
      expect(r.files, 2);
      expect(r.known, 2);
      expect(ZxContentIndexer.status(db.readSnapshot())['sha1']!.files, 4);
    } finally {
      v.close();
      db.close();
    }
  });

  test('-mreindex reads everything again', () async {
    await zx(['index', arc]);
    final r = await zx(['index', arc, '-mreindex']);
    expect(r.out, contains('4 files'), reason: '$r');
    expect(r.out, isNot(contains('already')));
  });

  test('a fingerprint written through SQL is found by its value', () async {
    final sha = '11' * 32;
    var r = await zx([
      'sql',
      arc,
      "INSERT INTO zx_fingerprints (sha256, algorithm, value) "
          "VALUES (x'$sha', 'md5', x'00112233')"
    ]);
    expect(r.code, 0, reason: '$r');
    final db = ZxDatabase.open(arc, readOnly: true);
    try {
      final hits = ZxMetaSchema.lookupFingerprint(
          db.readSnapshot(), 'md5', Uint8List.fromList([0, 0x11, 0x22, 0x33]));
      expect(hits.map(hex), [sha]);
    } finally {
      db.close();
    }
    r = await zx(
        ['sql', arc, "DELETE FROM zx_fingerprints WHERE algorithm = 'md5'"]);
    expect(r.code, 0, reason: '$r');
    final db2 = ZxDatabase.open(arc, readOnly: true);
    try {
      expect(
          ZxMetaSchema.lookupFingerprint(db2.readSnapshot(), 'md5',
              Uint8List.fromList([0, 0x11, 0x22, 0x33])),
          isEmpty);
    } finally {
      db2.close();
    }
  });

  test('a multi-volume archive is refused with a warning', () async {
    final big = '${tmp.path}/vols';
    Directory(big).createSync();
    final f = File('$big/r.bin');
    final b = Uint8List(300000);
    for (var i = 0; i < b.length; i++) {
      b[i] = (i * 2654435761) >> 13 & 255;
    }
    f.writeAsBytesSync(b);
    final set = '${tmp.path}/v.zx';
    var r = await zx(['a', '-v100k', '-mx0', set, big]);
    expect(r.code, 0, reason: '$r');
    final last = tmp
        .listSync()
        .whereType<File>()
        .map((x) => x.path)
        .where((p) => p.contains('v.zx'))
        .toList()
      ..sort();
    r = await zx(['index', last.last]);
    expect(r.code, 1, reason: '$r');
    expect(r.err, contains('multi-volume'));
  });
}
