// Picks the decoder of a picture by its first bytes (not its name):
// JPEG, PNG, GIF, BMP. Each gives the luminance at most zxLumaMaxSide a
// side, turned as the picture says (EXIF), or null.

import 'dart:typed_data';

import 'gif_bmp_luma.dart';
import 'jpeg_luma.dart';
import 'luma.dart';
import 'png_luma.dart';

export 'luma.dart' show ZxLumaImage, zxLumaMaxSide;

/// Whether zx reads pictures that start like [b] (16 bytes are enough).
bool zxIsPicture(Uint8List b) =>
    zxIsJpeg(b) || zxIsPng(b) || zxIsGif(b) || zxIsBmp(b);

/// The luminance of the picture [b], or null when zx does not read it.
/// A broken or cut file gives null, whatever its decoder ran into.
/// [maxSide] bounds its sides (larger: sharper, slower, more memory); a
/// JPEG of [dcFrom] pixels a side or more is read at an eighth of its size
/// (zxDecodeJpegLuma).
ZxLumaImage? zxDecodeLuma(Uint8List b,
    {int maxSide = zxLumaMaxSide, int? dcFrom}) {
  try {
    if (zxIsJpeg(b)) {
      return zxDecodeJpegLuma(b, maxSide: maxSide, dcFrom: dcFrom);
    }
    if (zxIsPng(b)) return zxDecodePngLuma(b, maxSide: maxSide);
    if (zxIsGif(b)) return zxDecodeGifLuma(b, maxSide: maxSide);
    if (zxIsBmp(b)) return zxDecodeBmpLuma(b, maxSide: maxSide);
  } on Exception {
    return null;
  } on RangeError {
    return null;
  } on StateError {
    return null;
  } on ArgumentError {
    return null;
  }
  return null;
}
