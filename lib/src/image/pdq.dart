// PDQ, Meta's perceptual image hash (docs/plan-find.md 5), ported from the
// reference C++ (github.com/facebook/ThreatExchange, pdq/cpp; BSD License,
// Copyright (c) Meta Platforms, Inc. and affiliates; notice in LICENSE): the
// same picture at another size, format or compression gives a hash a few
// bits away; different pictures differ in about half of the 256 bits.
//
// Luminance image -> two passes of a Jarosz box filter -> 64x64 by
// decimation -> the 16x16 lowest frequencies of its DCT (without the DC
// term) -> one bit per frequency: above the median or not. A quality of
// 0 to 100 says how much the picture has to hash: flat pictures score
// low and are not matched (below [ZxPdq.minQuality]).
//
// Every step rounds to 32-bit floats as the reference does, so a hash is
// bit for bit the reference's (on x86-64; test/pdq_test.dart compares).
// The hash's 32 bytes are its hex text: words 15 to 0 of the reference's
// Hash256, row i of the 16x16 bits being word i.

import 'dart:math' as math;
import 'dart:typed_data';

final Float32List _r = Float32List(1);

/// [x] rounded to a 32-bit float.
double _f(double x) {
  _r[0] = x;
  return _r[0];
}

/// The DCT matrix, 16 rows (frequencies 1 to 16) of 64.
final Float32List _dct = () {
  final m = Float32List(16 * 64);
  final scale = _f(math.sqrt(2.0 / 64));
  for (var i = 0; i < 16; i++) {
    for (var j = 0; j < 64; j++) {
      m[i * 64 + j] =
          scale * math.cos((math.pi / 2.0 / 64) * (i + 1) * (2 * j + 1));
    }
  }
  return m;
}();

/// A PDQ hash: 32 bytes, and the quality of the picture it came from.
class ZxPdqHash {
  final Uint8List bytes;
  final int quality;
  const ZxPdqHash(this.bytes, this.quality);

  String get hex =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  /// Bits that differ from [o] (0 to 256).
  int distance(ZxPdqHash o) => ZxPdq.distance(bytes, o.bytes);

  @override
  String toString() => '$hex q$quality';
}

/// The eight orientations of a picture, in the reference's order.
enum ZxPdqDihedral {
  original,
  rotate90,
  rotate180,
  rotate270,
  flipX,
  flipY,
  flipPlus1,
  flipMinus1
}

abstract final class ZxPdq {
  /// Below this quality a hash says little (a flat or tiny picture): not
  /// indexed, not matched.
  static const int minQuality = 50;

  /// Two pictures are the same when their hashes are at most this far
  /// apart (Meta's suggested threshold).
  static const int matchDistance = 31;

  /// Bits that differ between two hashes of equal length.
  static int distance(Uint8List a, Uint8List b) {
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      var x = a[i] ^ b[i];
      x = x - ((x >> 1) & 0x55);
      x = (x & 0x33) + ((x >> 2) & 0x33);
      d += (x + (x >> 4)) & 0x0f;
    }
    return d;
  }

  /// The luminance of 8-bit R, G, B as the reference computes it.
  static double luma(int r, int g, int b) =>
      _f(_f(_f(0.29899999499320984 * r) + _f(0.5870000123977661 * g)) +
          _f(0.11400000005960464 * b));

  /// The hash of a [rows] x [cols] luminance image (row-major, 0 to 255);
  /// [luma] is used as a work buffer. Null when a side is under 5 pixels.
  static ZxPdqHash? hash(Float32List luma, int rows, int cols) =>
      hashes(luma, rows, cols, const [ZxPdqDihedral.original])?.first;

  /// The hashes of the picture in the orientations [which] (all eight by
  /// default), from one DCT.
  static List<ZxPdqHash>? hashes(Float32List luma, int rows, int cols,
      [List<ZxPdqDihedral> which = ZxPdqDihedral.values]) {
    if (rows < 5 || cols < 5) return null;
    final a = Float32List(64 * 64);
    if (rows == 64 && cols == 64) {
      a.setAll(0, luma);
    } else {
      final tmp = Float32List(rows * cols);
      final wr = _window(cols), wc = _window(rows);
      for (var p = 0; p < 2; p++) {
        for (var i = 0; i < rows; i++) {
          _box(luma, tmp, i * cols, cols, 1, wr);
        }
        for (var j = 0; j < cols; j++) {
          _box(tmp, luma, j, rows, cols, wc);
        }
      }
      for (var i = 0; i < 64; i++) {
        final ini = ((i + 0.5) * rows / 64).toInt();
        for (var j = 0; j < 64; j++) {
          final inj = ((j + 0.5) * cols / 64).toInt();
          a[i * 64 + j] = luma[ini * cols + inj];
        }
      }
    }
    final q = _quality(a);
    final b = _dct16(a);
    final aux = Float32List(256);
    return [
      for (final d in which) ZxPdqHash(_bits(_orient(b, d, aux)), q),
    ];
  }

  static int _window(int dim) => (dim + 2 * 64 - 1) ~/ (2 * 64);

  // one box filter along a vector of [n] values [stride] apart
  static void _box(
      Float32List inv, Float32List out, int start, int n, int stride, int w) {
    final half = (w + 2) ~/ 2;
    final p1 = half - 1, p2 = w - half + 1, p3 = n - w, p4 = half - 1;
    var li = start, ri = start, oi = start;
    var sum = 0.0;
    var cur = 0;
    for (var i = 0; i < p1; i++) {
      sum = _f(sum + inv[ri]);
      cur++;
      ri += stride;
    }
    for (var i = 0; i < p2; i++) {
      sum = _f(sum + inv[ri]);
      cur++;
      out[oi] = sum / cur;
      ri += stride;
      oi += stride;
    }
    for (var i = 0; i < p3; i++) {
      sum = _f(sum + inv[ri]);
      sum = _f(sum - inv[li]);
      out[oi] = sum / cur;
      li += stride;
      ri += stride;
      oi += stride;
    }
    for (var i = 0; i < p4; i++) {
      sum = _f(sum - inv[li]);
      cur--;
      out[oi] = sum / cur;
      li += stride;
      oi += stride;
    }
  }

  static int _quality(Float32List a) {
    var sum = 0;
    int d(double u, double v) => (_f(_f(_f(u - v) * 100) / 255)).truncate();
    for (var i = 0; i < 63; i++) {
      for (var j = 0; j < 64; j++) {
        sum += d(a[i * 64 + j], a[(i + 1) * 64 + j]).abs();
      }
    }
    for (var i = 0; i < 64; i++) {
      for (var j = 0; j < 63; j++) {
        sum += d(a[i * 64 + j], a[i * 64 + j + 1]).abs();
      }
    }
    final q = sum ~/ 90;
    return q > 100 ? 100 : q;
  }

  // B = D A D^T, frequencies 1 to 16
  static Float32List _dct16(Float32List a) {
    final t = Float32List(16 * 64);
    for (var i = 0; i < 16; i++) {
      for (var j = 0; j < 64; j++) {
        var s = 0.0;
        for (var k = 0; k < 64; k++) {
          s = _f(s + _f(_dct[i * 64 + k] * a[k * 64 + j]));
        }
        t[i * 64 + j] = s;
      }
    }
    final b = Float32List(256);
    for (var i = 0; i < 16; i++) {
      for (var j = 0; j < 16; j++) {
        var s = 0.0;
        for (var k = 0; k < 64; k++) {
          s = _f(s + _f(t[i * 64 + k] * _dct[j * 64 + k]));
        }
        b[i * 16 + j] = s;
      }
    }
    return b;
  }

  // the DCT of the picture turned or mirrored, from the original's
  static Float32List _orient(Float32List a, ZxPdqDihedral d, Float32List b) {
    for (var i = 0; i < 16; i++) {
      for (var j = 0; j < 16; j++) {
        final v = a[i * 16 + j];
        switch (d) {
          case ZxPdqDihedral.original:
            b[i * 16 + j] = v;
          case ZxPdqDihedral.rotate90:
            b[j * 16 + i] = j & 1 == 1 ? v : -v;
          case ZxPdqDihedral.rotate180:
            b[i * 16 + j] = (i + j) & 1 == 1 ? -v : v;
          case ZxPdqDihedral.rotate270:
            b[j * 16 + i] = i & 1 == 1 ? v : -v;
          case ZxPdqDihedral.flipX:
            b[i * 16 + j] = i & 1 == 1 ? v : -v;
          case ZxPdqDihedral.flipY:
            b[i * 16 + j] = j & 1 == 1 ? v : -v;
          case ZxPdqDihedral.flipPlus1:
            b[j * 16 + i] = v;
          case ZxPdqDihedral.flipMinus1:
            b[j * 16 + i] = (i + j) & 1 == 1 ? -v : v;
        }
      }
    }
    return b;
  }

  // Torben's median, as the reference
  static double _median(Float32List m) {
    final n = m.length;
    var min = m[0], max = m[0];
    for (var i = 1; i < n; i++) {
      if (m[i] < min) min = m[i];
      if (m[i] > max) max = m[i];
    }
    int less, greater, equal;
    double guess, maxlt, mingt;
    while (true) {
      guess = _f((min + max) / 2);
      less = greater = equal = 0;
      maxlt = min;
      mingt = max;
      for (var i = 0; i < n; i++) {
        final v = m[i];
        if (v < guess) {
          less++;
          if (v > maxlt) maxlt = v;
        } else if (v > guess) {
          greater++;
          if (v < mingt) mingt = v;
        } else {
          equal++;
        }
      }
      if (less <= (n + 1) ~/ 2 && greater <= (n + 1) ~/ 2) break;
      if (less > greater) {
        max = maxlt;
      } else {
        min = mingt;
      }
    }
    if (less >= (n + 1) ~/ 2) return maxlt;
    if (less + equal >= (n + 1) ~/ 2) return guess;
    return mingt;
  }

  static Uint8List _bits(Float32List b) {
    final med = _median(b);
    final out = Uint8List(32);
    for (var i = 0; i < 16; i++) {
      var w = 0;
      for (var j = 0; j < 16; j++) {
        if (b[i * 16 + j] > med) w |= 1 << j;
      }
      // word i is bytes 30 - 2i (high) and 31 - 2i (low)
      out[30 - 2 * i] = w >> 8;
      out[31 - 2 * i] = w & 0xff;
    }
    return out;
  }
}
