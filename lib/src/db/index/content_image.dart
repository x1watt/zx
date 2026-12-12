// The pictures of a .zx archive, findable by how they look (docs/plan-find.md
// 5, level normal): the `image` extractor decodes JPEG, PNG, GIF and BMP
// files (their luminance, at most 512 px a side) and keeps their PDQ hash;
// a search compares a picture's hashes, in its 8 orientations, with every
// hash kept, so the same picture is found at another size, format,
// compression or brightness, turned by 90 degrees or mirrored.
//
// Trees (in the database's transaction):
//   zx_img_hashes  key (first INT), value: the pictures of one batch, 65
//                  bytes each: sha256 (32), PDQ hash (32), quality (1)
//   zx_img_stats   key ('N') [pictures], ('next') [the next first]
// 65 bytes a picture (6.5 MB for 100,000) and no per-picture keys: a
// search reads them all, which takes milliseconds at that size and finds
// every hash within any distance, exactly.

import 'dart:typed_data';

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
    final h = hashesOf(_buf.takeBytes(), const [ZxPdqDihedral.original]);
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
