// A store whose file was made with a costly key (zx's default for typed
// passwords) and is opened with a cheap one (its password is a random key):
// the first look compacts it to the cheap key, every page sealed again, so
// no later open runs the costly scrypt.
import 'dart:io';

import 'package:test/test.dart';
import 'package:zx/zx.dart';
import 'package:zx/zxdb.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('zxdb_keycost_'));
  tearDown(() => dir.deleteSync(recursive: true));

  final pw = 'ab' * 32;

  /// A file as ZxArchive.create makes it: the default key cost.
  Future<String> costly({String? signKey}) async {
    final path = '${dir.path}/a.zx';
    final src = File('${dir.path}/d.json')..writeAsStringSync('{"a":1}');
    final z = await ZxArchive.create(path, [ZxSource(src.path, storedAs: 'd.json')],
        options: ZxOptions(password: pw, signKey: signKey));
    await z.close();
    return path;
  }

  ZxDb open(String path, {String? signKey}) => ZxDb.open(path,
      password: pw,
      systemTables: true,
      options: ZxDbStoreOptions(
          compression: 'fast',
          durable: false,
          scryptLog2N: 1,
          signer: signKey == null ? null : parseSecretKey(signKey)));

  for (final signed in [false, true]) {
    test('${signed ? 'a sealed' : 'an'} archive moves to the cheap key at the '
        'first look, with every row', () async {
      final key = signed
          ? generateSecretKey().map((b) => b.toRadixString(16).padLeft(2, '0')).join()
          : null;
      final path = await costly(signKey: key);
      var db = open(path, signKey: key);
      expect(db.database!.store.keyCost, 15, reason: 'made with the default');
      db.execute('CREATE TABLE t (k TEXT PRIMARY KEY, v TEXT)');
      for (var i = 0; i < 300; i++) {
        db.execute('INSERT INTO t VALUES (?, ?)', ['k$i', 'value $i ' * 20]);
      }
      db.kv('cfg').putString('a', 'b');
      // The handle's own first look (after 32 writes) or this one.
      db.maybeCompact();
      expect(db.database!.store.keyCost, 1, reason: 'moved to the cheap key');
      db.dispose();

      ZxKeys.clearCache();
      final runs = zxKdfRuns;
      final sw = Stopwatch()..start();
      db = ZxDb.open(path, password: pw, readOnly: true, create: false);
      expect(db.select('SELECT COUNT(*) AS n FROM t').single['n'], 300);
      expect(db.select('SELECT v FROM t WHERE k = ?', ['k299']).single['v'],
          'value 299 ' * 20);
      expect(db.kv('cfg').getString('a'), 'b');
      expect(zxKdfRuns - runs, 1, reason: 'one derivation, of the cheap key');
      expect(sw.elapsedMilliseconds, lessThan(200));
      expect(db.maybeCompact(), isFalse);
      db.dispose();

      if (signed) {
        final problems = [
          for (final g in zxCheckSealsOfFile(path)) ...?g.problem == null ? null : [g.problem!]
        ];
        expect(problems, isEmpty, reason: 'sealed again by its admin');
      }
      expect(
          () => ZxDb.open(path, password: 'cd' * 32, readOnly: true, create: false),
          throwsA(isA<ZxDbException>()),
          reason: 'the new key is still the password');
    });
  }

  test('a file whose key is already as cheap as asked is left alone', () {
    final path = '${dir.path}/b.zx';
    final db = open(path);
    db.execute('CREATE TABLE t (a TEXT)');
    expect(db.database!.store.keyCost, 1);
    expect(db.maybeCompact(), isFalse, reason: 'the first look only records');
    db.dispose();
  });
}
