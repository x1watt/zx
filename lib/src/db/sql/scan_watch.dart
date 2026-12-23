/// Says when a statement read a whole table: every row, to the end, with no
/// key narrowing it. An application sets [onFullScan] to count, log or
/// refuse such statements (a `LIKE` over a table of blobs read 200 MB to
/// delete nothing). Unset, it costs one comparison at the end of a scan.
library;

abstract final class ZxScanWatch {
  /// Called at the end of a whole-table read with the table, the rows read
  /// and the statement that was running.
  static void Function(String table, int rows, String sql)? onFullScan;

  /// The statement being run, kept only while somebody listens. A cursor
  /// read after another statement started is reported under that one.
  static String sql = '';

  static void note(String table, int rows) {
    final f = onFullScan;
    if (f != null) f(table, rows, sql);
  }
}
