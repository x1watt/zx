// Feature points of a picture, to find it cropped, turned at any angle,
// inside a frame or a collage, or with text on top (docs/plan-find.md 5,
// image levels good and best). In the manner of ORB (Rublee et al. 2011):
// FAST-9 corners on a pyramid of the luminance, ranked by their Harris
// response, oriented by their intensity centroid, each described by 256
// comparisons of smoothed pixels in its patch, turned with it. The
// comparison pattern is zx's own (a fixed seeded draw), not OpenCV's.
//
// Two pictures match when enough of their points pair up (each the other's
// nearest descriptor, clearly nearer than the next) and agree on one
// similarity transform (scale, rotation, shift), found by RANSAC: a crop,
// a frame or a collage changes which points there are, not where the
// common ones sit relative to each other.

import 'dart:math' as math;
import 'dart:typed_data';

import 'luma.dart';

/// The feature points of one picture: [count] descriptors of 256 bits
/// (8 words each in [desc]) and their places ([xy], in eighths of a pixel
/// of the [width] x [height] picture they were found in).
class ZxFeatures {
  final int width, height;
  final Uint32List desc;
  final Uint16List xy;
  ZxFeatures(this.width, this.height, this.desc, this.xy);

  int get count => xy.length >> 1;

  /// The bytes [encode] writes for [count] points.
  static int encodedSize(int count) => 6 + count * 36;

  /// Writes the points at [o] of [b]: width, height, count (16 bits
  /// each, little endian), the descriptors, then the places.
  void encode(Uint8List b, int o) {
    final v = ByteData.sublistView(b);
    v.setUint16(o, width, Endian.little);
    v.setUint16(o + 2, height, Endian.little);
    v.setUint16(o + 4, count, Endian.little);
    var p = o + 6;
    for (var i = 0; i < desc.length; i++, p += 4) {
      v.setUint32(p, desc[i], Endian.little);
    }
    for (var i = 0; i < xy.length; i++, p += 2) {
      v.setUint16(p, xy[i], Endian.little);
    }
  }

  /// The points [encode] wrote at [o] of [b].
  static ZxFeatures decode(Uint8List b, int o) {
    final v = ByteData.sublistView(b);
    final w = v.getUint16(o, Endian.little),
        h = v.getUint16(o + 2, Endian.little);
    final n = v.getUint16(o + 4, Endian.little);
    final desc = Uint32List(n * 8), xy = Uint16List(n * 2);
    var p = o + 6;
    for (var i = 0; i < desc.length; i++, p += 4) {
      desc[i] = v.getUint32(p, Endian.little);
    }
    for (var i = 0; i < xy.length; i++, p += 2) {
      xy[i] = v.getUint16(p, Endian.little);
    }
    return ZxFeatures(w, h, desc, xy);
  }
}

class _Level {
  final int w, h;
  final Float32List d;
  _Level(this.w, this.h, this.d);
}

abstract final class ZxFeaturePoints {
  /// Two pictures are the same when at least this many points agree.
  static const int minInliers = 8;

  /// Descriptors further apart than this (of 256 bits) never pair.
  static const int maxPairDistance = 64;

  static const int _fast = 20; // FAST threshold, in luminance steps
  static const int _border = 20; // turned pattern (18.4) plus one
  static const int _angles = 30;

  /// Pairs of points (x1, y1, x2, y2) in a 31 x 31 patch, Gaussian around
  /// its centre (sigma 31 / 5, as BRIEF's G II), drawn once from a fixed
  /// seed.
  static final Int8List _pattern = () {
    var seed = 0x5a58; // "ZX"
    double rnd() {
      seed = (seed * 1103515245 + 12345) & 0x7fffffff;
      return seed / 0x7fffffff;
    }

    double gauss() {
      final u = math.max(rnd(), 1e-9), v = rnd();
      return math.sqrt(-2 * math.log(u)) * math.cos(2 * math.pi * v);
    }

    final p = Int8List(256 * 4);
    for (var i = 0; i < p.length; i++) {
      p[i] = (gauss() * 31 / 5).round().clamp(-13, 13);
    }
    return p;
  }();

  /// Up to about [n] feature points of [img], the strongest of each level
  /// of its pyramid in proportion to the level's area.
  static ZxFeatures detect(ZxLumaImage img, int n) {
    final base = _Level(img.width, img.height, img.data);
    final levels = <_Level>[base];
    while (levels.length < 6) {
      final l = levels.last;
      if (math.min(l.w, l.h) / 1.41 < 80) break;
      levels.add(_shrink(l, 1 / 1.41));
    }
    var total = 0.0;
    for (final l in levels) {
      total += l.w * l.h;
    }
    final desc = <int>[], xy = <int>[];
    for (final l in levels) {
      final quota = (n * l.w * l.h / total).ceil();
      _level(l, quota, img.width / l.w, desc, xy);
    }
    return ZxFeatures(img.width, img.height, Uint32List.fromList(desc),
        Uint16List.fromList(xy));
  }

  static void _level(
      _Level l, int quota, double scale, List<int> desc, List<int> xy) {
    final w = l.w, h = l.h, d = l.d;
    const b = _border;
    if (w <= 2 * b || h <= 2 * b || quota <= 0) return;
    final circle = Int32List(16);
    const cx = [0, 1, 2, 3, 3, 3, 2, 1, 0, -1, -2, -3, -3, -3, -2, -1];
    const cy = [-3, -3, -2, -1, 0, 1, 2, 3, 3, 3, 2, 1, 0, -1, -2, -3];
    for (var k = 0; k < 16; k++) {
      circle[k] = cy[k] * w + cx[k];
    }
    final score = Float32List(w * h);
    for (var y = b; y < h - b; y++) {
      for (var x = b; x < w - b; x++) {
        final i = y * w + x;
        final p = d[i], hi = p + _fast, lo = p - _fast;
        // an arc of 9 of the 16 covers 2 of the 4 compass points
        var up = 0, down = 0;
        for (var k = 0; k < 16; k += 4) {
          final v = d[i + circle[k]];
          if (v > hi) {
            up++;
          } else if (v < lo) {
            down++;
          }
        }
        if (up < 2 && down < 2) continue;
        var run = 0, best = 0, runD = 0, bestD = 0;
        for (var k = 0; k < 25; k++) {
          final v = d[i + circle[k & 15]];
          if (v > hi) {
            if (++run > best) best = run;
          } else {
            run = 0;
          }
          if (v < lo) {
            if (++runD > bestD) bestD = runD;
          } else {
            runD = 0;
          }
        }
        if (best < 9 && bestD < 9) continue;
        // Harris response over 7 x 7
        var a = 0.0, bb = 0.0, c = 0.0;
        for (var dy = -3; dy <= 3; dy++) {
          final r = i + dy * w;
          for (var dx = -3; dx <= 3; dx++) {
            final ix = d[r + dx + 1] - d[r + dx - 1];
            final iy = d[r + dx + w] - d[r + dx - w];
            a += ix * ix;
            bb += iy * iy;
            c += ix * iy;
          }
        }
        final s = a * bb - c * c - 0.04 * (a + bb) * (a + bb);
        if (s > 0) score[i] = s;
      }
    }
    // local maxima, strongest first
    final cand = <int>[];
    for (var y = b; y < h - b; y++) {
      for (var x = b; x < w - b; x++) {
        final i = y * w + x, s = score[i];
        if (s <= 0) continue;
        if (score[i - 1] >= s ||
            score[i + 1] >= s ||
            score[i - w - 1] >= s ||
            score[i - w] >= s ||
            score[i - w + 1] >= s ||
            score[i + w - 1] >= s ||
            score[i + w] >= s ||
            score[i + w + 1] >= s) {
          continue;
        }
        cand.add(i);
      }
    }
    cand.sort((p, q) => score[q].compareTo(score[p]));
    if (cand.length > quota) cand.length = quota;
    if (cand.isEmpty) return;

    final sm = _blur(l);
    // the pattern turned by each of _angles steps, as offsets in this level
    final offs = Int32List(_angles * 512);
    for (var a = 0; a < _angles; a++) {
      final t = a * 2 * math.pi / _angles;
      final cs = math.cos(t), sn = math.sin(t);
      for (var k = 0; k < 512; k++) {
        final px = _pattern[2 * k], py = _pattern[2 * k + 1];
        final rx = (px * cs - py * sn).round(),
            ry = (px * sn + py * cs).round();
        offs[a * 512 + k] = ry * w + rx;
      }
    }
    for (final i in cand) {
      // orientation: the intensity centroid of the disc of radius 15
      var m01 = 0.0, m10 = 0.0;
      for (var dy = -15; dy <= 15; dy++) {
        final r = i + dy * w;
        final dxMax = math.sqrt(225 - dy * dy).floor();
        for (var dx = -dxMax; dx <= dxMax; dx++) {
          final v = d[r + dx];
          m10 += dx * v;
          m01 += dy * v;
        }
      }
      var t = math.atan2(m01, m10);
      if (t < 0) t += 2 * math.pi;
      final a = (t * _angles / (2 * math.pi)).round() % _angles;
      final o = a * 512;
      for (var word = 0; word < 8; word++) {
        var bits = 0;
        for (var j = 0; j < 32; j++) {
          final k = (word * 32 + j) * 2;
          if (sm[i + offs[o + k]] < sm[i + offs[o + k + 1]]) bits |= 1 << j;
        }
        desc.add(bits);
      }
      final x = i % w, y = i ~/ w;
      xy.add(math.min(65535, (x * scale * 8).round()));
      xy.add(math.min(65535, (y * scale * 8).round()));
    }
  }

  static _Level _shrink(_Level s, double f) {
    final w = (s.w * f).round(), h = (s.h * f).round();
    final o = Float32List(w * h);
    for (var y = 0; y < h; y++) {
      final sy = (y + 0.5) / f - 0.5;
      final y0 = sy.floor().clamp(0, s.h - 1);
      final y1 = (y0 + 1).clamp(0, s.h - 1);
      final fy = sy - sy.floor();
      for (var x = 0; x < w; x++) {
        final sx = (x + 0.5) / f - 0.5;
        final x0 = sx.floor().clamp(0, s.w - 1);
        final x1 = (x0 + 1).clamp(0, s.w - 1);
        final fx = sx - sx.floor();
        o[y * w + x] =
            (s.d[y0 * s.w + x0] * (1 - fx) + s.d[y0 * s.w + x1] * fx) *
                    (1 - fy) +
                (s.d[y1 * s.w + x0] * (1 - fx) + s.d[y1 * s.w + x1] * fx) * fy;
      }
    }
    return _Level(w, h, o);
  }

  /// A 5 x 5 box blur (running sums, edges repeated).
  static Float32List _blur(_Level l) {
    final w = l.w, h = l.h, d = l.d;
    final t = Float32List(w * h), o = Float32List(w * h);
    for (var y = 0; y < h; y++) {
      final r = y * w;
      var s = 0.0;
      for (var k = -2; k <= 2; k++) {
        s += d[r + k.clamp(0, w - 1)];
      }
      for (var x = 0; x < w; x++) {
        t[r + x] = s / 5;
        s += d[r + (x + 3).clamp(0, w - 1)] - d[r + (x - 2).clamp(0, w - 1)];
      }
    }
    for (var x = 0; x < w; x++) {
      var s = 0.0;
      for (var k = -2; k <= 2; k++) {
        s += t[k.clamp(0, h - 1) * w + x];
      }
      for (var y = 0; y < h; y++) {
        o[y * w + x] = s / 5;
        s += t[(y + 3).clamp(0, h - 1) * w + x] -
            t[(y - 2).clamp(0, h - 1) * w + x];
      }
    }
    return o;
  }

  static int _pop(int x) {
    x = x - ((x >> 1) & 0x55555555);
    x = (x & 0x33333333) + ((x >> 2) & 0x33333333);
    return (((x + (x >> 4)) & 0x0F0F0F0F) * 0x01010101 & 0xffffffff) >> 24;
  }

  /// How many points of [q] and [s] agree on one similarity transform
  /// (0 when too few pair up at all); a match at [minInliers] or more.
  static int inliers(ZxFeatures q, ZxFeatures s) {
    final nq = q.count, ns = s.count;
    if (nq < 2 || ns < 2) return 0;
    final qd = q.desc, sd = s.desc;
    final bestQ = Int32List(ns)..fillRange(0, ns, -1);
    final bestQd = Int32List(ns)..fillRange(0, ns, 1 << 20);
    final pairS = Int32List(nq)..fillRange(0, nq, -1);
    for (var i = 0; i < nq; i++) {
      final qo = i * 8;
      final q0 = qd[qo];
      var b1 = 1 << 20, b2 = 1 << 20, bi = -1;
      for (var j = 0; j < ns; j++) {
        final so = j * 8;
        // the first word alone already rules out most
        var dist = _pop(q0 ^ sd[so]);
        if (dist > 12) continue;
        for (var k = 1; k < 8; k++) {
          dist += _pop(qd[qo + k] ^ sd[so + k]);
        }
        if (dist < bestQd[j]) {
          bestQd[j] = dist;
          bestQ[j] = i;
        }
        if (dist < b1) {
          b2 = b1;
          b1 = dist;
          bi = j;
        } else if (dist < b2) {
          b2 = dist;
        }
      }
      if (bi >= 0 && b1 <= maxPairDistance && b1 * 5 < b2 * 4) pairS[i] = bi;
    }
    // mutual pairs only
    final px = <double>[], py = <double>[], sx = <double>[], sy = <double>[];
    for (var i = 0; i < nq; i++) {
      final j = pairS[i];
      if (j < 0 || bestQ[j] != i) continue;
      px.add(q.xy[2 * i] / 8);
      py.add(q.xy[2 * i + 1] / 8);
      sx.add(s.xy[2 * j] / 8);
      sy.add(s.xy[2 * j + 1] / 8);
    }
    final m = px.length;
    if (m < 3) return m < 2 ? 0 : 1;
    final tol = 0.03 * math.max(s.width, s.height) + 2, tol2 = tol * tol;
    var seed = 7, best = 0;
    for (var it = 0; it < 300; it++) {
      seed = (seed * 1103515245 + 12345) & 0x7fffffff;
      final i = seed % m;
      seed = (seed * 1103515245 + 12345) & 0x7fffffff;
      final j = seed % m;
      if (i == j) continue;
      final qx = px[j] - px[i], qy = py[j] - py[i];
      final tx0 = sx[j] - sx[i], ty0 = sy[j] - sy[i];
      final qq = qx * qx + qy * qy;
      if (qq < 1) continue;
      // s = [a -b; b a] q + t
      final a = (qx * tx0 + qy * ty0) / qq, bq = (qx * ty0 - qy * tx0) / qq;
      final sc2 = a * a + bq * bq;
      if (sc2 < 0.01 || sc2 > 100) continue; // scale within 1/10 .. 10
      final tx = sx[i] - (a * px[i] - bq * py[i]);
      final ty = sy[i] - (bq * px[i] + a * py[i]);
      var n = 0;
      for (var k = 0; k < m; k++) {
        final ex = a * px[k] - bq * py[k] + tx - sx[k];
        final ey = bq * px[k] + a * py[k] + ty - sy[k];
        if (ex * ex + ey * ey < tol2) n++;
      }
      if (n > best) {
        best = n;
        if (best == m) break;
      }
    }
    return best;
  }
}
