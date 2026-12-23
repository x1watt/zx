// ZxScanWatch: a statement that read a whole table says so.
import 'package:test/test.dart';
import 'package:zx/zxdb.dart';

void main() {
  late ZxSqlDb db;
  final told = <String>[];
  setUp(() {
    told.clear();
    db = zxDbOpenMemory();
    db.execute('CREATE TABLE p (k TEXT PRIMARY KEY, n INTEGER, v TEXT)');
    db.execute('CREATE INDEX p_n ON p (n)');
    for (var i = 0; i < 50; i++) {
      db.execute('INSERT INTO p (k, n, v) VALUES (?, ?, ?)', ['k$i', i, 'v$i']);
    }
    ZxScanWatch.onFullScan = (t, rows, sql) => told.add('$t $rows $sql');
  });
  tearDown(() {
    ZxScanWatch.onFullScan = null;
    db.dispose();
  });

  test('a keyed read, a key range and an indexed read say nothing', () {
    db.select('SELECT v FROM p WHERE k = ?', ['k7']);
    db.select("SELECT v FROM p WHERE k >= 'k1' AND k < 'k2'");
    db.select('SELECT v FROM p WHERE n = 9');
    db.select('SELECT v FROM p WHERE n > 40');
    db.execute("DELETE FROM p WHERE k >= 'up:' AND k < 'up;'");
    db.select('SELECT v FROM p WHERE rowid = 3');
    expect(told, isEmpty);
  });

  test('a filter no key serves reads every row, and says which statement', () {
    db.select("SELECT k FROM p WHERE v = 'v3'");
    expect(told, ["p 50 SELECT k FROM p WHERE v = 'v3'"]);
    told.clear();
    db.execute("DELETE FROM p WHERE v LIKE 'zz%'");
    expect(told.single, startsWith('p 50 DELETE'));
    told.clear();
    db.prepare('UPDATE p SET n = 0 WHERE v = ?').execute(['none']);
    expect(told.single, startsWith('p 50 UPDATE'));
  });

  test('a read that stops early is not a whole-table read', () {
    db.select('SELECT k FROM p LIMIT 5');
    expect(told, isEmpty);
  });

  test('nobody listening: nothing is kept', () {
    ZxScanWatch.onFullScan = null;
    ZxScanWatch.sql = '';
    db.select("SELECT k FROM p WHERE v = 'v3'");
    expect(ZxScanWatch.sql, '');
  });
}
