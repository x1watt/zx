// A 'fast' store writes its index with LZ4 too, once the index is past
// 64 KB: it reopens and reads every entry back, plain and encrypted.
import 'dart:io';

import 'package:test/test.dart';
import 'package:zx/zxdb.dart';

void main() {
  for (final secret in [null, 'a' * 64]) {
    test('a big index of a fast store reopens (${secret == null ? 'plain' : 'encrypted'})', () {
      final dir = Directory.systemTemp.createTempSync('zx_idx_fast');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/s.zx';
      var db = ZxSqlDb.open(path,
          password: secret, scryptLog2N: 1, autoCompact: false);
      var kv = db.kv('k');
      // One commit per entry: the index grows by a block each time, and a
      // checkpoint of it soon passes 64 KB.
      for (var i = 0; i < 4000; i++) {
        kv.putString('key$i', 'value $i');
      }
      final grownTo = File(path).lengthSync();
      expect(grownTo, greaterThan(1 << 20));
      db.dispose();

      db = ZxSqlDb.open(path, password: secret, scryptLog2N: 1, autoCompact: false);
      kv = db.kv('k');
      for (var i = 0; i < 4000; i++) {
        expect(kv.getString('key$i'), 'value $i');
      }
      kv.putString('after', 'reopen');
      db.dispose();

      db = ZxSqlDb.open(path, password: secret, scryptLog2N: 1, autoCompact: false);
      expect(db.kv('k').getString('after'), 'reopen');
      expect(db.kv('k').getString('key3999'), 'value 3999');
      db.dispose();
    });
  }
}
