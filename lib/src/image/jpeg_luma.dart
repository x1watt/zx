// The luminance of a JPEG, in pure Dart, only as far as the image index
// needs (docs/plan-find.md 5): baseline and progressive Huffman JPEGs
// (SOF0, SOF1, SOF2), 8-bit, any sampling, restart intervals, the EXIF
// orientation. Only the first component (Y) is kept; the others are
// decoded and dropped (or skipped whole when a scan has no Y).
//
// A picture of 1024 pixels a side or more is read from its DC
// coefficients only: each 8x8 block is its average, an 8 times smaller
// picture without any inverse DCT (and a progressive file stops being
// read after its DC scans). Smaller pictures are decoded fully.
// Arithmetic coding, lossless and 12-bit JPEGs are not read (null).

import 'dart:math' as math;
import 'dart:typed_data';

import 'luma.dart';

/// Pictures with a side at least this long are read from the DC terms.
const int _dcOnlySide = 1024;

const List<int> _zigzag = [
  0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, //
  12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
  35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
  58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
];

class _JpegError implements Exception {
  final String m;
  _JpegError(this.m);
  @override
  String toString() => 'JPEG: $m';
}

class _Huffman {
  final Int32List lut = Int32List(512); // 9 bit codes: len << 8 | symbol
  final Int32List maxcode = Int32List(18);
  final Int32List valptr = Int32List(17);
  final Int32List mincode = Int32List(17);
  final Uint8List symbols;

  _Huffman(List<int> counts, this.symbols) {
    var code = 0, k = 0;
    for (var len = 1; len <= 16; len++) {
      valptr[len] = k;
      mincode[len] = code;
      for (var i = 0; i < counts[len - 1]; i++) {
        if (len <= 9) {
          final shift = 9 - len;
          final base = code << shift;
          for (var f = 0; f < 1 << shift; f++) {
            lut[base + f] = len << 8 | symbols[k];
          }
        }
        code++;
        k++;
      }
      maxcode[len] = counts[len - 1] == 0 ? -1 : code - 1;
      code <<= 1;
    }
    maxcode[17] = 0x7fffffff;
  }
}

class _Component {
  final int id, h, v, tq;
  late int blocksPerLine, blocksPerColumn; // of the picture
  late int blocksPerLineMcu, blocksPerColumnMcu; // padded to whole MCUs
  int pred = 0;
  _Huffman? dc, ac;
  _Component(this.id, this.h, this.v, this.tq);
}

class _Bits {
  final Uint8List b;
  int pos;
  int _buf = 0, _n = 0;
  bool marker = false;
  _Bits(this.b, this.pos);

  void _fill() {
    while (_n <= 24) {
      var c = 0;
      if (!marker && pos < b.length) {
        c = b[pos];
        if (c == 0xff) {
          final d = pos + 1 < b.length ? b[pos + 1] : 0xd9;
          if (d == 0) {
            pos += 2;
          } else {
            marker = true; // stays on the marker; zeros from here
            c = 0;
          }
        } else {
          pos++;
        }
      }
      _buf = (_buf << 8 | c) & 0xffffffffff;
      _n += 8;
    }
  }

  int bits(int n) {
    if (n == 0) return 0;
    if (_n < n) _fill();
    _n -= n;
    return (_buf >> _n) & ((1 << n) - 1);
  }

  int bit() => bits(1);

  int decode(_Huffman h) {
    if (_n < 16) _fill();
    final e = h.lut[(_buf >> (_n - 9)) & 511];
    if (e != 0) {
      _n -= e >> 8;
      return e & 0xff;
    }
    var code = (_buf >> (_n - 9)) & 511;
    _n -= 9;
    var len = 9;
    while (code > h.maxcode[len]) {
      code = code << 1 | bit();
      if (++len > 16) throw _JpegError('bad Huffman code');
    }
    return h.symbols[h.valptr[len] + code - h.mincode[len]];
  }

  int receiveExtend(int s) {
    if (s == 0) return 0;
    if (s > 16) throw _JpegError('bad coefficient size');
    final v = bits(s);
    return v < 1 << (s - 1) ? v - (1 << s) + 1 : v;
  }

  /// Drops the bits left and steps over a restart marker.
  void restart() {
    _buf = 0;
    _n = 0;
    marker = false;
    while (pos + 1 < b.length &&
        !(b[pos] == 0xff && b[pos + 1] >= 0xd0 && b[pos + 1] <= 0xd7)) {
      pos++;
    }
    if (pos + 1 < b.length) pos += 2;
  }
}

/// The position of the next marker that ends entropy-coded data at or
/// after [p] (not a stuffed byte, not a restart marker).
int _nextMarker(Uint8List b, int p) {
  while (p + 1 < b.length) {
    if (b[p] == 0xff) {
      final d = b[p + 1];
      if (d != 0 && d != 0xff && (d < 0xd0 || d > 0xd7)) return p;
    }
    p++;
  }
  return b.length;
}

/// The cosine table of the 8x8 inverse DCT: c[x * 8 + u].
final Float64List _idctCos = () {
  final c = Float64List(64);
  for (var x = 0; x < 8; x++) {
    for (var u = 0; u < 8; u++) {
      final cu = u == 0 ? math.sqrt1_2 : 1.0;
      c[x * 8 + u] = cu * math.cos((2 * x + 1) * u * math.pi / 16) / 2;
    }
  }
  return c;
}();

/// Whether [b] starts like a JPEG.
bool zxIsJpeg(Uint8List b) =>
    b.length > 3 && b[0] == 0xff && b[1] == 0xd8 && b[2] == 0xff;

/// The luminance of the JPEG [b], at most [zxLumaMaxSide] a side and
/// turned as its EXIF orientation says; null when it is not a JPEG zx
/// reads.
///
/// A picture of [dcFrom] pixels a side or more (default: twice [maxSide])
/// is read from its DC terms alone, an eighth of its size.
ZxLumaImage? zxDecodeJpegLuma(Uint8List b,
    {int maxSide = zxLumaMaxSide, int? dcFrom}) {
  try {
    return _decode(
        b, maxSide, dcFrom ?? _dcOnlySide * maxSide ~/ zxLumaMaxSide);
  } on _JpegError {
    return null;
  } on RangeError {
    return null;
  }
}

ZxLumaImage? _decode(Uint8List b, int maxSide, int dcFrom) {
  if (!zxIsJpeg(b)) return null;
  final quant = List<Int32List?>.filled(4, null);
  final dcTables = List<_Huffman?>.filled(4, null);
  final acTables = List<_Huffman?>.filled(4, null);
  var orientation = 1;
  var restartInterval = 0;
  var progressive = false;
  var width = 0, height = 0;
  List<_Component>? comps;
  _Component? y;
  var hmax = 1, vmax = 1, mcusX = 0, mcusY = 0;
  var dcOnly = false;
  // the Y blocks: their DC terms, or all 64 coefficients (zigzag order)
  Int32List? coef;
  var pos = 2;
  while (pos + 3 < b.length) {
    if (b[pos] != 0xff) {
      pos++;
      continue;
    }
    final m = b[pos + 1];
    if (m == 0xff) {
      pos++;
      continue;
    }
    pos += 2;
    if (m == 0xd8 || (m >= 0xd0 && m <= 0xd7) || m == 0x01) continue;
    if (m == 0xd9) break;
    final len = b[pos] << 8 | b[pos + 1];
    final seg = pos + 2, end = pos + len;
    if (end > b.length) throw _JpegError('cut');
    switch (m) {
      case 0xe1: // APP1: EXIF
        if (end - seg > 14 &&
            b[seg] == 0x45 &&
            b[seg + 1] == 0x78 &&
            b[seg + 2] == 0x69 &&
            b[seg + 3] == 0x66) {
          orientation = zxExifOrientation(b, seg + 6, end);
        }
      case 0xdb: // DQT
        var p = seg;
        while (p < end) {
          final pq = b[p] >> 4, tq = b[p] & 15;
          p++;
          final q = Int32List(64);
          for (var k = 0; k < 64; k++) {
            q[k] = pq == 0 ? b[p++] : (b[p++] << 8 | b[p++]);
          }
          if (tq < 4) quant[tq] = q;
        }
      case 0xc4: // DHT
        var p = seg;
        while (p < end) {
          final tc = b[p] >> 4, th = b[p] & 15;
          final counts = b.sublist(p + 1, p + 17);
          var total = 0;
          for (final c in counts) {
            total += c;
          }
          final syms = Uint8List.fromList(b.sublist(p + 17, p + 17 + total));
          final t = _Huffman(counts, syms);
          if (th < 4) (tc == 0 ? dcTables : acTables)[th] = t;
          p += 17 + total;
        }
      case 0xdd: // DRI
        restartInterval = b[seg] << 8 | b[seg + 1];
      case 0xc0 || 0xc1 || 0xc2:
        progressive = m == 0xc2;
        if (b[seg] != 8) throw _JpegError('not 8-bit');
        height = b[seg + 1] << 8 | b[seg + 2];
        width = b[seg + 3] << 8 | b[seg + 4];
        final n = b[seg + 5];
        if (width == 0 || height == 0 || n == 0) throw _JpegError('size');
        comps = [
          for (var i = 0; i < n; i++)
            _Component(b[seg + 6 + 3 * i], b[seg + 7 + 3 * i] >> 4,
                b[seg + 7 + 3 * i] & 15, b[seg + 8 + 3 * i])
        ];
        for (final c in comps) {
          if (c.h < 1 || c.v < 1 || c.h > 4 || c.v > 4) {
            throw _JpegError('sampling');
          }
          hmax = math.max(hmax, c.h);
          vmax = math.max(vmax, c.v);
        }
        mcusX = (width + 8 * hmax - 1) ~/ (8 * hmax);
        mcusY = (height + 8 * vmax - 1) ~/ (8 * vmax);
        for (final c in comps) {
          final cw = (width * c.h + hmax - 1) ~/ hmax;
          final ch = (height * c.v + vmax - 1) ~/ vmax;
          c.blocksPerLine = (cw + 7) ~/ 8;
          c.blocksPerColumn = (ch + 7) ~/ 8;
          c.blocksPerLineMcu = mcusX * c.h;
          c.blocksPerColumnMcu = mcusY * c.v;
        }
        y = comps.first;
        dcOnly = math.max(width, height) >= dcFrom;
        final nb = y.blocksPerLineMcu * y.blocksPerColumnMcu;
        coef = Int32List(dcOnly ? nb : nb * 64);
      case 0xc3 ||
            0xc5 ||
            0xc6 ||
            0xc7 ||
            0xc9 ||
            0xca ||
            0xcb ||
            0xcd ||
            0xce ||
            0xcf:
        throw _JpegError('unsupported coding');
      case 0xda: // SOS
        final cs = comps;
        final yc = y;
        final co = coef;
        if (cs == null || yc == null || co == null) throw _JpegError('no SOF');
        final ns = b[seg];
        final scan = <_Component>[];
        for (var i = 0; i < ns; i++) {
          final id = b[seg + 1 + 2 * i];
          final t = b[seg + 2 + 2 * i];
          final c = cs.firstWhere((c) => c.id == id,
              orElse: () => throw _JpegError('scan component'));
          c.dc = dcTables[t >> 4];
          c.ac = acTables[t & 15];
          scan.add(c);
        }
        final p = seg + 1 + 2 * ns;
        final ss = b[p], se = b[p + 1], ah = b[p + 2] >> 4, al = b[p + 2] & 15;
        final hasY = scan.contains(yc);
        final isDc = ss == 0;
        // what this scan gives that is kept
        final wanted = hasY && (!progressive || isDc || !dcOnly);
        if (!wanted) {
          pos = _nextMarker(b, end);
          continue;
        }
        pos = _scan(b, end, scan, yc, co, dcOnly, progressive, ss, se, ah, al,
            restartInterval, mcusX, mcusY);
        if (dcOnly && !progressive) {
          // baseline: the DC terms are all read
          return _finish(yc, co, quant[yc.tq], dcOnly, width, height, hmax,
              vmax, orientation, maxSide);
        }
        continue;
    }
    pos = end;
  }
  final yc = y, co = coef;
  if (yc == null || co == null) return null;
  return _finish(yc, co, quant[yc.tq], dcOnly, width, height, hmax, vmax,
      orientation, maxSide);
}

int _scan(
    Uint8List b,
    int start,
    List<_Component> scan,
    _Component y,
    Int32List coef,
    bool dcOnly,
    bool progressive,
    int ss,
    int se,
    int ah,
    int al,
    int restartInterval,
    int mcusX,
    int mcusY) {
  final bits = _Bits(b, start);
  for (final c in scan) {
    c.pred = 0;
  }
  // the state of progressive AC scans, kept from block to block
  var eobrun = 0, acState = 0, acNext = 0;
  final skip = Int32List(64);

  void block(_Component c, int row, int col) {
    final isY = identical(c, y);
    final idx = row * c.blocksPerLineMcu + col;
    if (!progressive) {
      // baseline: DC then AC
      final t = bits.decode(c.dc ?? (throw _JpegError('no DC table')));
      c.pred += bits.receiveExtend(t);
      final keepAll = isY && !dcOnly;
      if (isY) coef[dcOnly ? idx : idx * 64] = c.pred;
      final ac = c.ac ?? (throw _JpegError('no AC table'));
      var k = 1;
      while (k < 64) {
        final rs = bits.decode(ac);
        final s = rs & 15, r = rs >> 4;
        if (s == 0) {
          if (r < 15) break;
          k += 16;
          continue;
        }
        k += r;
        if (k > 63) break;
        final v = bits.receiveExtend(s);
        if (keepAll) coef[idx * 64 + k] = v;
        k++;
      }
      return;
    }
    final base = dcOnly ? idx : idx * 64;
    if (ss == 0) {
      // DC scans (only the DC term is in them)
      if (ah == 0) {
        final t = bits.decode(c.dc ?? (throw _JpegError('no DC table')));
        c.pred += bits.receiveExtend(t);
        if (isY) coef[base] = c.pred << al;
      } else {
        final bit = bits.bit();
        if (isY && bit != 0) coef[base] |= 1 << al;
      }
      return;
    }
    // AC scans: one component; kept only for Y in a full decode
    final ac = c.ac ?? (throw _JpegError('no AC table'));
    final Int32List target;
    final int off;
    if (isY && !dcOnly) {
      target = coef;
      off = idx * 64;
    } else {
      target = skip;
      off = 0;
      skip.fillRange(0, 64, 0);
    }
    if (ah == 0) {
      if (eobrun > 0) {
        eobrun--;
        return;
      }
      var k = ss;
      while (k <= se) {
        final rs = bits.decode(ac);
        final s = rs & 15, r = rs >> 4;
        if (s == 0) {
          if (r < 15) {
            eobrun = bits.bits(r) + (1 << r) - 1;
            break;
          }
          k += 16;
          continue;
        }
        k += r;
        if (k > 63) break;
        target[off + k] = bits.receiveExtend(s) * (1 << al);
        k++;
      }
      return;
    }
    // refinement
    void refine(int z) {
      final v = target[off + z];
      if (bits.bit() != 0) target[off + z] = v + (v > 0 ? 1 << al : -(1 << al));
    }

    var k = ss;
    var r = 0;
    while (k <= se) {
      final z = k;
      switch (acState) {
        case 0:
          final rs = bits.decode(ac);
          final s = rs & 15;
          r = rs >> 4;
          if (s == 0) {
            if (r < 15) {
              eobrun = bits.bits(r) + (1 << r);
              acState = 4;
            } else {
              r = 16;
              acState = 1;
            }
          } else {
            acNext = bits.receiveExtend(s);
            acState = r != 0 ? 2 : 3;
          }
          continue;
        case 1 || 2:
          if (target[off + z] != 0) {
            refine(z);
          } else {
            r--;
            if (r == 0) acState = acState == 2 ? 3 : 0;
          }
        case 3:
          if (target[off + z] != 0) {
            refine(z);
          } else {
            target[off + z] = acNext * (1 << al);
            acState = 0;
          }
        case 4:
          if (target[off + z] != 0) refine(z);
      }
      k++;
    }
    if (acState == 4) {
      eobrun--;
      if (eobrun == 0) acState = 0;
    }
  }

  var mcu = 0;
  void maybeRestart(int total) {
    mcu++;
    if (restartInterval > 0 && mcu % restartInterval == 0 && mcu < total) {
      bits.restart();
      for (final c in scan) {
        c.pred = 0;
      }
      eobrun = 0;
      acState = 0;
    }
  }

  if (scan.length == 1) {
    final c = scan.first;
    final total = c.blocksPerLine * c.blocksPerColumn;
    for (var row = 0; row < c.blocksPerColumn; row++) {
      for (var col = 0; col < c.blocksPerLine; col++) {
        block(c, row, col);
        maybeRestart(total);
      }
    }
  } else {
    final total = mcusX * mcusY;
    for (var my = 0; my < mcusY; my++) {
      for (var mx = 0; mx < mcusX; mx++) {
        for (final c in scan) {
          for (var v = 0; v < c.v; v++) {
            for (var h = 0; h < c.h; h++) {
              block(c, my * c.v + v, mx * c.h + h);
            }
          }
        }
        maybeRestart(total);
      }
    }
  }
  return _nextMarker(b, bits.pos);
}

ZxLumaImage _finish(_Component y, Int32List coef, Int32List? q, bool dcOnly,
    int width, int height, int hmax, int vmax, int orientation, int maxSide) {
  if (q == null) throw _JpegError('no quantization table');
  final cw = (width * y.h + hmax - 1) ~/ hmax;
  final ch = (height * y.v + vmax - 1) ~/ vmax;
  final stride = y.blocksPerLineMcu;
  ZxLumaImage img;
  if (dcOnly) {
    final w = y.blocksPerLine, h = y.blocksPerColumn;
    final r = ZxLumaReducer(w, h, maxSide: maxSide);
    final row = Float64List(w);
    for (var by = 0; by < h; by++) {
      for (var bx = 0; bx < w; bx++) {
        final v = coef[by * stride + bx] * q[0] / 8 + 128;
        row[bx] = v < 0 ? 0 : (v > 255 ? 255 : v);
      }
      r.addRow(row);
    }
    img = r.finish();
  } else {
    final r = ZxLumaReducer(cw, ch, maxSide: maxSide);
    final rows = Float64List(8 * cw);
    final f = Float64List(64), t = Float64List(64);
    for (var by = 0; by < y.blocksPerColumn; by++) {
      for (var bx = 0; bx < y.blocksPerLine; bx++) {
        final base = (by * stride + bx) * 64;
        for (var k = 0; k < 64; k++) {
          f[_zigzag[k]] = (coef[base + k] * q[k]).toDouble();
        }
        // rows: t[v][x] = sum_u c[x][u] f[v][u]; then columns
        for (var v = 0; v < 8; v++) {
          for (var x = 0; x < 8; x++) {
            var s = 0.0;
            for (var u = 0; u < 8; u++) {
              s += _idctCos[x * 8 + u] * f[v * 8 + u];
            }
            t[v * 8 + x] = s;
          }
        }
        for (var yy = 0; yy < 8; yy++) {
          for (var x = 0; x < 8; x++) {
            var s = 0.0;
            for (var v = 0; v < 8; v++) {
              s += _idctCos[yy * 8 + v] * t[v * 8 + x];
            }
            final px = bx * 8 + x;
            if (px < cw) {
              final val = (s + 128).roundToDouble();
              rows[yy * cw + px] = val < 0 ? 0 : (val > 255 ? 255 : val);
            }
          }
        }
      }
      for (var yy = 0; yy < 8 && by * 8 + yy < ch; yy++) {
        r.addRow(rows, yy * cw);
      }
    }
    img = r.finish();
  }
  return img.oriented(orientation);
}
