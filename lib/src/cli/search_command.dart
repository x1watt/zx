// The `zx search` command (zx extension, docs/plan-find.md 6): finds
// files in .zx archives by what they are: SHA-256 (always), SHA-1 (with
// the content index, zx index), similar bytes (TLSH, always), or a file
// on disk (all of these at once).
//
//   zx search [OPTIONS] ARCHIVE... [FILE]

import 'dart:convert';
import 'dart:typed_data';

import '../crypto/sha1.dart';
import '../crypto/sha256.dart';
import '../db/index/content_image.dart';
import '../db/index/content_index.dart';
import '../db/fts_text.dart' show ftsTokenize;
import '../db/index/content_text.dart';
import '../db/meta/meta_store.dart';
import '../db/system/archive_view.dart';
import '../db/system/sys_vtab.dart';
import '../db/system/tlsh_index.dart';
import '../db/zxdb.dart';
import '../format/zx/zx_format.dart' show ZxKind;
import '../image/pdq.dart';
import '../format/zx/zx_reader.dart' show ZxNeedPasswordException;
import '../host/io.dart';
import '../io/streams.dart';
import '../util/tlsh.dart';
import 'globals.dart';
import 'std_stream.dart';

const String zxSearchUsage = '''
Usage: zx search ARCHIVE... WORDS | FILE
  zx search docs.zx radio antenna        files with both words
  zx search docs.zx "digital voice"      these words, together, in order
  zx search docs.zx radio OR antenna     either word
  zx search photos.zx cat.jpg            this file: copies, the same
                                         picture at any size or format
                                         (turned or mirrored too), then
                                         files with similar bytes
Words are found in file names, and inside text files once the archive
has a text index; pictures once the archive has an image index (both
made by zx index ARCHIVE). Case and accents do not matter.
More options:
   -sha256=HEX     files with this SHA-256
   -sha1=HEX       files with this SHA-1 (needs zx index)
   -like=FILE      files with bytes similar to FILE (or a TLSH digest)
   -file=FILE      the FILE, when its name is also a .zx archive
   -n=N            at most N similar files and N word matches per
                   archive (default 20)
   -mmaxdist=N     similar files up to TLSH distance N (default 100)
   -mversion=G     search the archive as of generation G or a date
   -json           one JSON object per line
   -p{Password}    password of encrypted archives
Exit code 0 when something was found, 1 when nothing, 2 on an error.
''';

/// Hex text to bytes, or null.
Uint8List? _hex(String s, int len) {
  final t = s.trim().toLowerCase();
  if (t.length != len * 2 || !RegExp(r'^[0-9a-f]+$').hasMatch(t)) return null;
  final b = Uint8List(len);
  for (var i = 0; i < len; i++) {
    b[i] = int.parse(t.substring(2 * i, 2 * i + 2), radix: 16);
  }
  return b;
}

/// The SHA-256, SHA-1 and TLSH of a file, read once.
(Uint8List, Uint8List, String?) _hashFile(String path) {
  final s = openInputFile(path);
  try {
    final a = Sha256(), b = Sha1(), t = Tlsh();
    final buf = Uint8List(1 << 20);
    while (true) {
      final n = s.read(buf, 0, buf.length);
      if (n <= 0) break;
      a.update(buf, 0, n);
      b.update(buf, 0, n);
      t.update(buf, 0, n);
    }
    return (a.digest(), b.digest(), t.digest());
  } finally {
    s.close();
  }
}

class _Hit {
  final String archive, path, match;
  final int size, generation;
  final int? distance;
  _Hit(this.archive, this.path, this.size, this.generation, this.match,
      [this.distance]);
}

/// Runs `zx search` with [args] (after the word "search"); returns the
/// exit code.
int runSearchCommand(List<String> args, CliIo io) {
  void out(String s) => gStdOut.write(s);
  void err(String s) {
    gStdOut.flush();
    gStdErr.write(s);
  }

  String? password, sha256Hex, sha1Hex, like, file, version;
  final words = <String>[];
  var n = 20, maxDist = 100;
  var json = false;
  final positional = <String>[];
  for (final a in args) {
    if (a.startsWith('-') && a.length > 1) {
      final body = a.substring(1);
      final eq = body.indexOf('=');
      final o = (eq < 0 ? body : body.substring(0, eq)).toLowerCase();
      final v = eq < 0 ? '' : body.substring(eq + 1);
      switch (o) {
        case 'sha256':
          sha256Hex = v;
        case 'sha1':
          sha1Hex = v;
        case 'like':
          like = v;
        case 'file':
          file = v;
        case 'n':
          n = int.tryParse(v) ?? -1;
        case 'mmaxdist':
          maxDist = int.tryParse(v) ?? -1;
        case 'mversion':
          version = v;
        case 'json':
          json = true;
        case 'h' || 'help' || '-help':
          out(zxSearchUsage);
          return 0;
        default:
          if (o.startsWith('p') && eq < 0) {
            password = body.substring(1);
            continue;
          }
          err('Unknown option: $a\n$zxSearchUsage');
          return 2;
      }
      if (n < 0 || maxDist < 0) {
        err('Bad number in $a\n');
        return 2;
      }
    } else {
      positional.add(a);
    }
  }

  final cwd = io.workingDirectory;
  String abs(String p) => cwd != null && !File(p).isAbsolute ? '$cwd/$p' : p;

  // archives, and the one FILE query
  final archives = <(String, ZxArchiveView)>[];
  void closeAll() {
    for (final (_, v) in archives) {
      v.close();
    }
  }

  try {
    for (final p in positional) {
      ZxArchiveView? v;
      if (File(abs(p)).existsSync()) {
        try {
          v = ZxArchiveView.open(abs(p), password: password);
        } on Object {
          v = null;
        }
      }
      if (v != null) {
        archives.add((p, v));
      } else if (file == null && File(abs(p)).existsSync()) {
        file = p;
      } else {
        // a word, or "words in quotes" (one argument with spaces): a phrase
        words.add(p.contains('"') || !p.contains(RegExp(r'\s')) ? p : '"$p"');
      }
    }
    final textQuery = words.isEmpty ? null : words.join(' ');
    if (archives.isEmpty) {
      err('Error: no .zx archive given\n$zxSearchUsage');
      return 2;
    }

    Uint8List? qSha256, qSha1;
    String? qTlsh;
    List<ZxPdqHash>? qImage;
    final notes = <String>[];
    if (sha256Hex != null) {
      qSha256 = _hex(sha256Hex, 32);
      if (qSha256 == null) {
        err('Error: -sha256 needs 64 hex digits\n');
        return 2;
      }
    }
    if (sha1Hex != null) {
      qSha1 = _hex(sha1Hex, 20);
      if (qSha1 == null) {
        err('Error: -sha1 needs 40 hex digits\n');
        return 2;
      }
    }
    if (like != null) {
      if (TlshDigest.parse(like) != null) {
        qTlsh = like;
      } else if (File(abs(like)).existsSync()) {
        qTlsh = _hashFile(abs(like)).$3;
        if (qTlsh == null) {
          err('Error: $like is too small or too uniform for a TLSH digest '
              '(50 bytes at least)\n');
          return 2;
        }
      } else {
        err('Error: -like needs a file or a TLSH digest: $like\n');
        return 2;
      }
    }
    final f = file;
    if (f != null) {
      if (!File(abs(f)).existsSync()) {
        err('Error: no such file: $f\n');
        return 2;
      }
      final (a, b, t) = _hashFile(abs(f));
      qSha256 ??= a;
      qSha1 ??= b;
      qTlsh ??= t;
      final fl = File(abs(f));
      if (fl.lengthSync() <= ZxImageExtractor.maxBytes) {
        final bytes = fl.readAsBytesSync();
        qImage = ZxImageExtractor.hashesOf(bytes);
        if (qImage != null && qImage.first.quality < ZxPdq.minQuality) {
          notes.add('$f is too plain a picture to look for by how it looks');
          qImage = null;
        }
      }
    }
    if (qSha256 == null &&
        qSha1 == null &&
        qTlsh == null &&
        (textQuery == null || textQuery.trim().isEmpty)) {
      err('Error: nothing to search for\n$zxSearchUsage');
      return 2;
    }

    SysAsOf? asOf;
    final ver = version;
    if (ver != null) {
      final g = int.tryParse(ver);
      asOf = g != null ? SysAsOf.generation(g) : SysAsOf.date(ver);
    }

    final hits = <_Hit>[];
    for (final (name, view) in archives) {
      final ZxIndexView v;
      try {
        v = view.at(asOf);
      } on Object catch (e) {
        err('Error: $name: $e\n');
        return 2;
      }
      final gen = v.generation.number;
      final seen = <int>{};
      void add(int i, String match, [int? distance]) {
        if (!seen.add(i)) return;
        final e = v.entries[i];
        hits.add(_Hit(name, e.path, e.size, e.since ?? gen, match, distance));
      }

      // the database, when the archive has one
      ZxDatabase? db;
      if (!view.reader.volumes.multi) {
        try {
          db = ZxDatabase.open(abs(name), password: password, readOnly: true);
        } on Object {
          db = null;
        }
      }
      try {
        if (qSha256 != null) {
          for (final i in v.findBySha256(qSha256)) {
            add(i, 'sha256');
          }
        }
        if (qSha1 != null) {
          final snap = db?.readSnapshot();
          final st =
              snap == null ? null : ZxContentIndexer.status(snap)['sha1'];
          if (st == null) {
            if (sha1Hex != null) {
              notes.add(view.reader.volumes.multi
                  ? '$name: a multi-volume archive has no SHA-1 index'
                  : '$name: no SHA-1 index (zx index $name)');
            }
          } else {
            for (final sha in ZxMetaSchema.lookupFingerprint(
                snap!, ZxSha1Extractor.algorithm, qSha1)) {
              for (final i in v.findBySha256(sha)) {
                add(i, 'sha1');
              }
            }
          }
        }
        final tq = textQuery;
        if (tq != null && tq.trim().isNotEmpty) {
          // file names first, then the words inside files
          var named = 0;
          for (var i = 0; i < v.entries.length && named < n; i++) {
            final e = v.entries[i];
            if (e.kind != ZxKind.file) continue;
            if (ZxContentText.matches(tq, ftsTokenize(e.path))) {
              add(i, 'name');
              named++;
            }
          }
          final snap = db?.readSnapshot();
          if (snap == null || ZxContentIndexer.status(snap)['text'] == null) {
            notes.add(view.reader.volumes.multi
                ? '$name: only file names were searched (a multi-volume '
                    'archive has no text index)'
                : '$name: only file names were searched; to search inside '
                    'the files: zx index $name');
          } else {
            var found = 0;
            for (final m in ZxContentText.search(snap, tq, n: 1 << 30)) {
              for (final i in v.findBySha256(m.sha256)) {
                if (!seen.contains(i)) found++;
                add(i, 'text');
              }
              if (found >= n) break;
            }
          }
        }
        final qi = qImage;
        if (qi != null) {
          final snap = db?.readSnapshot();
          if (snap == null || ZxContentIndexer.status(snap)['image'] == null) {
            notes.add(view.reader.volumes.multi
                ? '$name: a multi-volume archive has no image index'
                : '$name: no image index, pictures were not compared '
                    '(zx index $name)');
          } else {
            var found = 0;
            for (final m in ZxContentImages.search(snap, qi)) {
              for (final i in v.findBySha256(m.sha256)) {
                if (seen.contains(i)) continue;
                add(
                    i,
                    m.orientation == ZxPdqDihedral.original
                        ? 'image'
                        : m.orientation.index < 4
                            ? 'image turned'
                            : 'image mirrored',
                    m.distance);
                found++;
              }
              if (found >= n) break;
            }
          }
        }
        if (qTlsh != null && n > 0) {
          final sim = ZxSimilarity(view,
              database: db == null ? null : ZxStoreMetaAccess(db.store));
          var similar = 0;
          for (final h in sim.similar(qTlsh, n + seen.length,
              asOf: asOf, maxDistance: maxDist)) {
            // an entry found by its hash is listed once, as that
            if (seen.contains(h.entry)) continue;
            add(h.entry, 'tlsh', h.distance);
            if (++similar >= n) break;
          }
        }
      } finally {
        db?.close();
      }
    }

    for (final note in notes) {
      err('Note: $note\n');
    }
    if (json) {
      for (final h in hits) {
        out('${jsonEncode({
              'archive': h.archive,
              'path': h.path,
              'size': h.size,
              'generation': h.generation,
              'match': h.match,
              if (h.distance != null) 'distance': h.distance,
            })}\n');
      }
    } else if (hits.isNotEmpty) {
      final multi = archives.length > 1;
      final w = hits.fold<int>(
          4, (a, h) => '${h.size}'.length > a ? '${h.size}'.length : a);
      String label(_Hit h) =>
          h.distance == null ? h.match : '${h.match} ${h.distance}';
      final mw = hits.fold<int>(
          5, (a, h) => label(h).length > a ? label(h).length : a);
      out('${'Match'.padRight(mw)} ${'Size'.padLeft(w)}  Gen  Path\n');
      for (final h in hits) {
        out('${label(h).padRight(mw)} ${'${h.size}'.padLeft(w)}  '
            '${'${h.generation}'.padLeft(3)}  '
            '${multi ? '${h.archive}: ' : ''}${h.path}\n');
      }
    }
    return hits.isEmpty ? 1 : 0;
  } on ZxNeedPasswordException {
    err('Error: an encrypted archive needs its password (-p)\n');
    return 2;
  } finally {
    closeAll();
  }
}
