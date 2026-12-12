// One search over a .zx archive by content (docs/plan-find.md 6), shared by
// `zx search` and the library (ZxArchive.search): a file's exact copies
// (SHA-256, SHA-1), the same picture (PDQ), words in names and inside text
// files, files with similar bytes (TLSH). What the archive cannot answer
// (no index of a kind) comes back as notes, not errors.

import 'dart:typed_data';

import '../../crypto/sha1.dart';
import '../../crypto/sha256.dart';
import '../../format/zx/zx_format.dart' show ZxKind;
import '../../image/pdq.dart';
import '../../util/tlsh.dart';
import '../fts_text.dart' show ftsTokenize;
import '../meta/meta_store.dart';
import '../system/archive_view.dart';
import '../system/sys_vtab.dart';
import '../system/tlsh_index.dart';
import '../zxdb.dart';
import 'content_image.dart';
import 'content_index.dart';
import 'content_text.dart';

/// How a file was found.
enum ZxMatch {
  sha256('sha256'),
  sha1('sha1'),
  name('name'),
  text('text'),
  image('image'),
  imageTurned('image turned'),
  imageMirrored('image mirrored'),
  similar('tlsh');

  /// The word `zx search` shows.
  final String label;
  const ZxMatch(this.label);
}

/// What a search could not do in an archive.
enum ZxSearchNote {
  /// SHA-1 asked, and the archive has no SHA-1 index (zx index).
  noSha1Index,

  /// Words were looked for in names only: no text index.
  noTextIndex,

  /// A picture was not compared: no image index.
  noImageIndex,

  /// The picture asked is too plain (one colour, a gradient) to compare.
  plainPicture,

  /// A multi-volume archive: no database, so no index of any kind.
  multiVolume,
}

/// What to look for; any of it, all of it at once.
class ZxSearchQuery {
  Uint8List? sha256, sha1;

  /// A TLSH digest (T1...).
  String? tlsh;

  /// Words: all of them, "a phrase", a OR b.
  String? words;

  /// The PDQ hashes of a picture in its 8 orientations.
  List<ZxPdqHash>? image;

  /// The picture given is too plain to compare.
  bool plainPicture = false;

  /// [sha1] was asked for itself (a missing SHA-1 index is noted), not
  /// only as one of a file's hashes.
  bool sha1Asked = false;

  ZxSearchQuery({this.sha256, this.sha1, this.tlsh, this.words, this.image});

  bool get isEmpty =>
      sha256 == null &&
      sha1 == null &&
      tlsh == null &&
      image == null &&
      (words == null || words!.trim().isEmpty);

  /// A file's content: its hashes, and its picture when it is one.
  /// [feed] gives its bytes, calling the function it gets with each piece
  /// (data, length); [picture] gives its whole bytes when it may be a
  /// picture (null: too large to be read as one).
  factory ZxSearchQuery.ofContent(
      void Function(void Function(Uint8List data, int length)) feed,
      Uint8List? Function() picture) {
    final a = Sha256(), b = Sha1(), t = Tlsh();
    feed((data, n) {
      a.update(data, 0, n);
      b.update(data, 0, n);
      t.update(data, 0, n);
    });
    final q =
        ZxSearchQuery(sha256: a.digest(), sha1: b.digest(), tlsh: t.digest());
    final p = picture();
    if (p != null) {
      final h = ZxImageExtractor.hashesOf(p);
      if (h != null && h.first.quality < ZxPdq.minQuality) {
        q.plainPicture = true;
      } else {
        q.image = h;
      }
    }
    return q;
  }

  /// The content [bytes] (a file held in memory).
  factory ZxSearchQuery.ofBytes(Uint8List bytes) => ZxSearchQuery.ofContent(
      (update) => update(bytes, bytes.length),
      () => bytes.length <= ZxImageExtractor.maxBytes ? bytes : null);
}

/// One file found.
class ZxSearchHit {
  final String path;

  /// Its entry number in the generation searched.
  final int entry;
  final int size;

  /// The generation that wrote its content.
  final int generation;
  final ZxMatch match;

  /// Bits that differ (image), or the TLSH distance (similar).
  final int? distance;
  const ZxSearchHit(this.path, this.entry, this.size, this.generation,
      this.match, this.distance);
}

class ZxSearchResult {
  final List<ZxSearchHit> hits;
  final Set<ZxSearchNote> notes;
  const ZxSearchResult(this.hits, this.notes);
}

/// Searches the archive [view] (its file at [path], for its database) for
/// [q], as of [asOf] (null: the last generation): at most [n] files by
/// words, by picture and by similar bytes each (exact copies all), similar
/// bytes up to TLSH distance [maxDistance].
ZxSearchResult zxSearchArchive(ZxArchiveView view, String path, ZxSearchQuery q,
    {String? password, SysAsOf? asOf, int n = 20, int maxDistance = 100}) {
  final v = view.at(asOf);
  final gen = v.generation.number;
  final hits = <ZxSearchHit>[];
  final notes = <ZxSearchNote>{};
  final seen = <int>{};
  final multi = view.reader.volumes.multi;
  void add(int i, ZxMatch match, [int? distance]) {
    if (!seen.add(i)) return;
    final e = v.entries[i];
    hits.add(ZxSearchHit(e.path, i, e.size, e.since ?? gen, match, distance));
  }

  ZxDatabase? db;
  if (!multi) {
    try {
      db = ZxDatabase.open(path, password: password, readOnly: true);
    } on Object {
      db = null;
    }
  }
  try {
    final snap = db?.readSnapshot();
    final status = snap == null
        ? const <String, ZxIndexStatus>{}
        : ZxContentIndexer.status(snap);
    void missing(ZxSearchNote note) =>
        notes.add(multi ? ZxSearchNote.multiVolume : note);

    final s256 = q.sha256;
    if (s256 != null) {
      for (final i in v.findBySha256(s256)) {
        add(i, ZxMatch.sha256);
      }
    }
    final s1 = q.sha1;
    if (s1 != null) {
      if (status['sha1'] == null) {
        if (q.sha1Asked) missing(ZxSearchNote.noSha1Index);
      } else {
        for (final sha in ZxMetaSchema.lookupFingerprint(
            snap!, ZxSha1Extractor.algorithm, s1)) {
          for (final i in v.findBySha256(sha)) {
            add(i, ZxMatch.sha1);
          }
        }
      }
    }
    final words = q.words;
    if (words != null && words.trim().isNotEmpty) {
      // file names first, then the words inside files
      var named = 0;
      for (var i = 0; i < v.entries.length && named < n; i++) {
        final e = v.entries[i];
        if (e.kind != ZxKind.file) continue;
        if (ZxContentText.matches(words, ftsTokenize(e.path))) {
          add(i, ZxMatch.name);
          named++;
        }
      }
      if (status['text'] == null) {
        missing(ZxSearchNote.noTextIndex);
      } else {
        var found = 0;
        for (final m in ZxContentText.search(snap!, words, n: 1 << 30)) {
          for (final i in v.findBySha256(m.sha256)) {
            if (!seen.contains(i)) found++;
            add(i, ZxMatch.text);
          }
          if (found >= n) break;
        }
      }
    }
    if (q.plainPicture) notes.add(ZxSearchNote.plainPicture);
    final image = q.image;
    if (image != null) {
      if (status['image'] == null) {
        missing(ZxSearchNote.noImageIndex);
      } else {
        var found = 0;
        for (final m in ZxContentImages.search(snap!, image)) {
          for (final i in v.findBySha256(m.sha256)) {
            if (seen.contains(i)) continue;
            add(
                i,
                m.orientation == ZxPdqDihedral.original
                    ? ZxMatch.image
                    : m.orientation.index < 4
                        ? ZxMatch.imageTurned
                        : ZxMatch.imageMirrored,
                m.distance);
            found++;
          }
          if (found >= n) break;
        }
      }
    }
    final tlsh = q.tlsh;
    if (tlsh != null && n > 0) {
      final sim = ZxSimilarity(view,
          database: db == null ? null : ZxStoreMetaAccess(db.store));
      var similar = 0;
      for (final h in sim.similar(tlsh, n + seen.length,
          asOf: asOf, maxDistance: maxDistance)) {
        // an entry found by its hash is listed once, as that
        if (seen.contains(h.entry)) continue;
        add(h.entry, ZxMatch.similar, h.distance);
        if (++similar >= n) break;
      }
    }
  } finally {
    db?.close();
  }
  return ZxSearchResult(hits, notes);
}
