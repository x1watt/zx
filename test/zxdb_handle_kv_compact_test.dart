// A file written only through a KV store is compacted as one written by SQL.
import 'dart:io';
import 'dart:math';

import 'package:test/test.dart';
import 'package:zx/zxdb.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('zxkv_'));
  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> churn(ZxDb db, int commits) async {
    final kv = db.kv('sent');
    final r = Random(1);
    String pad() => String.fromCharCodes([for (var i = 0; i < 1500; i++) 33 + r.nextInt(90)]);
    for (var i = 0; i < commits; i++) {
      // A few rows, written again and again: nothing new to keep.
      kv.batch((b) {
        for (var k = 0; k < 20; k++) {
          b.putString('row$k', '$i $k ${pad()}');
        }
      });
      if (i % 16 == 0) await Future<void>.delayed(Duration.zero);
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  test('KV writes alone do not let the file grow without end', () async {
    final path = '${dir.path}/a.zx';
    final db = ZxSqlDb.open(path, options: ZxDbStoreOptions(compression: 'store', durable: false));
    await churn(db, 1500);
    expect(File(path).lengthSync(), lessThan(14 << 20));
    expect(db.stats().generations, lessThan(1500));
    expect(db.kv('sent').getString('row3'), startsWith('1499 3 '));
    db.dispose();
    final again = ZxSqlDb.open(path);
    expect(again.kv('sent').getString('row19'), startsWith('1499 19 '));
    again.dispose();
  });

  test('a file that grew before is taken back at the first look', () async {
    final path = '${dir.path}/b.zx';
    final off = ZxSqlDb.open(path, autoCompact: false,
        options: ZxDbStoreOptions(compression: 'store', durable: false));
    await churn(off, 600);
    off.dispose();
    final was = File(path).lengthSync();
    expect(was, greaterThan(14 << 20));
    final db = ZxSqlDb.open(path);
    await churn(db, 40);
    expect(File(path).lengthSync(), lessThan(was ~/ 3));
    db.dispose();
  });

  test('not when it was asked not to, and not after it was closed', () async {
    final path = '${dir.path}/c.zx';
    final db = ZxSqlDb.open(path, autoCompact: false,
        options: ZxDbStoreOptions(compression: 'store', durable: false));
    await churn(db, 400);
    expect(db.stats().generations, greaterThanOrEqualTo(400));
    db.dispose();
    final on = ZxSqlDb.open(path);
    final kv = on.kv('sent');
    for (var i = 0; i < 40; i++) {
      kv.putString('x', '$i');
    }
    on.dispose(); // the look was still to come
    await Future<void>.delayed(const Duration(milliseconds: 20));
  });
}
