// The luminance of GIF (its first frame) and BMP pictures, in pure Dart
// (docs/plan-find.md 5).

import 'dart:typed_data';

import 'luma.dart';
import 'pdq.dart';

/// Pictures with more pixels than this are not read (a GIF or BMP that
/// large is not a photo, and its pixels would sit in memory).
const int _maxPixels = 64 << 20;

class _Error implements Exception {}

bool zxIsGif(Uint8List b) =>
    b.length > 13 &&
    b[0] == 0x47 &&
    b[1] == 0x49 &&
    b[2] == 0x46 &&
    b[3] == 0x38;

bool zxIsBmp(Uint8List b) => b.length > 26 && b[0] == 0x42 && b[1] == 0x4d;

ZxLumaImage? zxDecodeGifLuma(Uint8List b, {int maxSide = zxLumaMaxSide}) {
  try {
    return _gif(b, maxSide);
  } on _Error {
    return null;
  } on RangeError {
    return null;
  }
}

ZxLumaImage? zxDecodeBmpLuma(Uint8List b, {int maxSide = zxLumaMaxSide}) {
  try {
    return _bmp(b, maxSide);
  } on _Error {
    return null;
  } on RangeError {
    return null;
  }
}

Float64List _palette(Uint8List b, int p, int n, int step, {bool bgr = false}) {
  final out = Float64List(256);
  for (var i = 0; i < n && i < 256; i++) {
    final q = p + i * step;
    if (q + 2 >= b.length) break;
    out[i] = bgr
        ? ZxPdq.luma(b[q + 2], b[q + 1], b[q])
        : ZxPdq.luma(b[q], b[q + 1], b[q + 2]);
  }
  return out;
}

ZxLumaImage? _gif(Uint8List b, int maxSide) {
  if (!zxIsGif(b)) return null;
  var p = 13;
  final flags = b[10];
  Float64List? global;
  if (flags & 0x80 != 0) {
    final n = 2 << (flags & 7);
    global = _palette(b, p, n, 3);
    p += 3 * n;
  }
  while (p < b.length) {
    final c = b[p++];
    if (c == 0x3b) return null; // trailer before any picture
    if (c == 0x21) {
      p++; // label
      while (p < b.length && b[p] != 0) {
        p += b[p] + 1;
      }
      p++;
      continue;
    }
    if (c != 0x2c) throw _Error();
    final w = b[p + 4] | b[p + 5] << 8, h = b[p + 6] | b[p + 7] << 8;
    final f = b[p + 8];
    p += 9;
    var pal = global;
    if (f & 0x80 != 0) {
      final n = 2 << (f & 7);
      pal = _palette(b, p, n, 3);
      p += 3 * n;
    }
    if (pal == null || w == 0 || h == 0 || w * h > _maxPixels) return null;
    final minCode = b[p++];
    if (minCode < 1 || minCode > 11) throw _Error();
    final data = BytesBuilder(copy: false);
    while (p < b.length && b[p] != 0) {
      final n = b[p];
      final end = p + 1 + n > b.length ? b.length : p + 1 + n;
      data.add(Uint8List.sublistView(b, p + 1, end));
      p += 1 + n;
    }
    final idx = _lzw(data.takeBytes(), minCode, w * h);
    final interlaced = f & 0x40 != 0;
    // rows in display order
    final order = <int>[];
    if (interlaced) {
      for (final (s, d) in const [(0, 8), (4, 8), (2, 4), (1, 2)]) {
        for (var y = s; y < h; y += d) {
          order.add(y);
        }
      }
    }
    final rowOf = Int32List(h); // display row -> stored row
    for (var i = 0; i < h; i++) {
      rowOf[interlaced ? order[i] : i] = i;
    }
    final r = ZxLumaReducer(w, h, maxSide: maxSide);
    final row = Float64List(w);
    for (var y = 0; y < h; y++) {
      final s = rowOf[y] * w;
      for (var x = 0; x < w; x++) {
        row[x] = pal[idx[s + x]];
      }
      r.addRow(row);
    }
    return r.finish();
  }
  return null;
}

/// The colour indexes of [n] pixels from GIF LZW [d].
Uint8List _lzw(Uint8List d, int minCode, int n) {
  final out = Uint8List(n);
  final prefix = Int32List(4096), suffix = Uint8List(4096);
  final stack = Uint8List(4097);
  final clear = 1 << minCode, eoi = clear + 1;
  var size = minCode + 1, next = clear + 2, old = -1, first = 0;
  var bitBuf = 0, bitN = 0, pos = 0, o = 0;
  for (var i = 0; i < clear; i++) {
    suffix[i] = i;
  }
  while (o < n) {
    while (bitN < size && pos < d.length) {
      bitBuf |= d[pos++] << bitN;
      bitN += 8;
    }
    if (bitN < size) break;
    final code = bitBuf & ((1 << size) - 1);
    bitBuf >>= size;
    bitN -= size;
    if (code == clear) {
      size = minCode + 1;
      next = clear + 2;
      old = -1;
      continue;
    }
    if (code == eoi) break;
    if (old == -1) {
      if (code >= clear) break;
      out[o++] = code;
      old = code;
      first = code;
      continue;
    }
    var sp = 0;
    var c = code;
    if (code >= next) {
      if (code > next) break; // corrupt
      stack[sp++] = first;
      c = old;
    }
    while (c >= clear) {
      stack[sp++] = suffix[c];
      c = prefix[c];
    }
    first = c;
    stack[sp++] = c;
    while (sp > 0 && o < n) {
      out[o++] = stack[--sp];
    }
    if (next < 4096) {
      prefix[next] = old;
      suffix[next] = first;
      next++;
      if (next == 1 << size && size < 12) size++;
    }
    old = code;
  }
  return out;
}

ZxLumaImage? _bmp(Uint8List b, int maxSide) {
  if (!zxIsBmp(b)) return null;
  int u16(int p) => b[p] | b[p + 1] << 8;
  int u32(int p) => b[p] | b[p + 1] << 8 | b[p + 2] << 16 | b[p + 3] << 24;
  int s32(int p) => u32(p).toSigned(32);
  final offset = u32(10), hs = u32(14);
  final int w, hRaw, bpp, comp;
  var colors = 0;
  if (hs == 12) {
    w = u16(18);
    hRaw = u16(20).toSigned(16);
    bpp = u16(24);
    comp = 0;
  } else {
    w = s32(18);
    hRaw = s32(22);
    bpp = u16(28);
    comp = u32(30);
    colors = u32(46);
  }
  final h = hRaw.abs();
  final topDown = hRaw < 0;
  if (w <= 0 || h == 0 || w * h > _maxPixels) return null;
  final palStep = hs == 12 ? 3 : 4;
  final pal = bpp <= 8
      ? _palette(b, 14 + hs, colors == 0 ? 1 << bpp : colors, palStep,
          bgr: true)
      : null;
  // bit fields (16 and 32 bit)
  var rm = 0, gm = 0, bm = 0;
  if (comp == 3 || comp == 6) {
    // after a 40 byte header, or inside a V4/V5 one: both at 54
    const mp = 54;
    rm = u32(mp);
    gm = u32(mp + 4);
    bm = u32(mp + 8);
  } else if (bpp == 16) {
    rm = 0x7c00;
    gm = 0x03e0;
    bm = 0x001f;
  } else if (bpp == 32) {
    rm = 0xff0000;
    gm = 0xff00;
    bm = 0xff;
  }
  int channel(int v, int m) {
    if (m == 0) return 0;
    var shift = 0;
    while ((m >> shift) & 1 == 0) {
      shift++;
    }
    final max = m >> shift;
    return ((v & m) >> shift) * 255 ~/ max;
  }

  final r = ZxLumaReducer(w, h, maxSide: maxSide);
  final row = Float64List(w);
  if (comp == 1 || comp == 2) {
    // RLE8 / RLE4: into indexes, bottom-up
    final idx = Uint8List(w * h);
    var p = offset, x = 0, y = 0;
    while (p + 1 < b.length && y < h) {
      final n = b[p], v = b[p + 1];
      p += 2;
      if (n > 0) {
        for (var i = 0; i < n && x < w; i++) {
          idx[y * w + x++] = comp == 1 ? v : (i & 1 == 0 ? v >> 4 : v & 15);
        }
      } else if (v == 0) {
        x = 0;
        y++;
      } else if (v == 1) {
        break;
      } else if (v == 2) {
        x += b[p];
        y += b[p + 1];
        p += 2;
      } else {
        for (var i = 0; i < v && x < w; i++) {
          final byte = comp == 1 ? b[p + i] : b[p + (i >> 1)];
          idx[y * w + x++] =
              comp == 1 ? byte : (i & 1 == 0 ? byte >> 4 : byte & 15);
        }
        final used = comp == 1 ? v : (v + 1) >> 1;
        p += (used + 1) & ~1;
      }
    }
    for (var yy = 0; yy < h; yy++) {
      final sy = topDown ? yy : h - 1 - yy;
      for (var xx = 0; xx < w; xx++) {
        row[xx] = pal![idx[sy * w + xx]];
      }
      r.addRow(row);
    }
    return r.finish();
  }
  if (comp != 0 && comp != 3 && comp != 6) return null;
  final stride = ((w * bpp + 31) >> 5) << 2;
  for (var yy = 0; yy < h; yy++) {
    final sy = topDown ? yy : h - 1 - yy;
    final base = offset + sy * stride;
    if (base + stride > b.length) break;
    for (var x = 0; x < w; x++) {
      switch (bpp) {
        case 1 || 2 || 4 || 8:
          final bit = x * bpp;
          final v = (b[base + (bit >> 3)] >> (8 - bpp - (bit & 7))) &
              ((1 << bpp) - 1);
          row[x] = pal![v];
        case 16:
          final v = u16(base + 2 * x);
          row[x] = ZxPdq.luma(channel(v, rm), channel(v, gm), channel(v, bm));
        case 24:
          final q = base + 3 * x;
          row[x] = ZxPdq.luma(b[q + 2], b[q + 1], b[q]);
        case 32:
          final v = u32(base + 4 * x);
          row[x] = ZxPdq.luma(channel(v, rm), channel(v, gm), channel(v, bm));
        default:
          return null;
      }
    }
    r.addRow(row);
  }
  return r.finish();
}
