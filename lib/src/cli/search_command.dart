// The `zx search` command (zx extension, docs/plan-find.md 6): finds
// files in .zx archives by what they are: SHA-256 (always), SHA-1 (with
// the content index, zx index), similar bytes (TLSH, always), or a file
// on disk (all of these at once).
//
//   zx search [OPTIONS] ARCHIVE... [FILE]

import 'dart:convert';
import 'dart:typed_data';

import '../db/index/content_image.dart';
import '../db/index/content_search.dart';
import '../db/system/archive_view.dart';
import '../db/system/sys_vtab.dart';
import '../format/zx/zx_reader.dart' show ZxNeedPasswordException;
import '../host/io.dart';
import '../io/streams.dart';
import '../util/tlsh.dart';
import 'cli_hints.dart';
import 'globals.dart';
import 'std_stream.dart';

const String zxSearchUsage = '''
zx search: find files in .zx archives

Usage: zx search ARCHIVE WORDS...    files with these words
       zx search ARCHIVE FILE        this file: its copies, the same
                                     picture, files that look like it

Type the words as in a web search:
  radio antenna        files with both words (in any order, anywhere)
  "digital voice"      these words together, in this order
  radio OR antenna     files with either word
  radio NOT antenna    radio, but not antenna
  ante*                words that start with ante: antenna, antennas...
Big or small letters and accents do not matter: informacao finds
informação. Words are looked for in file names, and inside the files
once the archive is indexed (zx index ARCHIVE).

Examples:
  zx search docs.zx antenna                 a word
  zx search docs.zx radio antenna           both words
  zx search docs.zx "digital voice"         a phrase
  zx search docs.zx dipole OR yagi          either one
  zx search docs.zx radio NOT antenna       leave antenna out
  zx search docs.zx report*                 report, reports, reporting...
  zx search docs.zx "radio log" 2026        a phrase and a word
  zx search photos.zx holiday.jpg           this picture, even resized,
                                            turned or in another format
  zx search backup.zx contract.pdf          is this file in the backup?
  zx search 2025.zx 2026.zx antenna         several archives at once
  zx search photos.zx cat.jpg -json         one result per line, for scripts

The first time, index the archive so the search can look inside files
and compare pictures (once; it then stays up to date by itself):
  zx index docs.zx                          words, pictures and SHA-1
  zx index photos.zx -mindex=image:good     pictures also cropped or framed
  (see zx index -help)

The Match column says how each file was found:
  name               its name has the words
  text               the words are inside it
  sha256             the same file, byte for byte
  image 12           the same picture (12 of 256 bits differ; up to 31 is
                     the same picture)
  image turned       the same picture turned by 90 or 180 degrees
  image mirrored     the same picture mirrored
  image points 40    the picture cropped, framed or edited (40 points agree;
                     needs image:good or image:best)
  tlsh 35            not the same, but similar bytes (35: the lower, the
                     closer)

Switches:
  -n=N               show at most N files of each kind (default 20)
  -json              one JSON object per line instead of a table
  -sha256=HEX        the file with this SHA-256 (64 hex digits)
  -sha1=HEX          the file with this SHA-1 (needs zx index)
  -like=FILE         files with bytes similar to FILE (or -like=T1... a
                     TLSH digest)
  -file=FILE         look for FILE even when its name ends with .zx
  -mmaxdist=N        how different similar files may be (TLSH, default 100)
  -mversion=G        search the archive as it was: a generation number
                     (-mversion=3) or a date (-mversion=2026-09-01)
  -p{Password}       the password of encrypted archives: -pSecret
Exit code: 0 something was found, 1 nothing, 2 an error.
''';

/// The switches, as typed, for suggestions.
const List<String> _known = [
  '-n=',
  '-json',
  '-sha256=',
  '-sha1=',
  '-like=',
  '-file=',
  '-mmaxdist=',
  '-mversion=',
  '-help',
];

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

/// The query of a file on disk: its hashes, read once, and its picture.
ZxSearchQuery _queryOfFile(String path, {bool picture = true}) =>
    ZxSearchQuery.ofContent((update) {
      final s = openInputFile(path);
      try {
        final buf = Uint8List(1 << 20);
        while (true) {
          final n = s.read(buf, 0, buf.length);
          if (n <= 0) break;
          update(buf, n);
        }
      } finally {
        s.close();
      }
    }, () {
      if (!picture) return null;
      final f = File(path);
      return f.lengthSync() <= ZxImageExtractor.maxBytes
          ? f.readAsBytesSync()
          : null;
    });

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
        case 'h' || 'help' || '-help' || '?':
          out(zxSearchUsage);
          return 0;
        default:
          final near = closestWord(eq < 0 ? a : a.substring(0, eq + 2), _known);
          if (o.startsWith('p') && eq < 0 && near == null) {
            password = body.substring(1);
            continue;
          }
          if (near == null &&
              eq < 0 &&
              RegExp(r'^-\p{L}', unicode: true).hasMatch(a)) {
            err('Unknown option: $a\n'
                'To leave out files with a word, write NOT before it: '
                'zx search ARCHIVE ... NOT ${a.substring(1)}\n'
                'All switches and examples: zx search -help\n');
            return 2;
          }
          err(unknownOptionMessage(a, _known, 'zx search -help'));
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
      final named = positional.where((p) => p.toLowerCase().endsWith('.zx'));
      err(named.isNotEmpty
          ? 'Error: no such archive: ${named.first}\n'
          : positional.isEmpty
              ? 'What to search? Put the archive first, then the words or '
                  'a file:\n'
                  '  zx search docs.zx antenna\n'
                  '  zx search photos.zx holiday.jpg\n'
                  'All switches and examples: zx search -help\n'
              : 'Error: no .zx archive given: the archive comes first, as in\n'
                  '  zx search docs.zx ${positional.join(' ')}\n');
      return 2;
    }

    final q = ZxSearchQuery(words: textQuery);
    final notes = <String>[];
    if (sha256Hex != null) {
      q.sha256 = _hex(sha256Hex, 32);
      if (q.sha256 == null) {
        err('Error: -sha256 needs 64 hex digits\n');
        return 2;
      }
    }
    if (sha1Hex != null) {
      q.sha1 = _hex(sha1Hex, 20);
      q.sha1Asked = true;
      if (q.sha1 == null) {
        err('Error: -sha1 needs 40 hex digits\n');
        return 2;
      }
    }
    if (like != null) {
      if (TlshDigest.parse(like) != null) {
        q.tlsh = like;
      } else if (File(abs(like)).existsSync()) {
        q.tlsh = _queryOfFile(abs(like), picture: false).tlsh;
        if (q.tlsh == null) {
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
      final fq = _queryOfFile(abs(f));
      q.sha256 ??= fq.sha256;
      q.sha1 ??= fq.sha1;
      q.tlsh ??= fq.tlsh;
      q.image = fq.image;
      q.picture = fq.picture;
      if (fq.plainPicture) {
        notes.add('$f is too plain a picture to look for by how it looks');
      }
    }
    if (q.isEmpty) {
      final a = archives.first.$1;
      err('What to look for in $a? Type words or a file after it:\n'
          '  zx search $a antenna\n'
          '  zx search $a "digital voice"\n'
          '  zx search $a holiday.jpg\n'
          'All switches and examples: zx search -help\n');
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
      final ZxSearchResult r;
      try {
        r = zxSearchArchive(view, abs(name), q,
            password: password, asOf: asOf, n: n, maxDistance: maxDist);
      } on ZxNeedPasswordException {
        rethrow;
      } on Object catch (e) {
        err('Error: $name: $e\n');
        return 2;
      }
      // the tip for image:good only when the picture was not found at all
      final found = r.hits.isNotEmpty;
      for (final h in r.hits) {
        hits.add(_Hit(
            name, h.path, h.size, h.generation, h.match.label, h.distance));
      }
      for (final note in r.notes) {
        notes.add(switch (note) {
          ZxSearchNote.multiVolume =>
            '$name: a multi-volume archive has no index: only names, '
                'SHA-256 and similar bytes were searched',
          ZxSearchNote.noSha1Index => '$name has no SHA-1 index yet. '
              'Make it once with: zx index $name -mindex=sha1',
          ZxSearchNote.noTextIndex =>
            'only file names were searched in $name. To search inside '
                'the files too, index it once: zx index $name',
          ZxSearchNote.noImageIndex =>
            'pictures were not compared: $name has no image index yet. '
                'Make it once with: zx index $name -mindex=image',
          ZxSearchNote.noImagePoints => found
              ? ''
              : 'only whole pictures were compared in $name. To also find '
                  'this picture cropped, framed or edited: '
                  'zx index $name -mindex=image:good',
          ZxSearchNote.plainPicture => '',
        });
      }
    }
    notes.removeWhere((x) => x.isEmpty);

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
              if (h.distance != null)
                h.match == ZxMatch.imagePart.label ? 'points' : 'distance':
                    h.distance,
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
    if (hits.isEmpty && !json) err('Nothing found.\n');
    return hits.isEmpty ? 1 : 0;
  } on ZxNeedPasswordException {
    err('Error: an encrypted archive needs its password (-p)\n');
    return 2;
  } finally {
    closeAll();
  }
}
