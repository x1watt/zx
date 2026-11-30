// The seals of a .zx that lives elsewhere, checked by reading only what the
// check needs (docs/zx-format.md 17): the Header, the Footers, the Seals and
// each new generation's Index, never the data. A follower of a collection
// fetches these few ranges over the network and checks that every version
// since the one it trusted is signed by the admin or a maintainer.
//
// zxCheckSeals reads synchronously; here it runs over a cache of fetched
// ranges, and a range it is missing is fetched and the check run again
// (a handful of rounds: three small reads per new generation).

import 'dart:async';
import 'dart:typed_data';

import '../../io/streams.dart';
import 'zx_reader.dart';
import 'zx_seal.dart';

class _Need implements Exception {
  _Need(this.off, this.len);
  final int off, len;
}

class _Cache {
  final List<(int, Uint8List)> parts = [];

  Uint8List? get(int off, int len) {
    for (final (o, b) in parts) {
      if (off >= o && off + len <= o + b.length) {
        return Uint8List.sublistView(b, off - o, off - o + len);
      }
    }
    return null;
  }
}

class _ReadAtStream implements SeekableInStream {
  _ReadAtStream(this.readAt, this.length);
  final ZxReadAt readAt;
  @override
  final int length;
  @override
  int position = 0;

  @override
  int read(Uint8List buf, int off, int len) {
    if (position >= length) return 0;
    final n = position + len > length ? length - position : len;
    buf.setRange(off, off + n, readAt(position, n));
    position += n;
    return n;
  }
}

/// The seals of a single-file .zx of [length] bytes read through [readAt]
/// (see zxCheckSeals: [trustedRoot] reads only the generations after that
/// seal, [full] also hashes their data). A keeper checks the tail it
/// fetched this way, its own bytes and the new ones seen as one file.
ZxRemoteSeals zxCheckSealsAt(ZxReadAt readAt, int length,
    {Uint8List? trustedRoot, bool full = false}) {
  final header = ZxArchiveReader.readHeader(_ReadAtStream(readAt, length));
  if (header == null) {
    throw const SevenZipException('not a .zx archive', SevenZipError.isNotArc);
  }
  final end = zxLastFooterEnd(readAt, length, header.size);
  if (end < 0) {
    throw const SevenZipException('no valid Footer', SevenZipError.headers);
  }
  final gens = zxCheckSeals(readAt, header.archiveId, end, -1,
      trustedRoot: trustedRoot, full: full);
  return ZxRemoteSeals(gens, header.archiveId, end);
}

/// The result of a remote check: the generations checked (oldest first,
/// starting at the trusted one when [zxCheckSealsRemote] had one), the
/// archive's id, and the end of its newest Footer.
class ZxRemoteSeals {
  ZxRemoteSeals(this.generations, this.archiveId, this.lastFooterEnd);
  final List<ZxGenerationSeal> generations;
  final Uint8List archiveId;
  final int lastFooterEnd;

  /// The newest generation's seal, when every one checked is sealed (or
  /// pending under a later seal): the next check's trusted root.
  ZxGenerationSeal? get newestValid {
    if (generations.isEmpty) return null;
    for (final g in generations) {
      if (g.state == ZxSealState.broken) return null;
      if (g.state == ZxSealState.plain) return null;
      if (g.state == ZxSealState.pending && !g.covered) return null;
    }
    final last = generations.last;
    return last.seal == null ? null : last;
  }
}

/// Checks the seals of a .zx of [length] bytes read through [fetch] (an
/// HTTP Range, a Reticulum range: any lane). With [trustedRoot] only the
/// generations after that seal are read. [readAhead] rounds each fetch up,
/// so neighbouring small reads come in one.
Future<ZxRemoteSeals> zxCheckSealsRemote(
    Future<Uint8List> Function(int offset, int length) fetch, int length,
    {Uint8List? trustedRoot, int readAhead = 64 << 10, int maxRounds = 4096}) async {
  final cache = _Cache();
  Uint8List readAt(int off, int len) {
    final b = cache.get(off, len);
    if (b == null) throw _Need(off, len);
    return b;
  }

  for (var round = 0; round < maxRounds; round++) {
    try {
      return zxCheckSealsAt(readAt, length, trustedRoot: trustedRoot);
    } on _Need catch (n) {
      // Fetch around what is missing: the Footer, the Seal before it and a
      // small Index usually come in one read.
      var off = n.off - (n.off % 4096);
      var len = (n.off + n.len) - off;
      if (len < readAhead) {
        // Most reads walk backwards from a Footer: read ahead before it.
        final back = readAhead - len;
        off = off - back < 0 ? 0 : off - back;
        len = (n.off + n.len) - off;
      }
      if (off + len > length) len = length - off;
      cache.parts.add((off, await fetch(off, len)));
    }
  }
  throw const SevenZipException('too many reads for the seals', SevenZipError.headers);
}
