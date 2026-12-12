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
import 'globals.dart';
import 'std_stream.dart';

const String zxIndexUsage = '''
Usage: zx index [OPTIONS] ARCHIVE
Computes the content index of a .zx archive into its database, so that
zx search finds files by it. Only what is missing is read: content
already indexed is never read again, and an interrupted run keeps what it
saved. The data of the archive is not rewritten; each batch is a small
generation. Nothing is indexed unless asked: the index makes the archive
larger. A multi-volume archive has no database and no index.
OPTIONS:
   -mindex=LIST   what to index, comma separated (default all: sha1,
                  text, image):
                    sha1   the SHA-1 of every file
                    text   the words of text files (UTF-8/16, Latin-1,
                           HTML, XML; the first MiB), to search words
                    image  how pictures look (JPEG, PNG, GIF, BMP), to
                           find a picture at any size or format, turned
                           by 90 degrees or mirrored (32 bytes a picture)
                    image:good  also cropped (up to about a quarter cut
                           away), in a frame or a screenshot, turned at
                           any angle (about 2 KB a picture)
                    image:best  also with text on top or inside a collage
                           (about 7 KB a picture, slower to index and to
                           search; asks first, see -y)
                    image:normal  only the first: drops good and best
   -mreindex      index again from nothing
   -y             index image:best without asking
   -mstatus       show what is indexed, read nothing
   -p{Password}   password of an encrypted archive
   -bso0          no progress or summary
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
        case 'mindex':
          list = v;
        case 'mreindex':
          reindex = true;
        case 'mstatus':
          showStatus = true;
        case 'bso0':
          quiet = true;
        case 'y':
          yes = true;
        case 'h' || 'help' || '-help':
          out(zxIndexUsage);
          return 0;
        default:
          err('Unknown option: $a\n$zxIndexUsage');
          return 1;
      }
    } else if (archive == null) {
      archive = a;
    } else {
      err('Only one archive: $a\n');
      return 1;
    }
  }
  if (archive == null) {
    err(zxIndexUsage);
    return 1;
  }

  final List<String> ids;
  try {
    ids = ZxContentIndexer.parseIds(list);
  } on ArgumentError catch (e) {
    err('Error: ${e.message}\n');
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
      err('Error: $archive is not a .zx archive\n');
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
