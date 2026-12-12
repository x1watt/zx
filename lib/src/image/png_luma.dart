// The luminance of a PNG, in pure Dart (docs/plan-find.md 5): every
// colour type and bit depth, Adam7 interlacing; inflated a row at a time
// into ZxLumaReducer, so a large picture never sits in memory. Alpha is
// ignored, as the PDQ reference does. A large interlaced picture is read
// from its first pass only (an 8 times smaller picture).

import 'dart:typed_data';

import '../codec/deflate/zlib.dart';
import '../io/streams.dart';
import 'luma.dart';
import 'pdq.dart';

/// Interlaced pictures with more pixels than this read their first pass.
const int _fullInterlacedPixels = 4 << 20;

bool zxIsPng(Uint8List b) =>
    b.length > 8 &&
    b[0] == 0x89 &&
    b[1] == 0x50 &&
    b[2] == 0x4e &&
    b[3] == 0x47 &&
    b[4] == 0x0d &&
    b[5] == 0x0a;

class _PngError implements Exception {}

ZxLumaImage? zxDecodePngLuma(Uint8List b, {int maxSide = zxLumaMaxSide}) {
  try {
    return _decode(b, maxSide);
  } on _PngError {
    return null;
  } on RangeError {
    return null;
  } on FormatException {
    return null;
  } on StateError {
    return null;
  }
}

int _u32(Uint8List b, int p) =>
    b[p] << 24 | b[p + 1] << 16 | b[p + 2] << 8 | b[p + 3];

ZxLumaImage? _decode(Uint8List b, int maxSide) {
  if (!zxIsPng(b)) return null;
  var p = 8;
  var w = 0, h = 0, depth = 0, type = 0, interlace = 0;
  Float64List? palette; // luma of each entry
  final idat = BytesBuilder(copy: false);
  while (p + 8 <= b.length) {
    final len = _u32(b, p);
    final t = String.fromCharCodes(b, p + 4, p + 8);
    final d = p + 8;
    if (d + len > b.length) break; // cut: use what came
    switch (t) {
      case 'IHDR':
        w = _u32(b, d);
        h = _u32(b, d + 4);
        depth = b[d + 8];
        type = b[d + 9];
        interlace = b[d + 12];
      case 'PLTE':
        palette = Float64List(256);
        for (var i = 0; i < len ~/ 3 && i < 256; i++) {
          palette[i] =
              ZxPdq.luma(b[d + 3 * i], b[d + 3 * i + 1], b[d + 3 * i + 2]);
        }
      case 'IDAT':
        idat.add(Uint8List.sublistView(b, d, d + len));
      case 'IEND':
        p = b.length;
        continue;
    }
    p = d + len + 4;
  }
  if (w <= 0 || h <= 0 || w > 1 << 24 || h > 1 << 24) return null;
  final channels = switch (type) {
    0 => 1,
    2 => 3,
    3 => 1,
    4 => 2,
    6 => 4,
    _ => throw _PngError(),
  };
  if (type == 3 && palette == null) return null;
  if (![1, 2, 4, 8, 16].contains(depth)) return null;
  final bitsPerPixel = channels * depth;
  final bpp = bitsPerPixel < 8 ? 1 : bitsPerPixel ~/ 8;
  final z = zlibDecoderStream(MemoryInStream(idat.takeBytes()));

  void readFully(Uint8List buf, int n) {
    var got = 0;
    while (got < n) {
      final r = z.read(buf, got, n - got);
      if (r <= 0) throw _PngError();
      got += r;
    }
  }

  // one row of [pw] pixels, unfiltered in [cur] (prev: the row above)
  void unfilter(Uint8List cur, Uint8List prev, int filter, int n) {
    switch (filter) {
      case 0:
        break;
      case 1:
        for (var i = bpp; i < n; i++) {
          cur[i] = (cur[i] + cur[i - bpp]) & 0xff;
        }
      case 2:
        for (var i = 0; i < n; i++) {
          cur[i] = (cur[i] + prev[i]) & 0xff;
        }
      case 3:
        for (var i = 0; i < n; i++) {
          final left = i >= bpp ? cur[i - bpp] : 0;
          cur[i] = (cur[i] + ((left + prev[i]) >> 1)) & 0xff;
        }
      case 4:
        for (var i = 0; i < n; i++) {
          final a = i >= bpp ? cur[i - bpp] : 0;
          final c = i >= bpp ? prev[i - bpp] : 0;
          final bb = prev[i];
          final pa = (bb - c).abs(),
              pb = (a - c).abs(),
              pc = (a + bb - 2 * c).abs();
          final pr = pa <= pb && pa <= pc ? a : (pb <= pc ? bb : c);
          cur[i] = (cur[i] + pr) & 0xff;
        }
      default:
        throw _PngError();
    }
  }

  final maxv = (1 << depth) - 1;
  // the luma of pixel [x] of an unfiltered row
  double pixel(Uint8List row, int x) {
    int sample(int i) {
      // sample number i of the row
      if (depth == 8) return row[i];
      if (depth == 16) return row[2 * i];
      final bit = i * depth;
      return (row[bit >> 3] >> (8 - depth - (bit & 7))) & maxv;
    }

    final s0 = x * channels;
    switch (type) {
      case 3:
        return palette![sample(s0)];
      case 0 || 4:
        final v = sample(s0);
        return depth >= 8 ? v.toDouble() : v * 255 / maxv;
      default:
        return ZxPdq.luma(sample(s0), sample(s0 + 1), sample(s0 + 2));
    }
  }

  if (interlace == 0) {
    final n = (w * bitsPerPixel + 7) >> 3;
    var cur = Uint8List(n + 1), prev = Uint8List(n + 1);
    final r = ZxLumaReducer(w, h, maxSide: maxSide);
    final row = Float64List(w);
    for (var y = 0; y < h; y++) {
      readFully(cur, n + 1);
      final line = Uint8List.sublistView(cur, 1);
      unfilter(line, Uint8List.sublistView(prev, 1), cur[0], n);
      for (var x = 0; x < w; x++) {
        row[x] = pixel(line, x);
      }
      r.addRow(row);
      final t = prev;
      prev = cur;
      cur = t;
    }
    return r.finish();
  }
  // Adam7
  const xs = [0, 4, 0, 2, 0, 1, 0], ys = [0, 0, 4, 0, 2, 0, 1];
  const dx = [8, 8, 4, 4, 2, 2, 1], dy = [8, 8, 8, 4, 4, 2, 2];
  final firstOnly = w * h > _fullInterlacedPixels;
  final full = firstOnly ? null : Float32List(w * h);
  final pw0 = (w + 7) >> 3, ph0 = (h + 7) >> 3;
  final first = Float32List(pw0 * ph0);
  for (var pass = 0; pass < (firstOnly ? 1 : 7); pass++) {
    final pw = (w - xs[pass] + dx[pass] - 1) ~/ dx[pass];
    final ph = (h - ys[pass] + dy[pass] - 1) ~/ dy[pass];
    if (pw <= 0 || ph <= 0) continue;
    final n = (pw * bitsPerPixel + 7) >> 3;
    var cur = Uint8List(n + 1), prev = Uint8List(n + 1);
    for (var y = 0; y < ph; y++) {
      readFully(cur, n + 1);
      final line = Uint8List.sublistView(cur, 1);
      unfilter(line, Uint8List.sublistView(prev, 1), cur[0], n);
      for (var x = 0; x < pw; x++) {
        final v = pixel(line, x);
        if (pass == 0) first[y * pw0 + x] = v;
        if (full != null) {
          full[(ys[pass] + y * dy[pass]) * w + xs[pass] + x * dx[pass]] = v;
        }
      }
      final t = prev;
      prev = cur;
      cur = t;
    }
  }
  final src = full ?? first;
  final sw = full != null ? w : pw0, sh = full != null ? h : ph0;
  final r = ZxLumaReducer(sw, sh, maxSide: maxSide);
  for (var y = 0; y < sh; y++) {
    r.addRow(src, y * sw);
  }
  return r.finish();
}
