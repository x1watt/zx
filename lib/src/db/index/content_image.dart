// The pictures of a .zx archive, findable by how they look (docs/plan-find.md
// 5, level normal): the `image` extractor decodes JPEG, PNG, GIF and BMP
// files (their luminance, at most 512 px a side) and keeps their PDQ hash;
// a search compares a picture's hashes, in its 8 orientations, with every
// hash kept, so the same picture is found at another size, format,
// compression or brightness, turned by 90 degrees or mirrored.
//
// Levels good and best add the feature points of each picture
// (features.dart): 64 of the picture as PDQ reads it (512 px a side), or
// 256 of a sharper read (1024 px), so a picture is also found cropped,
// turned at any angle, in a frame, a screenshot or a collage, or with
// text on top. A search compares the points of the picture asked with
// those of every picture kept.
//
// Trees (in the database's transaction):
//   zx_img_hashes  key (first INT), value: the pictures of one batch, 65
//                  bytes each: sha256 (32), PDQ hash (32), quality (1)
//   zx_img_stats   key ('N') [pictures], ('next') [the next first]
//   zx_img_points_good, zx_img_points_best
//                  key (first INT), value: the pictures of one batch,
//                  each sha256 (32) then its points (ZxFeatures.encode)
//   zx_img_points_stats  key ('N', level), ('next', level)
// 65 bytes a picture (6.5 MB for 100,000) and no per-picture keys: a
// search reads them all, which takes milliseconds at that size and finds
// every hash within any distance, exactly.

import 'dart:math' as math;
import 'dart:typed_data';

import '../../image/features.dart';
import '../../image/image_luma.dart';
import '../../image/pdq.dart';
import '../keycodec.dart';
import '../record.dart';
import '../storage_api.dart';
import 'content_index.dart';

const String _hashTree = 'zx_img_hashes';
const String _statsTree = 'zx_img_stats';
const int _rec = 65;

/// One picture found by [ZxContentImages.search].
class ZxImageMatch {
  final Uint8List sha256;
  final int distance;
  final ZxPdqDihedral orientation;
  final int quality;
  const ZxImageMatch(
      this.sha256, this.distance, this.orientation, this.quality);
}

abstract final class ZxContentImages {
  static int _stat(ZxTree? t, String k) {
    final v = t?.get(encodeKey([k]));
    return v == null ? 0 : decodeRecord(v).first as int;
  }

  /// Pictures in the index.
  static int pictures(ZxSnapshot s) => _stat(s.tree(_statsTree), 'N');

  /// Writes [batch] (sha256, hash, quality) in [t].
  static void write(ZxWriteTxn t, List<(Uint8List, ZxPdqHash)> batch) {
    if (batch.isEmpty) return;
    final h = t.tree(_hashTree) ?? t.createTree(_hashTree);
    final st = t.tree(_statsTree) ?? t.createTree(_statsTree);
    final first = _stat(st, 'next');
    final v = Uint8List(batch.length * _rec);
    for (var i = 0; i < batch.length; i++) {
      final (sha, hash) = batch[i];
      v.setRange(i * _rec, i * _rec + 32, sha);
      v.setRange(i * _rec + 32, i * _rec + 64, hash.bytes);
      v[i * _rec + 64] = hash.quality;
    }
    h.put(encodeKey([first]), v);
    st.put(encodeKey(['next']), encodeRecord([first + batch.length]));
    st.put(encodeKey(['N']), encodeRecord([_stat(st, 'N') + batch.length]));
  }

  /// Deletes the whole index.
  static void clear(ZxWriteTxn t) {
    for (final n in [_hashTree, _statsTree]) {
      if (t.tree(n) != null) t.dropTree(n);
    }
  }

  /// The pictures within [maxDistance] of any of [query] (the hashes of
  /// one picture in its orientations, [orientations] naming each), best
  /// first; pictures under [minQuality] are not matched.
  static List<ZxImageMatch> search(ZxSnapshot s, List<ZxPdqHash> query,
      {List<ZxPdqDihedral> orientations = ZxPdqDihedral.values,
      int maxDistance = ZxPdq.matchDistance,
      int minQuality = ZxPdq.minQuality}) {
    final t = s.tree(_hashTree);
    if (t == null) return const [];
    final q = [for (final h in query) h.bytes];
    final best = <String, ZxImageMatch>{};
    final c = t.scan();
    try {
      while (c.moveNext()) {
        final v = c.value;
        for (var p = 0; p + _rec <= v.length; p += _rec) {
          if (v[p + 64] < minQuality) continue;
          for (var k = 0; k < q.length; k++) {
            final qb = q[k];
            var d = 0;
            for (var i = 0; i < 32 && d <= maxDistance; i++) {
              var x = qb[i] ^ v[p + 32 + i];
              x = x - ((x >> 1) & 0x55);
              x = (x & 0x33) + ((x >> 2) & 0x33);
              d += (x + (x >> 4)) & 0x0f;
            }
            if (d > maxDistance) continue;
            final sha = Uint8List.fromList(v.sublist(p, p + 32));
            final key = String.fromCharCodes(sha);
            final old = best[key];
            if (old == null || d < old.distance) {
              best[key] = ZxImageMatch(sha, d, orientations[k], v[p + 64]);
            }
          }
        }
      }
    } finally {
      c.close();
    }
    return best.values.toList()
      ..sort((a, b) => a.distance.compareTo(b.distance));
  }
}

/// The levels of feature points (docs/plan-find.md 5).
enum ZxImageLevel {
  /// 64 points of the picture at 512 px a side (PDQ's read of it, read
  /// again when that was under 256 px: a JPEG read from its DC terms).
  good(64, zxLumaMaxSide, 2048, ZxFeaturePoints.minInliers),

  /// 256 points of the picture at 1024 px a side, always fully decoded
  /// up to 8192 px.
  best(256, 1024, 8192, 10);

  /// Points kept, the largest side read, the side from which a JPEG is
  /// read from its DC terms, points that must agree.
  final int points, maxSide, dcFrom, minInliers;
  const ZxImageLevel(this.points, this.maxSide, this.dcFrom, this.minInliers);

  /// The luminance this level finds points in, of the picture [bytes];
  /// [decoded] is PDQ's read of it when there is one.
  ZxLumaImage? luma(Uint8List bytes, [ZxLumaImage? decoded]) {
    if (this == good &&
        decoded != null &&
        math.max(decoded.width, decoded.height) >= 256) {
      return decoded;
    }
    return zxDecodeLuma(bytes, maxSide: maxSide, dcFrom: dcFrom);
  }

  /// The extractor's id: image-good, image-best.
  String get id => 'image-$name';

  String get _tree => 'zx_img_points_$name';
}

/// One picture found by its points: [inliers] of them agree.
class ZxPointsMatch {
  final Uint8List sha256;
  final int inliers;
  const ZxPointsMatch(this.sha256, this.inliers);
}

abstract final class ZxContentPoints {
  static const String _stats = 'zx_img_points_stats';

  static int _stat(ZxTree? t, String k, ZxImageLevel l) {
    final v = t?.get(encodeKey([k, l.name]));
    return v == null ? 0 : decodeRecord(v).first as int;
  }

  /// Pictures with points of [level].
  static int pictures(ZxSnapshot s, ZxImageLevel level) =>
      _stat(s.tree(_stats), 'N', level);

  /// Writes [batch] (sha256, points) of [level] in [t].
  static void write(
      ZxWriteTxn t, ZxImageLevel level, List<(Uint8List, ZxFeatures)> batch) {
    if (batch.isEmpty) return;
    final tree = t.tree(level._tree) ?? t.createTree(level._tree);
    final st = t.tree(_stats) ?? t.createTree(_stats);
    var size = 0;
    for (final (_, f) in batch) {
      size += 32 + ZxFeatures.encodedSize(f.count);
    }
    final v = Uint8List(size);
    var o = 0;
    for (final (sha, f) in batch) {
      v.setRange(o, o + 32, sha);
      f.encode(v, o + 32);
      o += 32 + ZxFeatures.encodedSize(f.count);
    }
    final first = _stat(st, 'next', level);
    tree.put(encodeKey([first]), v);
    st.put(
        encodeKey(['next', level.name]), encodeRecord([first + batch.length]));
    st.put(encodeKey(['N', level.name]),
        encodeRecord([_stat(st, 'N', level) + batch.length]));
  }

  /// Deletes the points of [level].
  static void clear(ZxWriteTxn t, ZxImageLevel level) {
    if (t.tree(level._tree) != null) t.dropTree(level._tree);
    final st = t.tree(_stats);
    st?.delete(encodeKey(['N', level.name]));
    st?.delete(encodeKey(['next', level.name]));
  }

  /// The pictures whose points of [level] agree with [query] (the points
  /// of a picture found at that level), the most agreeing first.
  static List<ZxPointsMatch> search(
      ZxSnapshot s, ZxImageLevel level, ZxFeatures query) {
    final t = s.tree(level._tree);
    if (t == null) return const [];
    final out = <ZxPointsMatch>[];
    final c = t.scan();
    try {
      while (c.moveNext()) {
        final v = c.value;
        var o = 0;
        while (o + 38 <= v.length) {
          final n = v[o + 36] | v[o + 37] << 8;
          final f = ZxFeatures.decode(v, o + 32);
          final k = ZxFeaturePoints.inliers(query, f);
          if (k >= level.minInliers) {
            out.add(ZxPointsMatch(Uint8List.fromList(v.sublist(o, o + 32)), k));
          }
          o += 32 + ZxFeatures.encodedSize(n);
        }
      }
    } finally {
      c.close();
    }
    return out..sort((a, b) => b.inliers.compareTo(a.inliers));
  }
}

/// The last picture decoded, so the extractors of one file decode it once.
(Uint8List, ZxLumaImage?)? _lastDecoded;

/// The luminance of the picture [bytes] (content [sha256]) as PDQ reads
/// it, decoded once for all the extractors that want it.
ZxLumaImage? _decodeOnce(Uint8List sha256, Uint8List bytes) {
  final l = _lastDecoded;
  if (l != null && _same(l.$1, sha256)) return l.$2;
  final img = zxDecodeLuma(bytes);
  _lastDecoded = (sha256, img);
  return img;
}

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Extensions of the pictures the image index reads.
const Set<String> zxImageExtensions = {
  'jpg',
  'jpeg',
  'jpe',
  'jfif',
  'png',
  'gif',
  'bmp',
  'dib',
};

/// The PDQ hash of every JPEG, PNG, GIF and BMP picture (level normal).
class ZxImageExtractor extends ZxExtractor {
  /// Pictures larger than this are not read.
  static const int maxBytes = 64 << 20;

  Uint8List? _sha;
  final BytesBuilder _buf = BytesBuilder(copy: true);
  bool _not = false;
  final List<(Uint8List, ZxPdqHash)> _batch = [];

  @override
  String get id => 'image';
  @override
  int get version => 1;

  @override
  bool wants(String path, int size) {
    if (size < 16 || size > maxBytes) return false;
    final slash = path.lastIndexOf('/'), dot = path.lastIndexOf('.');
    return dot > slash &&
        zxImageExtensions.contains(path.substring(dot + 1).toLowerCase());
  }

  @override
  void begin(Uint8List sha256, String path, int size) {
    _sha = sha256;
    _buf.clear();
    _not = false;
  }

  @override
  bool add(Uint8List data, int start, int end) {
    if (_not) return false;
    if (_buf.isEmpty && !zxIsPicture(Uint8List.sublistView(data, start, end))) {
      _not = true; // named like a picture, but is none
      return false;
    }
    _buf.add(Uint8List.sublistView(data, start, end));
    return true;
  }

  /// The hashes of the picture [bytes] in [orientations], or null when it
  /// is not a picture zx reads.
  static List<ZxPdqHash>? hashesOf(Uint8List bytes,
      [List<ZxPdqDihedral> orientations = ZxPdqDihedral.values]) {
    final img = zxDecodeLuma(bytes);
    if (img == null) return null;
    return ZxPdq.hashes(img.data, img.height, img.width, orientations);
  }

  @override
  void finish(ZxIndexSink sink) {
    if (_not) return;
    final img = _decodeOnce(_sha!, _buf.takeBytes());
    if (img == null) return;
    final h = ZxPdq.hashes(
        img.data, img.height, img.width, const [ZxPdqDihedral.original]);
    if (h != null) _batch.add((_sha!, h.first));
  }

  @override
  void flush(ZxIndexSink sink) {
    ZxContentImages.write(sink.txn, _batch);
    _batch.clear();
  }

  @override
  void reset(ZxWriteTxn t) => ZxContentImages.clear(t);
}

/// The feature points of every picture the image index reads, at [level]
/// (image levels good and best).
class ZxImagePointsExtractor extends ZxImageExtractor {
  final ZxImageLevel level;
  final List<(Uint8List, ZxFeatures)> _points = [];
  ZxImagePointsExtractor(this.level);

  @override
  String get id => level.id;
  @override
  int get version => 1;

  /// The points of the picture [bytes] at [level], or null when it is
  /// not a picture zx reads.
  static ZxFeatures? pointsOf(Uint8List bytes, ZxImageLevel level) {
    final img = level.luma(bytes, zxDecodeLuma(bytes));
    return img == null ? null : ZxFeaturePoints.detect(img, level.points);
  }

  @override
  void finish(ZxIndexSink sink) {
    if (_not) return;
    final bytes = _buf.takeBytes();
    final pdq = _decodeOnce(_sha!, bytes);
    if (pdq == null) return; // not a picture zx reads
    final img = level.luma(bytes, pdq);
    if (img != null) {
      _points.add((_sha!, ZxFeaturePoints.detect(img, level.points)));
    }
  }

  @override
  void flush(ZxIndexSink sink) {
    ZxContentPoints.write(sink.txn, level, _points);
    _points.clear();
  }

  @override
  void reset(ZxWriteTxn t) => ZxContentPoints.clear(t, level);
}
