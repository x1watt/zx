// An UPDATE that leaves a row as it was: counted as SQLite counts it, not
// written (each write is a generation of the file, a whole commit).

import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:zx/zxdb.dart';

void main() {
  late Directory dir;
  late String path;
  late ZxSqlDb db;
  int changes() => db.select('SELECT changes() AS n').first['n'] as int;
  int size() => File(path).lengthSync();

  setUp(() {
    dir = Directory.systemTemp.createTempSync('zxsame');
    path = '${dir.path}/t.zx';
    db = ZxSqlDb.open(path);
    db.execute('CREATE TABLE r (id TEXT PRIMARY KEY, closed INTEGER, x, b BLOB)');
    db.execute("INSERT INTO r VALUES ('a', 0, 1, x'0102')");
  });
  tearDown(() {
    db.dispose();
    dir.deleteSync(recursive: true);
  });

  test('a value set to what it was counts and writes nothing', () {
    final before = size();
    db.execute("UPDATE r SET closed = 0 WHERE id = 'a'");
    expect(changes(), 1, reason: 'matched rows count, as in SQLite');
    db.execute("UPDATE r SET b = ? WHERE id = 'a'", [Uint8List.fromList([1, 2])]);
    expect(changes(), 1);
    expect(size(), before, reason: 'no generation for a row left as it was');
  });

  test('a change of type is a change', () {
    db.execute("UPDATE r SET x = 1.0 WHERE id = 'a'");
    expect(db.select("SELECT typeof(x) AS t FROM r").first['t'], 'real');
  });

  test('RETURNING still returns an unchanged row', () {
    final rows = db.select("UPDATE r SET closed = 0 WHERE id = 'a' RETURNING id");
    expect(rows.map((e) => e['id']), ['a']);
  });

  test('a real change is written and read back after reopening', () {
    db.execute("UPDATE r SET closed = 1 WHERE id = 'a'");
    db.dispose();
    db = ZxSqlDb.open(path);
    expect(db.select('SELECT closed FROM r').first['closed'], 1);
  });
}
