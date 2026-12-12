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
import '../../format/zx/zx_reader.dart' show ZxArchiveReader;
import '../../crypto/sha1.dart';
import '../keycodec.dart';
import '../meta/meta_store.dart';
import '../record.dart';
import '../system/archive_view.dart';
import '../zxdb.dart';
import 'content_image.dart';
import 'content_text.dart';
import '../../util/edit_distance.dart';

/// Computes facts about one file from its bytes.
abstract class ZxExtractor {
  /// The name used on the command line (`-mindex=sha1`) and in the state.
  String get id;

  /// Raised when the extractor's output changes: content indexed by an
  /// older version is read again.
  int get version;

  /// Whether the extractor wants a file of [size] bytes at [path] (a
  /// file it does not want is not read for it).
  bool wants(String path, int size) => true;

  /// Starts a file (its content is [sha256]).
  void begin(Uint8List sha256, String path, int size);

  /// The next piece of the file's bytes; false when the extractor needs no
  /// more of this file (the file is read no further once every extractor
  /// on it said so).
  bool add(Uint8List data, int start, int end);

  /// Ends the file and writes what it found, in the batch's transaction
  /// (or keeps it for [flush]).
  void finish(ZxIndexSink sink);

  /// Writes what [finish] kept, at the end of each batch.
  void flush(ZxIndexSink sink) {}

  /// Forgets everything the extractor wrote, in [t]: on `-mreindex` and
  /// when the version of the extractor changed.
  void reset(ZxWriteTxn t) {}
}

/// Where an extractor writes: the batch's transaction, its metadata
/// tables, and the time of the run (ISO 8601, UTC).
class ZxIndexSink {
  final ZxWriteTxn txn;
  final ZxMetaDb meta;
  final String created;
  ZxIndexSink(this.txn, this.meta, this.created);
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
  bool add(Uint8List data, int start, int end) {
    _h.update(data, start, end - start);
    return true;
  }

  @override
  void finish(ZxIndexSink sink) => sink.meta.put(ZxMetaSchema.fingerprints,
      [_sha!, algorithm, _h.digest(), 'zx', sink.created]);
}

/// The extractors zx knows, by id.
final Map<String, ZxExtractor Function()> zxExtractors = {
  'sha1': ZxSha1Extractor.new,
  'text': ZxTextExtractor.new,
  'image': ZxImageExtractor.new,
  'image-good': () => ZxImagePointsExtractor(ZxImageLevel.good),
  'image-best': () => ZxImagePointsExtractor(ZxImageLevel.best),
};

/// What `all` indexes: the image level normal only (the feature points
/// make an archive much larger, so they are asked by name).
const List<String> zxDefaultExtractors = ['sha1', 'text', 'image'];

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
  /// The words a `-mindex=` list takes, as a person types them.
  static const List<String> indexWords = [
    'all',
    'sha1',
    'text',
    'image',
    'image:normal',
    'image:good',
    'image:best',
  ];

  /// Plain words for the same: words, pictures, good, best...
  static String _canonical(String s) => switch (s) {
        'words' || 'word' || 'texts' => 'text',
        'images' ||
        'picture' ||
        'pictures' ||
        'photo' ||
        'photos' ||
        'normal' ||
        'image-normal' =>
          s == 'normal' || s == 'image-normal' ? 'image:normal' : 'image',
        'good' || 'image-good' => 'image:good',
        'best' || 'image-best' => 'image:best',
        'sha-1' => 'sha1',
        _ =>
          s.replaceFirst(RegExp(r'^(images|pictures?|photos?)[:=]'), 'image:'),
      };

  /// The extractor ids of a `-mindex=` list: empty or 'all' for the
  /// default ones; throws an ArgumentError naming an unknown one, and the
  /// word nearest to it.
  static List<String> parseIds(String? list) {
    if (list == null ||
        list.trim().isEmpty ||
        list.trim().toLowerCase() == 'all') {
      return zxDefaultExtractors;
    }
    final ids = <String>[];
    for (var s in list.split(RegExp(r'[,+ ]+'))) {
      s = _canonical(s.trim().toLowerCase());
      if (s.isEmpty) continue;
      if (!indexWords.contains(s)) {
        var near = '', nearD = 3;
        for (final k in indexWords) {
          final d = editDistance(s, k);
          if (d < nearD) {
            nearD = d;
            near = k;
          }
        }
        throw ArgumentError('unknown index "$s"'
            '${near.isEmpty ? '' : '; did you mean $near ?'} '
            '(choose from: ${indexWords.join(', ')})');
      }
      // image:normal, image:good, image:best (each with the level normal)
      switch (s) {
        case 'image:normal':
          s = 'image';
        case 'image:good' || 'image:best':
          ids.add('image');
          s = 'image-${s.substring(6)}';
        case 'all':
          ids.addAll(zxDefaultExtractors);
          continue;
      }
      if (!ids.contains(s)) ids.add(s);
    }
    for (final id in ids) {
      if (!zxExtractors.containsKey(id)) {
        throw ArgumentError(
            'unknown index "$id" (known: ${zxExtractors.keys.join(', ')})');
      }
    }
    return ids;
  }

  /// The extractors a `-mindex=` list takes away: the image levels above
  /// the one it names (image:normal drops good and best, image:good
  /// drops best).
  static List<String> dropsOf(String? list) {
    if (list == null) return const [];
    final out = <String>{};
    for (final s in list.split(RegExp(r'[,+ ]+'))) {
      switch (_canonical(s.trim().toLowerCase())) {
        case 'image:normal':
          out.addAll(['image-good', 'image-best']);
        case 'image:good':
          out.add('image-best');
      }
    }
    return out.toList();
  }

  /// The distinct contents of the last generation of [archive] that [x]
  /// wants, and their bytes: what a first run of [x] reads.
  static (int, int) wanted(ZxArchiveView archive, ZxExtractor x) {
    final gens = archive.generations;
    if (gens.isEmpty) return (0, 0);
    final seen = <String>{};
    var n = 0, bytes = 0;
    for (final e in archive.indexOf(gens.last).entries) {
      final sha = e.sha256;
      if (e.kind != ZxKind.file || sha == null || e.unsupported != null) {
        continue;
      }
      if (!x.wants(e.path, e.size) || !seen.add(String.fromCharCodes(sha))) {
        continue;
      }
      n++;
      bytes += e.size;
    }
    return (n, bytes);
  }

  /// Drops from [db] the image levels a `-mindex=` [list] goes below
  /// ([dropsOf]); returns the ids dropped (empty: none was there).
  static List<String> dropAbove(ZxDatabase db, String? list) {
    final drops = dropsOf(list);
    if (drops.isEmpty) return const [];
    final st = status(db.readSnapshot());
    final there = [
      for (final id in drops)
        if (st[id] != null) id
    ];
    if (there.isEmpty) return const [];
    db.transaction((t) {
      for (final id in there) {
        drop(t, zxExtractors[id]!());
      }
    }, comment: 'content index: drop ${there.join(',')}');
    return there;
  }

  /// Forgets everything [x] wrote, its state and done marks, in [t].
  static void drop(ZxWriteTxn t, ZxExtractor x) {
    final done = t.tree(doneTree);
    if (done != null) {
      final from = encodeKey([x.id]);
      done.deleteRange(from: from, to: prefixEnd(from));
    }
    t.tree(stateTree)?.delete(encodeKey([x.id]));
    x.reset(t);
  }

  /// After an update of the archive at [path]: indexes what the update
  /// added, with the extractors [requested] (`zx a -mindex`) and the ones
  /// the archive already has (an index, once made, stays up to date).
  /// Null when there is nothing to do (no index asked, none there).
  /// Throws a ZxDbException for a multi-volume archive when an index is
  /// asked (they have no database).
  static (List<String>, ZxIndexResult)? afterUpdate(String path,
      {List<String>? requested, String? password}) {
    final view = ZxArchiveView.open(path, password: password);
    if (view == null) return null;
    try {
      if (view.reader.volumes.multi) {
        if (requested == null || requested.isEmpty) return null;
        throw ZxDbException(
            'a multi-volume archive has no database, so no content index',
            ZxDbError.unsupported);
      }
      final have = <String>[];
      final ro = ZxDatabase.open(path, password: password, readOnly: true);
      try {
        have.addAll(status(ro.readSnapshot()).keys);
      } finally {
        ro.close();
      }
      final want = <String>{...have, ...?requested};
      final ids = zxExtractors.keys.where(want.contains).toList();
      if (ids.isEmpty) return null;
      final db = ZxDatabase.open(path, password: password);
      try {
        return (
          ids,
          run(db, view, [for (final id in ids) zxExtractors[id]!()])
        );
      } finally {
        db.close();
      }
    } finally {
      view.close();
    }
  }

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

    // a reindex, or an extractor of another version, starts from nothing
    final restart = [
      for (final x in extractors)
        if (reindex || (st[x.id] != null && st[x.id]!.version != x.version)) x
    ];
    if (restart.isNotEmpty) {
      db.transaction((t) {
        for (final x in restart) {
          drop(t, x);
        }
      },
          comment:
              'content index: reindex ${restart.map((x) => x.id).join(',')}');
      for (final x in restart) {
        st.remove(x.id);
      }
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
    final blocks = _Blocks(archive.reader);
    var i = 0;
    while (i < list.length) {
      // one batch, one transaction: each file is read and its rows written
      // at once (nothing of a batch waits in memory), then the done marks
      // and the state
      final created = now().toUtc().toIso8601String();
      db.transaction((t) {
        final meta = ZxMetaDb(t);
        final sink = ZxIndexSink(t, meta, created);
        final done = t.tree(doneTree) ?? t.createTree(doneTree);
        var bFiles = 0, bBytes = 0;
        meta.batch(() {
          while (
              i < list.length && bFiles < batchFiles && bBytes < batchBytes) {
            final w = list[i++];
            String? error;
            try {
              for (final x in w.want) {
                x.begin(w.sha, w.entry.path, w.entry.size);
              }
              final more = List<bool>.filled(w.want.length, true);
              // false once no extractor wants more of the file
              bool feed(Uint8List data, int start, int end) {
                var any = false;
                for (var k = 0; k < w.want.length; k++) {
                  if (more[k]) more[k] = w.want[k].add(data, start, end);
                  any = any || more[k];
                }
                return any;
              }

              final e = w.entry;
              if (e.sparse == null) {
                // straight from the decoded blocks, the last one kept: the
                // files of a solid block are next to each other in [list]
                final x = e.extents;
                for (var j = 0; j + 2 < x.length; j += 3) {
                  if (x[j + 2] == 0) continue;
                  final data = blocks.read(w.view.index, x[j]);
                  var p = x[j + 1];
                  final end = p + x[j + 2];
                  var go = true;
                  while (p < end && go) {
                    final q = end - p > buf.length ? p + buf.length : end;
                    go = feed(data, p, q);
                    p = q;
                  }
                  if (!go) break;
                }
              } else {
                final s = ZxEntryStream(archive.reader, w.view.index, e);
                while (true) {
                  final n = s.read(buf, 0, buf.length);
                  if (n <= 0 || !feed(buf, 0, n)) break;
                }
              }
              for (final x in w.want) {
                x.finish(sink);
              }
            } catch (e) {
              error = '${w.entry.path}: $e';
            }
            for (final x in w.want) {
              final c = counts[x.id]!;
              counts[x.id] = error == null
                  ? (c.$1 + 1, c.$2 + w.entry.size, c.$3)
                  : (c.$1, c.$2, c.$3 + 1);
              if (error == null) {
                done.put(encodeKey([x.id, w.sha]), encodeRecord([x.version]));
              }
            }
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
        });
        for (final x in extractors) {
          x.flush(sink);
        }
        final last = i >= list.length;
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

/// Decoded blocks, the last one kept (by where it is in the archive, as
/// the block numbers of two generations differ).
class _Blocks {
  final ZxArchiveReader reader;
  _Blocks(this.reader);
  int _volume = -1, _offset = -1;
  Uint8List? _data;

  Uint8List read(ZxIndex idx, int n) {
    final ref = idx.blocks[n];
    if (ref.volume != _volume || ref.offset != _offset || _data == null) {
      _data = reader.readBlock(idx, n);
      _volume = ref.volume;
      _offset = ref.offset;
    }
    return _data!;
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
