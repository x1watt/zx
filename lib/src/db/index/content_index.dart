// The content index of a .zx archive (docs/plan-find.md 2 and 3): facts
// derived from the bytes of its files (SHA-1 today; the text of a file and
// image fingerprints later), kept in the archive's database keyed by
// content (SHA-256), so one row serves every copy and every generation.
//
// An [ZxExtractor] reads a file's bytes once, in pieces, and gives rows.
// [ZxContentIndexer.run] finds the content the chosen extractors have not
// seen yet, reads each one once (in block order, so solid blocks decode
// once), and commits the rows in batches: each batch is a database commit,
// an incremental Index of the archive, no entry or data block rewritten.
// An interrupted run keeps what its batches committed.
//
// Trees (besides the metadata tables the rows go to):
//   zx_index_state  extractor id -> record (version, generation, files,
//                   bytes, failed): the last archive generation fully
//                   covered by that extractor at that version
//   zx_index_done   (extractor id, sha256) -> record (version): content
//                   already read by the extractor (also when it gave no
//                   row), so copies and a resumed run are not read again

import 'dart:typed_data';

import '../../format/zx/zx_format.dart';
import '../../format/zx/zx_handler.dart' show ZxEntryStream;
import '../../crypto/sha1.dart';
import '../keycodec.dart';
import '../meta/meta_store.dart';
import '../record.dart';
import '../system/archive_view.dart';
import '../zxdb.dart';

/// Computes facts about one file from its bytes.
abstract class ZxExtractor {
  /// The name used on the command line (`-mindex=sha1`) and in the state.
  String get id;

  /// Raised when the extractor's output changes: content indexed by an
  /// older version is read again.
  int get version;

  /// Whether the extractor wants a file of [size] bytes at [path].
  bool wants(String path, int size) => true;

  /// Starts a file (its content is [sha256]).
  void begin(Uint8List sha256, String path, int size);

  /// The next piece of the file's bytes.
  void add(Uint8List data, int start, int end);

  /// Ends the file and gives its rows: (table, row) pairs for the
  /// metadata tables; [created] is the time of the run (ISO 8601, UTC).
  List<(MetaTableSpec, List<Object?>)> finish(String created);
}

/// SHA-1 of every file, as a zx_fingerprints row (algorithm 'sha1', the
/// 20 byte digest as the value), found again through zx_fp_lookup.
class ZxSha1Extractor extends ZxExtractor {
  static const algorithm = 'sha1';
  final Sha1 _h = Sha1();
  Uint8List? _sha;

  @override
  String get id => 'sha1';
  @override
  int get version => 1;

  @override
  void begin(Uint8List sha256, String path, int size) {
    _sha = sha256;
    _h.init();
  }

  @override
  void add(Uint8List data, int start, int end) =>
      _h.update(data, start, end - start);

  @override
  List<(MetaTableSpec, List<Object?>)> finish(String created) => [
        (
          ZxMetaSchema.fingerprints,
          [_sha!, algorithm, _h.digest(), 'zx', created]
        )
      ];
}

/// The extractors zx knows, by id.
final Map<String, ZxExtractor Function()> zxExtractors = {
  'sha1': ZxSha1Extractor.new,
};

/// What one extractor has covered (`zx index -mstatus`).
class ZxIndexStatus {
  final String id;
  final int version;

  /// The last archive generation fully indexed (0: never).
  final int generation;
  final int files;
  final int bytes;
  final int failed;
  const ZxIndexStatus(this.id, this.version, this.generation, this.files,
      this.bytes, this.failed);
}

/// Progress of a run: files and bytes read so far of the total to read.
class ZxIndexProgress {
  final int files, totalFiles, bytes, totalBytes, failed;
  final String path;
  const ZxIndexProgress(this.files, this.totalFiles, this.bytes,
      this.totalBytes, this.failed, this.path);
}

/// The result of [ZxContentIndexer.run].
class ZxIndexResult {
  /// Contents read, bytes read, contents that could not be read, commits.
  final int files, bytes, failed, commits;

  /// Contents skipped because they were indexed before.
  final int known;
  final List<String> errors;
  const ZxIndexResult(this.files, this.bytes, this.failed, this.commits,
      this.known, this.errors);
}

class ZxContentIndexer {
  static const stateTree = 'zx_index_state';
  static const doneTree = 'zx_index_done';

  /// The extractors' state in [s], by id.
  static Map<String, ZxIndexStatus> status(ZxSnapshot s) {
    final t = s.tree(stateTree);
    final out = <String, ZxIndexStatus>{};
    if (t == null) return out;
    final c = t.scan();
    try {
      while (c.moveNext()) {
        final id = decodeKey(c.key).first as String;
        final r = decodeRecord(c.value);
        int at(int i) => i < r.length && r[i] is int ? r[i] as int : 0;
        out[id] = ZxIndexStatus(id, at(0), at(1), at(2), at(3), at(4));
      }
    } finally {
      c.close();
    }
    return out;
  }

  /// The last generation of [archive] that wrote files: the one an
  /// index must cover to be up to date (database commits, the index's own
  /// included, write none).
  static int contentGeneration(ZxArchiveView archive) {
    var last = 0;
    for (final g in archive.generations) {
      if (g.added > 0 || g.deleted > 0) last = g.number;
    }
    return last;
  }

  static void _putStatus(ZxWriteTxn t, ZxIndexStatus st) {
    final tree = t.tree(stateTree) ?? t.createTree(stateTree);
    tree.put(
        encodeKey([st.id]),
        encodeRecord(
            [st.version, st.generation, st.files, st.bytes, st.failed]));
  }

  /// Reads the content of [archive] that [extractors] have not indexed
  /// and commits their rows into [db] (the database of the same archive),
  /// a batch at a time: at most [batchFiles] contents or [batchBytes]
  /// bytes read per commit. With [reindex] the extractors start again
  /// from nothing. [onProgress] is called after each content.
  static ZxIndexResult run(
      ZxDatabase db, ZxArchiveView archive, List<ZxExtractor> extractors,
      {bool reindex = false,
      int batchFiles = 2000,
      int batchBytes = 256 << 20,
      void Function(ZxIndexProgress p)? onProgress,
      DateTime Function() now = DateTime.now}) {
    if (archive.reader.volumes.multi) {
      throw const ZxDbException(
          'a multi-volume archive has no database, so it has no content '
          'index',
          ZxDbError.unsupported);
    }
    final snap = db.readSnapshot();
    final st = status(snap);
    final latest = contentGeneration(archive);

    if (reindex) {
      db.transaction((t) {
        final done = t.tree(doneTree);
        for (final x in extractors) {
          if (done != null) {
            final from = encodeKey([x.id]);
            done.deleteRange(from: from, to: prefixEnd(from));
          }
          t.tree(stateTree)?.delete(encodeKey([x.id]));
        }
      },
          comment:
              'content index: reindex ${extractors.map((x) => x.id).join(',')}');
      st.clear();
    }

    // From which generation each extractor must look (0: every one).
    final from = <ZxExtractor, int>{};
    for (final x in extractors) {
      final s = st[x.id];
      from[x] = s != null && s.version == x.version ? s.generation : 0;
    }
    final lowest = from.values.fold<int>(latest, (a, b) => a < b ? a : b);

    // The content to read: each SHA-256 once, with an entry that holds it
    // and the extractors that still want it.
    final work = <String, _Work>{};
    final skipped = <String>{};
    final doneT = db.readSnapshot().tree(doneTree);
    bool isDone(ZxExtractor x, Uint8List sha) {
      final v = doneT?.get(encodeKey([x.id, sha]));
      if (v == null) return false;
      final r = decodeRecord(v);
      return r.isNotEmpty && r.first == x.version;
    }

    for (final g in archive.generations) {
      if (g.number <= lowest) continue;
      final v = archive.indexOf(g);
      for (final e in v.entries) {
        final sha = e.sha256;
        if (e.kind != ZxKind.file || sha == null || e.unsupported != null) {
          continue;
        }
        final key = String.fromCharCodes(sha);
        if (work.containsKey(key) || skipped.contains(key)) continue;
        final want = <ZxExtractor>[];
        for (final x in extractors) {
          final f = from[x]!;
          if (f > 0 && (e.since ?? g.number) <= f) continue;
          if (!x.wants(e.path, e.size)) continue;
          if (isDone(x, sha)) continue;
          want.add(x);
        }
        if (want.isEmpty) {
          skipped.add(key);
          continue;
        }
        work[key] = _Work(sha, e, v, want);
      }
    }

    // Block order: a solid block is decoded once for the files in it.
    final list = work.values.toList()
      ..sort((a, b) {
        final c = a.firstBlock - b.firstBlock;
        if (c != 0) return c;
        return a.firstOffset - b.firstOffset;
      });
    final totalBytes = list.fold<int>(0, (a, w) => a + w.entry.size);

    var files = 0, bytes = 0, failed = 0, commits = 0;
    final errors = <String>[];
    final counts = <String, (int, int, int)>{
      for (final x in extractors)
        x.id: reindex || st[x.id]?.version != x.version
            ? (0, 0, 0)
            : (st[x.id]!.files, st[x.id]!.bytes, st[x.id]!.failed),
    };
    final buf = Uint8List(1 << 20);
    var i = 0;
    while (i < list.length) {
      // one batch: read, then commit the rows and the done marks together
      final created = now().toUtc().toIso8601String();
      final batch = <(_Work, String?)>[];
      var bFiles = 0, bBytes = 0;
      final rows = <(MetaTableSpec, List<Object?>)>[];
      while (i < list.length && bFiles < batchFiles && bBytes < batchBytes) {
        final w = list[i++];
        String? error;
        try {
          for (final x in w.want) {
            x.begin(w.sha, w.entry.path, w.entry.size);
          }
          final s = ZxEntryStream(archive.reader, w.view.index, w.entry);
          while (true) {
            final n = s.read(buf, 0, buf.length);
            if (n <= 0) break;
            for (final x in w.want) {
              x.add(buf, 0, n);
            }
          }
          final got = [for (final x in w.want) ...x.finish(created)];
          rows.addAll(got);
        } catch (e) {
          error = '${w.entry.path}: $e';
        }
        batch.add((w, error));
        bFiles++;
        bBytes += w.entry.size;
        files++;
        bytes += w.entry.size;
        if (error != null) {
          failed++;
          if (errors.length < 100) errors.add(error);
        }
        onProgress?.call(ZxIndexProgress(
            files, list.length, bytes, totalBytes, failed, w.entry.path));
      }
      final last = i >= list.length;
      db.transaction((t) {
        final meta = ZxMetaDb(t);
        meta.batch(() {
          for (final (spec, row) in rows) {
            meta.put(spec, row);
          }
        });
        final done = t.tree(doneTree) ?? t.createTree(doneTree);
        for (final (w, error) in batch) {
          for (final x in w.want) {
            final c = counts[x.id]!;
            counts[x.id] = error == null
                ? (c.$1 + 1, c.$2 + w.entry.size, c.$3)
                : (c.$1, c.$2, c.$3 + 1);
            if (error == null) {
              done.put(encodeKey([x.id, w.sha]), encodeRecord([x.version]));
            }
          }
        }
        for (final x in extractors) {
          final c = counts[x.id]!;
          // the generation is covered only when the run got to the end
          final g = last ? latest : (from[x] ?? 0);
          _putStatus(t, ZxIndexStatus(x.id, x.version, g, c.$1, c.$2, c.$3));
        }
      }, comment: 'content index: ${extractors.map((x) => x.id).join(',')}');
      commits++;
    }
    if (list.isEmpty) {
      // nothing to read: the extractors still cover the last generation
      final need = extractors.any((x) {
        final s = st[x.id];
        return s == null || s.version != x.version || s.generation < latest;
      });
      if (need) {
        db.transaction((t) {
          for (final x in extractors) {
            final c = counts[x.id]!;
            _putStatus(
                t, ZxIndexStatus(x.id, x.version, latest, c.$1, c.$2, c.$3));
          }
        }, comment: 'content index: ${extractors.map((x) => x.id).join(',')}');
        commits++;
      }
    }
    return ZxIndexResult(files, bytes, failed, commits, skipped.length, errors);
  }
}

class _Work {
  final Uint8List sha;
  final ZxEntry entry;
  final ZxIndexView view;
  final List<ZxExtractor> want;
  _Work(this.sha, this.entry, this.view, this.want);
  int get firstBlock => entry.numExtents == 0 ? -1 : entry.extents[0];
  int get firstOffset => entry.numExtents == 0 ? 0 : entry.extents[1];
}
