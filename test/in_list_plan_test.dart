// A list of values of a unique key is looked up value by value, however
// long the list and whatever the size of the table.
import 'package:test/test.dart';
import 'package:zx/zxdb.dart';

void main() {
  late ZxSqlDb db;
  const rows = 2000;
  setUp(() {
    db = zxDbOpenMemory();
    db.execute('CREATE TABLE p (id TEXT UNIQUE, room TEXT, n INTEGER, v TEXT, '
        'UNIQUE (room, n))');
    db.execute('CREATE INDEX p_v ON p (v)');
    db.transaction(() {
      for (var i = 0; i < rows; i++) {
        db.execute('INSERT INTO p VALUES (?, ?, ?, ?)',
            ['id$i', 'r${i % 4}', i, 'v${i % 3}']);
      }
    });
  });
  tearDown(() => db.dispose());

  String plan(String sql, List<Object?> args) => db
      .select('EXPLAIN QUERY PLAN $sql', args)
      .map((r) => r['detail'])
      .join('; ');
  String marks(int n) => List.filled(n, '?').join(',');
  List<Object?> ids(int n) => [for (var i = 0; i < n; i++) 'id${i * 7}'];

  test('1 to 100 ids are searched, and give the rows a scan gives', () {
    for (final n in [1, 4, 5, 6, 20, 100]) {
      final q = 'SELECT n FROM p WHERE id IN (${marks(n)})';
      expect(plan(q, ids(n)), startsWith('SEARCH p USING'), reason: '$n ids');
      final got = [for (final r in db.select(q, ids(n))) r['n'] as int]..sort();
      expect(got, [for (var i = 0; i < n; i++) i * 7]);
    }
  });

  test('with a LIMIT, with other terms, repeated and unknown ids', () {
    expect(plan('SELECT v FROM p WHERE id IN (${marks(20)}) LIMIT ?', [...ids(20), 20]),
        startsWith('SEARCH'));
    expect(plan('SELECT v FROM p WHERE id IN (${marks(20)}) AND v = ?', [...ids(20), 'v1']),
        startsWith('SEARCH p USING INDEX sqlite_autoindex_p_1'));
    final r = db.select('SELECT n FROM p WHERE id IN (?,?,?,?,?,?)',
        ['id3', 'id3', 'no', null, 'id9', 'id1']);
    expect({for (final x in r) x['n']}, {3, 9, 1});
    expect(r.length, 3);
  });

  test('one column fixed, the other a list: the unique pair is searched', () {
    expect(plan('SELECT v FROM p WHERE room = ? AND n IN (${marks(8)})',
        ['r1', for (var i = 0; i < 8; i++) i]), startsWith('SEARCH'));
  });

  test('sorted: the few rows are found first, then sorted', () {
    for (final by in ['rowid DESC', 'n', 'v']) {
      final q = 'SELECT n FROM p WHERE id IN (${marks(6)}) ORDER BY $by LIMIT 4';
      expect(plan(q, ids(6)), contains('SEARCH p USING INDEX sqlite_autoindex_p_1'),
          reason: by);
    }
    expect([
      for (final r in db.select(
          'SELECT n FROM p WHERE id IN (${marks(6)}) ORDER BY rowid DESC LIMIT 4', ids(6)))
        r['n']
    ], [35, 28, 21, 14]);
  });

  test('a list longer than the table is read once, not looked up', () {
    db.execute('CREATE TABLE s (id TEXT UNIQUE, v TEXT)');
    for (var i = 0; i < 5; i++) {
      db.execute('INSERT INTO s VALUES (?, ?)', ['id$i', 'v']);
    }
    expect(plan('SELECT v FROM s WHERE id IN (${marks(50)})', ids(50)), startsWith('SCAN'));
  });
}
