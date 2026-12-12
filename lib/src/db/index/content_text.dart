// The text inside the files of a .zx archive, searchable (docs/plan-find.md
// 4): the `text` extractor turns a file's bytes into words, and
// [ZxContentText] keeps them in a full-text index with the position of
// every word, so phrases ("digital voice") find words next to each other,
// in order. One document per content (SHA-256); the text itself is not
// stored, only its words and their positions.
//
// Trees (in the database's transaction):
//   zx_text_post   key (term TEXT, first doc INT), value: the postings
//                  of the term in documents from that one on, each as
//                  varints: doc minus the previous one (0 first), tf, the
//                  tf positions as differences. One key per term and
//                  batch, not per term and document.
//   zx_text_docs   key sha256, value record [doc]
//   zx_text_ids    key (doc INT), value record [sha256, length]
//   zx_text_stats  key ('N') [documents], ('len') [total length],
//                  ('next') [the next doc number]
// A document is numbered once (doc), so a posting carries a few bytes
// for it, not the 32 of a SHA-256. A content's text never changes (it is
// named by its SHA-256), so documents are only added: a new version of
// the extractor clears the index and builds it again (ZxExtractor.reset),
// which spares a list of each document's terms (about a third of the
// index).
//
// Query language (as the metadata index's, with phrases): words are
// ANDed (AND may be written); `a OR b`; `-word` or `NOT word` excludes; `word*` is a prefix; `"a b c"` is a
// phrase (its last word may end with *). Ranked by BM25 (k1 1.2, b 0.75).

import 'dart:convert';
import 'dart:typed_data';

import '../fts_text.dart';
import '../keycodec.dart';
import '../record.dart';
import '../storage_api.dart';
import 'content_index.dart';

const String _postTree = 'zx_text_post';
const String _docsTree = 'zx_text_docs';
const String _statsTree = 'zx_text_stats';
const String _idsTree = 'zx_text_ids';

/// Words longer than this are left out (hashes, base64 runs).
const int _maxWord = 40;

/// At most this many terms a prefix (word*) expands to.
const int _maxExpansion = 500;

void _varint(BytesBuilder b, int v) {
  while (v >= 0x80) {
    b.addByte((v & 0x7f) | 0x80);
    v >>= 7;
  }
  b.addByte(v);
}

/// The postings in one value of zx_text_post whose first doc is
/// [first]: doc -> positions.
void _decodePostings(Uint8List v, int first, void Function(int, List<int>) f) {
  var p = 0;
  int next() {
    var r = 0, shift = 0;
    while (true) {
      final c = v[p++];
      r |= (c & 0x7f) << shift;
      if (c < 0x80) return r;
      shift += 7;
    }
  }

  var doc = first;
  while (p < v.length) {
    doc += next();
    final tf = next();
    final pos = List<int>.filled(tf, 0);
    var last = 0;
    for (var i = 0; i < tf; i++) {
      last += next();
      pos[i] = last;
    }
    f(doc, pos);
  }
}

/// One hit of [ZxContentText.search].
class ZxTextMatch {
  final Uint8List sha256;
  final double score;
  const ZxTextMatch(this.sha256, this.score);
}

class _Atom {
  final List<String> words; // one word, or a phrase
  final bool prefix; // the last word is a prefix
  _Atom(this.words, this.prefix);
}

class _Clause {
  final bool negated;
  final List<_Atom> atoms; // alternatives (OR)
  _Clause(this.negated, this.atoms);
}

/// The postings of documents being indexed, written one key per term.
class ZxTextBatch {
  /// Bytes of postings kept before they are written.
  static const int maxSize = 16 << 20;

  final Map<String, (int, int, BytesBuilder)> _terms = {};
  int _size = 0;

  void _add(String term, int doc, List<int> pos) {
    final e = _terms[term];
    final BytesBuilder b;
    if (e == null) {
      b = BytesBuilder(copy: false);
      _varint(b, 0);
    } else {
      b = e.$3;
      _varint(b, doc - e.$2);
    }
    final before = b.length;
    _varint(b, pos.length);
    var last = 0;
    for (final p in pos) {
      _varint(b, p - last);
      last = p;
    }
    _size += b.length - before + (e == null ? term.length + 32 : 2);
    _terms[term] = (e?.$1 ?? doc, doc, b);
  }

  /// Writes the kept postings in [t].
  void flush(ZxWriteTxn t) {
    if (_terms.isEmpty) return;
    final post = t.tree(_postTree) ?? t.createTree(_postTree);
    for (final e in _terms.entries) {
      post.put(encodeKey([e.key, e.value.$1]), e.value.$3.takeBytes());
    }
    _terms.clear();
    _size = 0;
  }
}

abstract final class ZxContentText {
  static int _stat(ZxTree? t, String k) {
    final v = t?.get(encodeKey([k]));
    if (v == null) return 0;
    final r = decodeRecord(v);
    return r.isEmpty ? 0 : r.first as int;
  }

  static void _addStat(ZxWritableTree t, String k, int d) =>
      t.put(encodeKey([k]), encodeRecord([_stat(t, k) + d]));

  /// Whether [s] has a text index.
  static bool exists(ZxSnapshot s) => s.tree(_docsTree) != null;

  /// Documents in the index.
  static int documents(ZxSnapshot s) => _stat(s.tree(_statsTree), 'N');

  /// Indexes [words] (in order) as the text of content [sha256] into
  /// [batch] (written by [ZxTextBatch.flush]); a content already indexed is
  /// kept as it is.
  static void put(
      ZxWriteTxn t, ZxTextBatch batch, Uint8List sha256, List<String> words) {
    final docs = t.tree(_docsTree) ?? t.createTree(_docsTree);
    if (docs.get(sha256) != null) return;
    final ids = t.tree(_idsTree) ?? t.createTree(_idsTree);
    final stats = t.tree(_statsTree) ?? t.createTree(_statsTree);
    final doc = _stat(stats, 'next');
    _addStat(stats, 'next', 1);
    final at = <String, List<int>>{};
    for (var i = 0; i < words.length; i++) {
      (at[words[i]] ??= []).add(i);
    }
    for (final e in at.entries) {
      batch._add(e.key, doc, e.value);
    }
    docs.put(sha256, encodeRecord([doc]));
    ids.put(encodeKey([doc]), encodeRecord([sha256, words.length]));
    _addStat(stats, 'N', 1);
    _addStat(stats, 'len', words.length);
    if (batch._size > ZxTextBatch.maxSize) batch.flush(t);
  }

  /// Deletes the whole index.
  static void clear(ZxWriteTxn t) {
    for (final n in [_postTree, _docsTree, _idsTree, _statsTree]) {
      if (t.tree(n) != null) t.dropTree(n);
    }
  }

  // ---- query

  static List<_Clause> _parse(String q) {
    final out = <_Clause>[];
    final re = RegExp(r'(-?)"([^"]*)"(\*?)|(\S+)');
    var orNext = false, notNext = false;
    for (final m in re.allMatches(q)) {
      _Atom? atom;
      var neg = notNext;
      notNext = false;
      if (m[2] != null) {
        neg = neg || m[1] == '-';
        final raw = m[2]!.trimRight();
        final star = m[3] == '*' || raw.endsWith('*');
        final words = ftsTokenize(raw, maxLength: _maxWord);
        if (words.isEmpty) continue;
        atom = _Atom(words, star);
      } else {
        var w = m[4]!;
        if (w == 'OR') {
          orNext = out.isNotEmpty;
          continue;
        }
        if (w == 'AND') continue; // words are ANDed anyway
        if (w == 'NOT') {
          notNext = true; // NOT word: as -word
          continue;
        }
        if (w.startsWith('-') && w.length > 1) {
          neg = true;
          w = w.substring(1);
        }
        final star = w.endsWith('*');
        final words = ftsTokenize(w, maxLength: _maxWord);
        if (words.isEmpty) continue;
        // "e-mail" is the phrase "e mail"
        atom = _Atom(words, star);
      }
      if (orNext && !neg && !out.last.negated) {
        out.last.atoms.add(atom);
      } else {
        out.add(_Clause(neg, [atom]));
      }
      orNext = false;
    }
    return out;
  }

  /// Whether the words [tokens] (in order, as ftsTokenize gives them)
  /// match [query]: a file name against the words looked for.
  static bool matches(String query, List<String> tokens) {
    final clauses = _parse(query);
    if (clauses.where((c) => !c.negated).isEmpty) return false;
    bool atom(_Atom a) {
      final n = a.words.length;
      for (var i = 0; i + n <= tokens.length; i++) {
        var ok = true;
        for (var k = 0; k < n && ok; k++) {
          final t = tokens[i + k], w = a.words[k];
          ok = a.prefix && k == n - 1 ? t.startsWith(w) : t == w;
        }
        if (ok) return true;
      }
      return false;
    }

    for (final c in clauses) {
      if (c.atoms.any(atom) == c.negated) return false;
    }
    return true;
  }

  /// The postings of [word] (or of every term starting with it): doc ->
  /// positions (sorted).
  static Map<int, List<int>> _postings(ZxTree post, String word,
      {bool prefix = false}) {
    final (from, to) = ftsTermRange(const [], word, prefix: prefix);
    final out = <int, List<int>>{};
    final c = post.scan(from: from, to: to);
    var terms = 0;
    String? lastTerm;
    try {
      while (c.moveNext()) {
        final k = decodeKey(c.key);
        final term = k[0] as String;
        if (term != lastTerm) {
          lastTerm = term;
          if (++terms > _maxExpansion) break;
        }
        _decodePostings(c.value, k[1] as int, (doc, pos) {
          final l = out[doc];
          if (l == null) {
            out[doc] = pos;
          } else {
            l.addAll(pos);
            l.sort();
          }
        });
      }
    } finally {
      c.close();
    }
    return out;
  }

  /// Documents of [a] with how often it occurs in each.
  static Map<int, int> _atomHits(ZxTree post, _Atom a) {
    final n = a.words.length;
    final first = _postings(post, a.words[0], prefix: a.prefix && n == 1);
    if (n == 1) return {for (final e in first.entries) e.key: e.value.length};
    final lists = <Map<int, List<int>>>[first];
    for (var i = 1; i < n; i++) {
      lists.add(_postings(post, a.words[i], prefix: a.prefix && i == n - 1));
    }
    final out = <int, int>{};
    for (final doc in first.keys) {
      if (!lists.every((l) => l.containsKey(doc))) continue;
      final sets = [for (final l in lists.skip(1)) l[doc]!.toSet()];
      var count = 0;
      for (final p in first[doc]!) {
        var ok = true;
        for (var i = 0; i < sets.length && ok; i++) {
          ok = sets[i].contains(p + i + 1);
        }
        if (ok) count++;
      }
      if (count > 0) out[doc] = count;
    }
    return out;
  }

  /// The [n] best contents for [query], best first.
  static List<ZxTextMatch> search(ZxSnapshot s, String query, {int n = 20}) {
    final post = s.tree(_postTree), ids = s.tree(_idsTree);
    if (post == null || ids == null || n <= 0) return const [];
    final clauses = _parse(query);
    if (clauses.where((c) => !c.negated).isEmpty) return const [];
    final stats = s.tree(_statsTree);
    final total = _stat(stats, 'N');
    final avg = total == 0 ? 1.0 : _stat(stats, 'len') / total;
    final info = <int, List<Object?>>{};
    List<Object?> infoOf(int doc) => info.putIfAbsent(doc, () {
          final v = ids.get(encodeKey([doc]));
          return v == null ? [Uint8List(32), 0] : decodeRecord(v);
        });

    Map<int, double>? result;
    final excluded = <int>{};
    for (final c in clauses) {
      final scores = <int, double>{};
      for (final a in c.atoms) {
        final hits = _atomHits(post, a);
        final idf = ftsIdfPositive(total, hits.length);
        for (final e in hits.entries) {
          final sc = ftsBm25(idf, e.value, infoOf(e.key)[1] as int, avg);
          scores[e.key] = (scores[e.key] ?? 0) + sc;
        }
      }
      if (c.negated) {
        excluded.addAll(scores.keys);
        continue;
      }
      final r = result;
      if (r == null) {
        result = scores;
      } else {
        r.removeWhere((k, _) => !scores.containsKey(k));
        for (final k in r.keys.toList()) {
          r[k] = r[k]! + scores[k]!;
        }
      }
    }
    final r = result ?? {};
    r.removeWhere((k, _) => excluded.contains(k));
    final list = r.entries.toList()
      ..sort((a, b) {
        final c = b.value.compareTo(a.value);
        return c != 0 ? c : a.key.compareTo(b.key);
      });
    return [
      for (final e in list.take(n))
        ZxTextMatch(infoOf(e.key)[0] as Uint8List, e.value)
    ];
  }
}

// ---------------------------------------------------------------------------
// the extractor

/// Extensions of files that are never text: not read for the text index.
const Set<String> _binaryExt = {
  'jpg', 'jpeg', 'png', 'gif', 'bmp', 'webp', 'heic', 'heif', 'avif', 'tif',
  'tiff', 'ico', 'psd', 'raw', 'cr2', 'nef', 'dng', //
  'mp3', 'flac', 'ogg', 'opus', 'wav', 'aac', 'm4a', 'wma', //
  'mp4', 'mkv', 'avi', 'mov', 'webm', 'wmv', 'flv', 'm4v', 'mpg', 'mpeg',
  'zip', '7z', 'rar', 'gz', 'tgz', 'bz2', 'xz', 'zst', 'lz4', 'zx', 'zpaq',
  'tar', 'iso', 'img', 'dmg', 'cab', 'arj', 'lzh', //
  'exe', 'dll', 'so', 'dylib', 'o', 'a', 'class', 'jar', 'apk', 'wasm',
  'pyc', 'bin', 'dat', 'db', 'sqlite', 'ttf', 'otf', 'woff', 'woff2',
};

/// Extensions read as markup: tags are removed, entities decoded.
const Set<String> _markupExt = {
  'html',
  'htm',
  'xhtml',
  'xml',
  'svg',
  'rss',
  'atom',
  'opf',
  'ncx',
};

/// The words of text files: UTF-8 (the default), UTF-16 with a BOM, or
/// Latin-1 when the bytes are not UTF-8; HTML and XML lose their tags. A
/// file with NUL bytes in its start, or mostly control characters, is not
/// text. At most [maxBytes] of each file are read (1 MiB by default).
class ZxTextExtractor extends ZxExtractor {
  final int maxBytes;
  ZxTextExtractor({this.maxBytes = 1 << 20});

  Uint8List? _sha;
  String _path = '';
  final BytesBuilder _buf = BytesBuilder(copy: true);
  bool _binary = false;
  final ZxTextBatch _batch = ZxTextBatch();

  @override
  String get id => 'text';
  @override
  int get version => 1;

  static String _ext(String path) {
    final slash = path.lastIndexOf('/');
    final dot = path.lastIndexOf('.');
    return dot > slash ? path.substring(dot + 1).toLowerCase() : '';
  }

  @override
  bool wants(String path, int size) =>
      size > 0 && !_binaryExt.contains(_ext(path));

  @override
  void begin(Uint8List sha256, String path, int size) {
    _sha = sha256;
    _path = path;
    _buf.clear();
    _binary = false;
  }

  @override
  bool add(Uint8List data, int start, int end) {
    if (_binary) return false;
    final room = maxBytes - _buf.length;
    final take = end - start < room ? end - start : room;
    if (take > 0) _buf.add(Uint8List.sublistView(data, start, start + take));
    if (_buf.length - take == 0 && looksBinary(_buf.toBytes())) {
      _binary = true;
      return false;
    }
    return _buf.length < maxBytes;
  }

  /// Whether the start of a file is not text.
  static bool looksBinary(Uint8List b) {
    final n = b.length < 8192 ? b.length : 8192;
    if (n >= 2 &&
        ((b[0] == 0xff && b[1] == 0xfe) || (b[0] == 0xfe && b[1] == 0xff))) {
      return false; // UTF-16 with a BOM
    }
    var control = 0;
    for (var i = 0; i < n; i++) {
      final c = b[i];
      if (c == 0) return true;
      if (c < 9 || (c > 13 && c < 32)) control++;
    }
    return n > 0 && control * 10 > n;
  }

  /// The text of [b], decoded as described in the class.
  static String decode(Uint8List b) {
    if (b.length >= 3 && b[0] == 0xef && b[1] == 0xbb && b[2] == 0xbf) {
      return utf8.decode(Uint8List.sublistView(b, 3), allowMalformed: true);
    }
    if (b.length >= 2 &&
        ((b[0] == 0xff && b[1] == 0xfe) || (b[0] == 0xfe && b[1] == 0xff))) {
      final le = b[0] == 0xff;
      final units = <int>[];
      for (var i = 2; i + 1 < b.length; i += 2) {
        units.add(le ? b[i] | b[i + 1] << 8 : b[i] << 8 | b[i + 1]);
      }
      return String.fromCharCodes(units);
    }
    try {
      return utf8.decode(b);
    } on FormatException catch (e) {
      // a cut multi-byte character at the end is still UTF-8
      final off = e.offset;
      if (off != null && off >= b.length - 3) {
        return utf8.decode(b, allowMalformed: true);
      }
      return latin1.decode(b);
    }
  }

  static final RegExp _tags = RegExp(
      r'<script[\s\S]*?</script>|<style[\s\S]*?</style>|<!--[\s\S]*?-->|<[^>]*>',
      caseSensitive: false);
  static final RegExp _entity =
      RegExp(r'&(#x[0-9a-f]+|#[0-9]+|[a-z]+);', caseSensitive: false);
  // the Latin-1 entities, U+00A0 (nbsp) to U+00FF (yuml), in order
  static const String _latin1Names =
      'nbsp iexcl cent pound curren yen brvbar sect uml copy ordf '
      'laquo not shy reg macr deg plusmn sup2 sup3 acute micro '
      'para middot cedil sup1 ordm raquo frac14 frac12 frac34 '
      'iquest Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil '
      'Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml ETH '
      'Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave '
      'Uacute Ucirc Uuml Yacute THORN szlig agrave aacute acirc '
      'atilde auml aring aelig ccedil egrave eacute ecirc euml '
      'igrave iacute icirc iuml eth ntilde ograve oacute ocirc '
      'otilde ouml divide oslash ugrave uacute ucirc uuml yacute '
      'thorn yuml ';
  static final Map<String, String> _named = {
    'amp': '&', 'lt': '<', 'gt': '>', 'quot': '"', 'apos': "'", //
    'ndash': '-', 'mdash': '-', 'hellip': '...', 'euro': '€',
    'lsquo': "'", 'rsquo': "'", 'ldquo': '"', 'rdquo': '"',
    for (final (i, n) in _latin1Names.trim().split(' ').indexed)
      n: String.fromCharCode(0xa0 + i),
  };

  /// [text] without markup: tags (and scripts, styles, comments) become
  /// spaces, entities their characters.
  static String stripMarkup(String text) =>
      text.replaceAll(_tags, ' ').replaceAllMapped(_entity, (m) {
        final e = m[1]!;
        final el = e.toLowerCase();
        if (el.startsWith('#x')) {
          final c = int.tryParse(e.substring(2), radix: 16);
          return c == null || c > 0x10ffff ? ' ' : String.fromCharCode(c);
        }
        if (e.startsWith('#')) {
          final c = int.tryParse(e.substring(1));
          return c == null || c > 0x10ffff ? ' ' : String.fromCharCode(c);
        }
        return _named[e] ?? _named[el] ?? ' ';
      });

  /// The words of a file's start [b] at [path] (empty when it is not text).
  static List<String> wordsOf(Uint8List b, String path) {
    if (b.isEmpty || looksBinary(b)) return const [];
    var text = decode(b);
    final ext = _ext(path);
    if (_markupExt.contains(ext) ||
        (ext.isEmpty && text.trimLeft().startsWith('<'))) {
      text = stripMarkup(text);
    }
    return ftsTokenize(text, maxLength: _maxWord);
  }

  @override
  void finish(ZxIndexSink sink) {
    final words = _binary ? const <String>[] : wordsOf(_buf.toBytes(), _path);
    _buf.clear();
    if (words.isNotEmpty) ZxContentText.put(sink.txn, _batch, _sha!, words);
  }

  @override
  void flush(ZxIndexSink sink) => _batch.flush(sink.txn);

  @override
  void reset(ZxWriteTxn t) => ZxContentText.clear(t);
}
