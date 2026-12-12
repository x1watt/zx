// The `zx index` command (zx extension, docs/plan-find.md 3): computes
// the content index of a .zx archive (SHA-1 today), what is missing of
// it, into the archive's database, and shows what is indexed.
//
//   zx index [OPTIONS] ARCHIVE

import '../db/index/content_image.dart' show ZxImageLevel;
import '../db/index/content_index.dart';
import '../db/system/archive_view.dart';
import '../db/zxdb.dart';
import '../host/io.dart';
import 'cli_hints.dart';
import 'globals.dart';
import 'std_stream.dart';

const String zxIndexUsage = '''
zx index: prepare a .zx archive for zx search

Usage: zx index ARCHIVE [-mindex=WHAT] [-mstatus] [-y]

zx index reads the files of the archive once and keeps what it learns
inside the archive, so that zx search can find words inside files and
pictures by how they look. Files already indexed are never read again,
and once an archive has an index, files added later (zx a, zx u) are
indexed by themselves. The archive grows a little; its files are not
rewritten. Without an index, zx search finds file names and exact copies
only.

What to index: -mindex=WHAT (several: separate them with commas)
  (nothing)       text, image and sha1: what most people want
  text            words inside text files (txt, md, html, xml, source
                  code...), so zx search docs.zx antenna looks inside
  image           pictures (JPEG, PNG, GIF, BMP) by how they look: found
                  at any size or format, turned 90 degrees or mirrored.
                  32 bytes a picture
  image:good      also cropped, in a frame, a screenshot of it, turned
                  at any angle. About 2 KB a picture
  image:best      also with text or a logo on top, or inside a collage.
                  About 7 KB a picture and slower: it says the cost and
                  asks before it starts (-y answers yes)
  image:normal    back to plain image: removes good and best
  sha1            the SHA-1 of every file, for zx search -sha1=HEX
  The words "words", "pictures", "good" and "best" work too.

Examples:
  zx index docs.zx                          words, pictures and SHA-1
  zx index docs.zx -mindex=text             words only
  zx index photos.zx -mindex=image:good     pictures, also cropped or framed
  zx index photos.zx -mindex=text,image:good    words and good pictures
  zx index photos.zx -mindex=image:best -y  the most, without asking
  zx index photos.zx -mindex=image:normal   remove good and best again
  zx index photos.zx -mstatus               what is indexed, up to date?
  zx a -mindex photos.zx new/               add files and index them at once
  zx a -mindex=image:good photos.zx new/    the same, with good pictures

Then search, for example:
  zx search docs.zx antenna                 (see zx search -help)

Switches:
  -mindex=WHAT    what to index (above); also written -index=WHAT
  -mstatus        show what is indexed and stop (reads nothing)
  -mreindex       forget the index and make it again from nothing
  -y              yes: do not ask before image:best
  -p{Password}    the password of an encrypted archive: -pSecret
  -bso0           quiet: no progress and no summary
A multi-volume archive (.zx.001...) can not be indexed.
''';

String _size(int b) {
  const u = ['B', 'KiB', 'MiB', 'GiB', 'TiB'];
  var v = b.toDouble();
  var i = 0;
  while (v >= 1024 && i < u.length - 1) {
    v /= 1024;
    i++;
  }
  return i == 0 ? '$b B' : '${v.toStringAsFixed(v < 10 ? 1 : 0)} ${u[i]}';
}

/// The switches, as typed, for suggestions.
const List<String> _known = [
  '-mindex=',
  '-mstatus',
  '-mreindex',
  '-y',
  '-bso0',
  '-help',
];

String _duration(double s) => s < 1
    ? 'under a second'
    : s < 90
        ? '${s.round()} s'
        : s < 5400
            ? '${(s / 60).round()} min'
            : '${(s / 3600).toStringAsFixed(1)} h';

/// Runs `zx index` with [args] (after the word "index"); returns the exit
/// code.
int runIndexCommand(List<String> args, CliIo io) {
  void out(String s) => gStdOut.write(s);
  void err(String s) {
    gStdOut.flush();
    gStdErr.write(s);
  }

  String? archive, password, list;
  var reindex = false, showStatus = false, quiet = false, yes = false;
  for (final a in args) {
    if (a.startsWith('-') && a.length > 1) {
      final body = a.substring(1);
      final eq = body.indexOf('=');
      final o = (eq < 0 ? body : body.substring(0, eq)).toLowerCase();
      final v = eq < 0 ? '' : body.substring(eq + 1);
      if (o.startsWith('p') && eq < 0 && body.length > 1 && o != 'p') {
        password = body.substring(1);
        continue;
      }
      switch (o) {
        case 'mindex' || 'index' || '-index' || '-mindex':
          if (eq < 0 || v.trim().isEmpty) {
            err('-mindex needs to say what to index, for example '
                '-mindex=text or -mindex=image:good\n'
                '(nothing at all indexes text, image and sha1)\n');
            return 1;
          }
          list = v;
        case 'mreindex' || 'reindex' || '-reindex':
          reindex = true;
        case 'mstatus' || 'status' || '-status':
          showStatus = true;
        case 'bso0':
          quiet = true;
        case 'y' || 'yes' || '-yes':
          yes = true;
        case 'h' || 'help' || '-help' || '?':
          out(zxIndexUsage);
          return 0;
        default:
          err(unknownOptionMessage(a, _known, 'zx index -help'));
          return 1;
      }
    } else if (archive == null) {
      archive = a;
    } else {
      err('One archive at a time: $a\n'
          'Index each one: zx index $archive ... then zx index $a ...\n');
      return 1;
    }
  }
  if (archive == null) {
    err('Which archive? For example: zx index docs.zx\n'
        'All switches and examples: zx index -help\n');
    return 1;
  }

  final List<String> ids;
  try {
    ids = ZxContentIndexer.parseIds(list);
  } on ArgumentError catch (e) {
    err('Error: ${e.message}\n'
        'For example: -mindex=text, -mindex=image:good, -mindex=text,image\n');
    return 1;
  }

  final cwd = io.workingDirectory;
  var path = archive;
  if (cwd != null && !File(path).isAbsolute) path = '$cwd/$path';
  if (!File(path).existsSync()) {
    err('Error: no such archive: $archive\n');
    return 1;
  }

  ZxArchiveView? view;
  ZxDatabase? db;
  try {
    view = ZxArchiveView.open(path, password: password);
    if (view == null) {
      err('Error: $archive is not a .zx archive\n'
          'zx index works on .zx archives. To make one from a folder: '
          'zx a -mindex docs.zx docs/\n');
      return 1;
    }
    if (view.reader.volumes.multi) {
      err('Warning: $archive is a multi-volume archive: it has no database, '
          'so it can have no content index.\n'
          'zx search finds files in it by SHA-256 and TLSH only.\n');
      return 1;
    }
    db = ZxDatabase.open(path, password: password, readOnly: showStatus);

    if (showStatus) {
      final st = ZxContentIndexer.status(db.readSnapshot());
      final latest = ZxContentIndexer.contentGeneration(view);
      for (final id in zxExtractors.keys) {
        final s = st[id];
        // the image levels are named only when there
        if (s == null && id.startsWith('image-')) continue;
        if (s == null) {
          out('$id: not indexed\n');
        } else {
          final cur = s.version == zxExtractors[id]!().version;
          final upTo = s.generation >= latest
              ? 'up to date'
              : s.generation == 0
                  ? 'incomplete'
                  : 'up to generation ${s.generation} of $latest';
          out('$id: ${s.files} files, ${_size(s.bytes)} read, $upTo'
              '${s.failed > 0 ? ', ${s.failed} failed' : ''}'
              '${cur ? '' : ' (an older version: run zx index again)'}\n');
        }
      }
      return 0;
    }

    final dropped = ZxContentIndexer.dropAbove(db, list);
    if (dropped.isNotEmpty && !quiet) {
      out('Dropped ${dropped.join(', ')} (the space is freed at the next '
          'compaction)\n');
    }
    final extractors = [for (final id in ids) zxExtractors[id]!()];
    // the level best costs: say how much before it starts
    final best = ZxImageLevel.best.id;
    if (ids.contains(best) &&
        (reindex || ZxContentIndexer.status(db.readSnapshot())[best] == null)) {
      final (n, bytes) = ZxContentIndexer.wanted(view, zxExtractors[best]!());
      final estimate = 'image:best reads $n pictures (${_size(bytes)}): '
          'about ${_size(n * 7400)} more in the archive and '
          '${_duration(n * 0.12)} to index; a search by picture then takes '
          '${_duration(n * 0.0008)} more.\n';
      if (!yes) {
        if (!io.stdinIsTerminal) {
          err('${estimate}Add -y to index image:best.\n');
          return 1;
        }
        out('${estimate}Go on? (y/N) ');
        gStdOut.flush();
        final a = StdInStream(io.stdinStream).scanAStringUntilNewLine();
        final answer =
            a == null ? '' : String.fromCharCodes(a).trim().toLowerCase();
        if (answer != 'y' && answer != 'yes') {
          out('Not indexed.\n');
          return 1;
        }
      } else if (!quiet) {
        out(estimate);
      }
    }
    final terminal = io.stderrIsTerminal && !quiet;
    var lastShown = 0;
    final t0 = DateTime.now();
    final r = ZxContentIndexer.run(db, view, extractors, reindex: reindex,
        onProgress: (p) {
      if (!terminal) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - lastShown < 200 && p.files < p.totalFiles) return;
      lastShown = now;
      gStdErr.write('\r${p.files}/${p.totalFiles} files, '
          '${_size(p.bytes)} of ${_size(p.totalBytes)}\x1b[K');
      gStdErr.flush();
    });
    if (terminal) gStdErr.write('\r\x1b[K');
    for (final e in r.errors) {
      err('Error: $e\n');
    }
    if (!quiet) {
      final secs = DateTime.now().difference(t0).inMilliseconds / 1000;
      out('Indexed ${ids.join(', ')}: ${r.files} files, ${_size(r.bytes)} '
          'read in ${secs.toStringAsFixed(1)} s'
          '${r.known > 0 ? ', ${r.known} already indexed' : ''}'
          '${r.failed > 0 ? ', ${r.failed} failed' : ''}\n');
      if (io.stdoutIsTerminal) {
        out('Search it: zx search $archive WORDS, or zx search $archive '
            'FILE to find a file (zx search -help)\n');
      }
    }
    return r.failed > 0 ? 2 : 0;
  } on ZxDbException catch (e) {
    err('Error: ${e.message}\n');
    return 1;
  } on FileSystemException catch (e) {
    err('Error: ${e.message}\n');
    return 1;
  } finally {
    db?.close();
    view?.close();
  }
}
