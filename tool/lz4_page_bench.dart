import 'dart:typed_data';
import 'package:zx/src/codec/lz4/lz4_encode.dart';

void main() {
  // pages like a small zx store's: 4 KiB of semi-repetitive rows
  final src = Uint8List(4096);
  for (var i = 0; i < src.length; i++) {
    final s = 'row:${i ~/ 37}|text hello world ${i % 13};';
    src[i] = s.codeUnitAt(i % s.length);
  }
  final out = Uint8List(lz4CompressBound(src.length));
  final c = Lz4Compressor(depth: 4);
  var n = 0;
  for (var i = 0; i < 200; i++) {
    n = c.compressBlock(src, 0, src.length, out, 0);
  }
  final sw = Stopwatch()..start();
  for (var i = 0; i < 5000; i++) {
    n = c.compressBlock(src, 0, src.length, out, 0);
  }
  print('4 KiB page: ${(sw.elapsedMicroseconds / 5000).toStringAsFixed(1)} us, $n bytes, '
      'first bytes ${out.sublist(0, 12)}');
}
