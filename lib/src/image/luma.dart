// Grey (luminance) images for the image index (docs/plan-find.md 5): what
// the decoders produce and PDQ reads. A decoder never holds the full
// picture: rows go through [ZxLumaReducer], which averages blocks of
// pixels so that no side is over [zxLumaMaxSide].

import 'dart:typed_data';

/// The largest side a decoded picture is kept at (as the PDQ reference,
/// which hashes pictures of at most 512 x 512).
const int zxLumaMaxSide = 512;

/// A grey picture: [height] rows of [width] values, 0 to 255.
class ZxLumaImage {
  final int width, height;
  final Float32List data;
  ZxLumaImage(this.width, this.height, this.data);

  double at(int x, int y) => data[y * width + x];

  /// The picture as an EXIF orientation (1 to 8) says it is shown.
  ZxLumaImage oriented(int orientation) {
    if (orientation < 2 || orientation > 8) return this;
    final swap = orientation >= 5;
    final w = swap ? height : width, h = swap ? width : height;
    final out = Float32List(w * h);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        // (sx, sy): the stored pixel shown at (x, y)
        final int sx, sy;
        switch (orientation) {
          case 2: // mirrored
            sx = width - 1 - x;
            sy = y;
          case 3: // turned 180
            sx = width - 1 - x;
            sy = height - 1 - y;
          case 4: // upside down mirrored
            sx = x;
            sy = height - 1 - y;
          case 5: // transposed
            sx = y;
            sy = x;
          case 6: // turned 90 clockwise to show
            sx = y;
            sy = height - 1 - x;
          case 7: // transversed
            sx = width - 1 - y;
            sy = height - 1 - x;
          default: // 8: turned 90 counter-clockwise to show
            sx = width - 1 - y;
            sy = x;
        }
        out[y * w + x] = data[sy * width + sx];
      }
    }
    return ZxLumaImage(w, h, out);
  }
}

/// Takes the rows of a [width] x [height] picture, top to bottom, and
/// keeps them averaged in blocks of [factor] x [factor] pixels, [factor]
/// the smallest that brings both sides to [maxSide] or less.
class ZxLumaReducer {
  final int width, height, factor, outWidth, outHeight;
  final Float32List _out;
  final Float64List _acc;
  int _rows = 0, _outRow = 0;

  ZxLumaReducer._(this.width, this.height, this.factor)
      : outWidth = (width + factor - 1) ~/ factor,
        outHeight = (height + factor - 1) ~/ factor,
        _out = Float32List(((width + factor - 1) ~/ factor) *
            ((height + factor - 1) ~/ factor)),
        _acc = Float64List((width + factor - 1) ~/ factor);

  factory ZxLumaReducer(int width, int height, {int maxSide = zxLumaMaxSide}) {
    final side = width > height ? width : height;
    final f = side <= maxSide ? 1 : (side + maxSide - 1) ~/ maxSide;
    return ZxLumaReducer._(width, height, f);
  }

  /// The next row: [width] values from [row] at [offset].
  void addRow(List<double> row, [int offset = 0]) {
    if (_outRow >= outHeight) return;
    if (factor == 1) {
      final base = _outRow * outWidth;
      for (var x = 0; x < width; x++) {
        _out[base + x] = row[offset + x];
      }
      _outRow++;
      _rows++;
      return;
    }
    for (var x = 0; x < width; x++) {
      _acc[x ~/ factor] += row[offset + x];
    }
    _rows++;
    if (_rows % factor == 0 || _rows == height) _emit();
  }

  void _emit() {
    final rows = _rows - _outRow * factor;
    final base = _outRow * outWidth;
    for (var ox = 0; ox < outWidth; ox++) {
      final cols = ox == outWidth - 1 ? width - ox * factor : factor;
      _out[base + ox] = _acc[ox] / (cols * rows);
      _acc[ox] = 0;
    }
    _outRow++;
  }

  /// The reduced picture (rows not given stay black).
  ZxLumaImage finish() {
    if (factor > 1 && _rows > _outRow * factor) _emit();
    return ZxLumaImage(outWidth, outHeight, _out);
  }
}

/// The EXIF orientation (1 to 8) in a TIFF structure [b] from [start]
/// (as in a JPEG's APP1 after "Exif\0\0"), or 1.
int zxExifOrientation(Uint8List b, int start, int end) {
  if (end - start < 8) return 1;
  final le = b[start] == 0x49; // II
  int u16(int p) => p + 1 >= end
      ? 0
      : le
          ? b[p] | b[p + 1] << 8
          : b[p] << 8 | b[p + 1];
  int u32(int p) => p + 3 >= end
      ? 0
      : le
          ? b[p] | b[p + 1] << 8 | b[p + 2] << 16 | b[p + 3] << 24
          : b[p] << 24 | b[p + 1] << 16 | b[p + 2] << 8 | b[p + 3];
  final ifd = start + u32(start + 4);
  final n = u16(ifd);
  for (var i = 0; i < n && i < 1000; i++) {
    final e = ifd + 2 + 12 * i;
    if (e + 12 > end) break;
    if (u16(e) == 0x0112) {
      final v = u16(e + 8);
      return v >= 1 && v <= 8 ? v : 1;
    }
  }
  return 1;
}
