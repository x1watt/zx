// The state of the archive view: the open archive, the current folder with
// its history, the sort order, the quick filter and the selection. The
// listing itself lives in ZxArchive (read in a background isolate); this
// class only derives the rows of one folder from it.

import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:zx/zx_client.dart';

enum SortColumn {
  name,
  size,
  packed,
  ratio,
  modified,
  method,
  encrypted,
  crc,

  /// How a search found the file; ascending is the search's own ranking.
  found,
}

class FolderStats {
  int files = 0;
  int size = 0;
  int packed = 0;
}

/// The formats whose items are images (firmware sections, partitions,
/// volumes): their files get the image icon.
const kContainerFormats = {'Pak', 'UImage', 'Ubi', 'MBR', 'GPT'};

class ArchiveModel extends ChangeNotifier {
  ZxArchive _archive;

  /// The level this nested archive was opened from (see
  /// ZxArchive.openNested), null for an archive file.
  final ArchiveModel? parent;

  /// The item of [parent] that was opened as this level.
  final ZxItem? entry;

  /// Archives opened on the way to this one and shown as the same level
  /// (a UBI image with one UBIFS volume shows the files of the volume);
  /// closed with it.
  final List<ZxArchive> passed;

  /// The versions of a journaling archive (zpaq), all of them even when
  /// an older one is shown (read again after a change of the archive).
  List<ZxVersion> allVersions;
  String _dir = '';
  final List<String> _back = [];
  final List<String> _forward = [];
  final Set<String> _selection = {};
  late final Set<String> _selectionView = UnmodifiableSetView(_selection);
  String? _anchor;
  SortColumn _sortColumn = SortColumn.name;
  bool _ascending = true;
  String _filter = '';
  List<ZxItem>? _rows;
  Map<String, int> _rowIndex = const {};
  final Map<String, int> _selectedSizes = {};
  int? _rowsSize;
  int _selectedSize = 0;
  Map<String, ZxItem>? _itemByPath;
  Map<String, List<ZxItem>>? _foldersByPath;
  Map<String, FolderStats>? _folderStats;

  /// Bumped when the archive changes on disk (for the views that cache).
  int generation = 0;

  // ---- search by content (.zx) ----

  List<(ZxItem, ZxSearchHit)>? _found;
  Map<String, ZxSearchHit> _hitOf = const {};
  Map<String, int> _rank = const {};

  /// The sort of the folder, back when the search is closed.
  (SortColumn, bool)? _sortBeforeSearch;
  Set<ZxSearchNote> _foundNotes = const {};
  String _foundFor = '';
  bool _searching = false;

  /// The list shows the results of a search, not a folder.
  bool get inSearch => _found != null;

  /// A search is running.
  bool get searching => _searching;

  /// What the search shown was for (the words, or the file's name).
  String get foundFor => _foundFor;

  /// What the search shown could not do (no index of a kind).
  Set<ZxSearchNote> get foundNotes => _foundNotes;

  /// How [path] was found by the search shown, or null.
  ZxSearchHit? hitOf(String path) => _hitOf[path];

  void startSearch(String what) {
    _searching = true;
    _foundFor = what;
    notifyListeners();
  }

  /// Shows [r] (for [what]) in place of the folder.
  void showFound(String what, ZxSearchResult r) {
    final l = <(ZxItem, ZxSearchHit)>[];
    for (final h in r.hits) {
      final i = item(h.path);
      if (i != null) l.add((i, h));
    }
    _found = l;
    _hitOf = {for (final (i, h) in l) i.path: h};
    _rank = {for (var k = 0; k < l.length; k++) l[k].$1.path: k};
    // the best first, as the search ranked them
    _sortBeforeSearch ??= (_sortColumn, _ascending);
    _sortColumn = SortColumn.found;
    _ascending = true;
    _foundNotes = r.notes;
    _foundFor = what;
    _searching = false;
    _clearSelection();
    _anchor = null;
    _rows = null;
    _rowIndex = const {};
    _rowsSize = null;
    notifyListeners();
  }

  /// Back to the folder.
  void closeSearch() {
    if (_found == null && !_searching) return;
    _dropFound();
    _searching = false;
    // what was selected was among the results
    _clearSelection();
    _anchor = null;
    _rows = null;
    _rowIndex = const {};
    _rowsSize = null;
    notifyListeners();
  }

  ArchiveModel(
    this._archive, {
    this.parent,
    this.entry,
    this.passed = const [],
    List<ZxVersion>? allVersions,
  }) : allVersions = allVersions ?? _archive.versions;

  ZxArchive get archive => _archive;

  /// The name of this level: the archive file, or the nested item.
  String get displayName {
    final e = entry;
    if (e != null) return e.name;
    final path = _archive.path;
    final k = path.lastIndexOf(RegExp(r'[/\\]'));
    return k < 0 ? path : path.substring(k + 1);
  }

  /// The levels from the archive file to this one.
  List<ArchiveModel> get levels {
    final l = <ArchiveModel>[];
    for (ArchiveModel? m = this; m != null; m = m.parent) {
      l.insert(0, m);
    }
    return l;
  }

  /// The archive file (the outermost level).
  ArchiveModel get root => parent?.root ?? this;

  /// The formats of this level, outermost first (Ubi, UbiFs).
  List<String> get formats => [
    for (final a in passed) a.format,
    _archive.format,
  ];

  /// The items of this archive are images (firmware sections, partitions).
  bool get isContainer => kContainerFormats.contains(_archive.format);

  /// [item] is an item of the container itself (not a file of a nested
  /// archive shown as a folder).
  bool inContainer(ZxItem item) {
    if (!isContainer) return false;
    final c = item.nestChain;
    return c == null || c.length <= 1;
  }

  /// A zpaq archive shown at an older version.
  bool get isOldVersion {
    final v = _archive.version;
    return v != null && v < _archive.numVersions;
  }

  /// Why this level can not be changed whatever its format, or null.
  String? get readOnlyReason {
    final w = readOnlyWhy;
    return w == null ? null : '$w (read-only)';
  }

  /// [readOnlyReason] without the "(read-only)".
  String? get readOnlyWhy {
    if (parent != null) return 'Inside a nested archive';
    if (_archive.flattened) return 'Inner filesystems are shown';
    if (isOldVersion) return 'An older version is shown';
    return null;
  }

  /// Deletes the temporary files of this level (not of its parents).
  Future<void> closeHandles() async {
    await _archive.close();
    for (final a in passed.reversed) {
      await a.close();
    }
  }

  String get dir => _dir;
  SortColumn get sortColumn => _sortColumn;
  bool get ascending => _ascending;
  String get filter => _filter;
  Set<String> get selection => _selectionView;

  /// Total size of the current rows, cached until rows are invalidated.
  int get rowsSize =>
      _rowsSize ??= rows.fold<int>(0, (sum, item) => sum + sizeOf(item));

  int get selectedSize => _selectedSize;

  void _select(String path) {
    if (!_selection.add(path)) return;
    final index = _rowIndex[path];
    if (index == null) return;
    final size = _selectedSizes[path] ?? sizeOf(_rows![index]);
    _selectedSizes[path] = size;
    _selectedSize += size;
  }

  void _deselect(String path) {
    if (!_selection.remove(path)) return;
    _selectedSize -= _selectedSizes.remove(path) ?? 0;
  }

  void _clearSelection() {
    _selection.clear();
    _selectedSizes.clear();
    _selectedSize = 0;
  }

  void _recountSelection(List<ZxItem> currentRows) {
    _selectedSizes.clear();
    _selectedSize = 0;
    for (final path in _selection) {
      final index = _rowIndex[path];
      if (index == null) continue;
      final size = sizeOf(currentRows[index]);
      _selectedSizes[path] = size;
      _selectedSize += size;
    }
  }

  void _selectAll(Iterable<ZxItem> items) {
    _clearSelection();
    for (final item in items) {
      _selection.add(item.path);
      final size = sizeOf(item);
      _selectedSizes[item.path] = size;
      _selectedSize += size;
    }
  }

  bool get canBack => _back.isNotEmpty;
  bool get canForward => _forward.isNotEmpty;
  bool get canUp => _dir.isNotEmpty;

  /// The rows of the current folder: folders first, then sorted, then
  /// filtered.
  List<ZxItem> get rows {
    final cached = _rows;
    if (cached != null) return cached;
    final computed = _computeRows();
    _rows = computed;
    _recountSelection(computed);
    return computed;
  }

  /// Looks up an archive entry by path without scanning visible rows.
  ZxItem? item(String path) =>
      (_itemByPath ??= {for (final i in _archive.items) i.path: i})[path];

  List<ZxItem> get selectedItems {
    final currentRows = rows;
    final selected = [
      for (final path in _selection)
        if (_rowIndex[path] case final index?) (index, currentRows[index]),
    ];
    selected.sort((a, b) => a.$1.compareTo(b.$1));
    return [for (final (_, item) in selected) item];
  }

  /// The single selected item, or null.
  ZxItem? get focusedItem {
    final s = selectedItems;
    return s.length == 1 ? s.first : null;
  }

  /// The sub folders of [dir], sorted by name (for the tree).
  List<ZxItem> folders(String dir) {
    final byParent = _foldersByPath ??= () {
      final map = <String, List<ZxItem>>{};
      for (final item in _archive.items) {
        if (item.isDir) (map[item.parent] ??= []).add(item);
      }
      for (final children in map.values) {
        children.sort((a, b) => _cmpName(a.name, b.name));
      }
      return map;
    }();
    return byParent[dir] ?? const [];
  }

  /// Sizes of everything below each folder ('' is the whole archive).
  FolderStats statsOf(String folder) {
    final m = _folderStats ??= () {
      final m = <String, FolderStats>{};
      for (final i in _archive.items) {
        if (i.isDir) continue;
        var d = i.parent;
        while (true) {
          final s = m[d] ??= FolderStats();
          s.files++;
          s.size += i.size ?? 0;
          s.packed += i.packSize ?? 0;
          if (d.isEmpty) break;
          final k = d.lastIndexOf('/');
          d = k < 0 ? '' : d.substring(0, k);
        }
      }
      return m;
    }();
    return m[folder] ?? FolderStats();
  }

  // ---- navigation ----

  void navigate(String dir, {bool record = true}) {
    if (dir == _dir) return;
    if (record) {
      _back.add(_dir);
      _forward.clear();
    }
    _setDir(dir);
  }

  void up() {
    if (!canUp) return;
    final from = _dir;
    final k = _dir.lastIndexOf('/');
    navigate(k < 0 ? '' : _dir.substring(0, k));
    // keep the folder we came from selected, as file managers do
    _clearSelection();
    _select(from);
    _anchor = from;
    notifyListeners();
  }

  void back() {
    if (!canBack) return;
    _forward.add(_dir);
    _setDir(_back.removeLast());
  }

  void forward() {
    if (!canForward) return;
    _back.add(_dir);
    _setDir(_forward.removeLast());
  }

  void _dropFound() {
    _found = null;
    _hitOf = const {};
    _rank = const {};
    _foundNotes = const {};
    if (_sortBeforeSearch case (final c, final up)) {
      _sortColumn = c;
      _ascending = up;
      _sortBeforeSearch = null;
    }
  }

  void _setDir(String d) {
    _dir = d;
    _dropFound();
    _filter = '';
    _clearSelection();
    _anchor = null;
    _rows = null;
    _rowIndex = const {};
    _rowsSize = null;
    notifyListeners();
  }

  // ---- sort and filter ----

  void sortBy(SortColumn c) {
    if (c == _sortColumn) {
      _ascending = !_ascending;
    } else {
      _sortColumn = c;
      _ascending = true;
    }
    _rows = null;
    _rowIndex = const {};
    _rowsSize = null;
    notifyListeners();
  }

  set filter(String f) {
    if (f == _filter) return;
    _filter = f;
    _rows = null;
    _rowIndex = const {};
    _rowsSize = null;
    rows;
    final currentRows = rows;
    _selection.removeWhere((s) => !_rowIndex.containsKey(s));
    _recountSelection(currentRows);
    notifyListeners();
  }

  // ---- selection ----

  /// A click on [item]: alone, with ctrl (toggle) or shift (range).
  void click(ZxItem item, {bool ctrl = false, bool shift = false}) {
    if (shift && _anchor != null) {
      final r = rows;
      final a = _rowIndex[_anchor] ?? -1;
      final b = _rowIndex[item.path] ?? -1;
      if (a >= 0 && b >= 0) {
        if (!ctrl) _clearSelection();
        for (var k = a < b ? a : b; k <= (a < b ? b : a); k++) {
          _select(r[k].path);
        }
        notifyListeners();
        return;
      }
    }
    if (ctrl) {
      if (_selection.contains(item.path)) {
        _deselect(item.path);
      } else {
        _select(item.path);
      }
    } else {
      _clearSelection();
      _select(item.path);
    }
    _anchor = item.path;
    notifyListeners();
  }

  /// Selects [item] unless it is selected already (right click).
  void ensureSelected(ZxItem item) {
    if (_selection.contains(item.path)) return;
    click(item);
  }

  void selectAll() {
    _selectAll(rows);
    notifyListeners();
  }

  void clearSelection() {
    if (_selection.isEmpty) return;
    _clearSelection();
    _anchor = null;
    notifyListeners();
  }

  void selectPaths(Iterable<String> paths) {
    _clearSelection();
    for (final path in paths) {
      _select(path);
    }
    _anchor = _selection.isEmpty ? null : _selection.first;
    notifyListeners();
  }

  /// Arrow keys: moves the focus row by [delta], extending with [shift].
  void moveSelection(int delta, {bool shift = false}) {
    final r = rows;
    if (r.isEmpty) return;
    var cur = _lastIndex();
    final next = cur < 0 ? 0 : (cur + delta).clamp(0, r.length - 1);
    if (shift) {
      _anchor ??= r[cur < 0 ? 0 : cur].path;
      final a = _rowIndex[_anchor] ?? 0;
      _clearSelection();
      for (var k = a < next ? a : next; k <= (a < next ? next : a); k++) {
        _select(r[k].path);
      }
      _cursor = r[next].path;
    } else {
      _clearSelection();
      _select(r[next].path);
      _anchor = r[next].path;
      _cursor = r[next].path;
    }
    notifyListeners();
  }

  String? _cursor;

  /// The row the keyboard is on.
  int get cursorIndex => _lastIndex();

  int _lastIndex() {
    rows;
    final c = _cursor != null && _selection.contains(_cursor)
        ? _cursor
        : _anchor;
    if (c == null) return -1;
    return _rowIndex[c] ?? -1;
  }

  // ---- after changes ----

  /// The archive was written or read again: keeps the folder when it
  /// still exists and the selection that is still there.
  void refresh({ZxArchive? archive, Iterable<String>? select}) {
    if (archive != null) _archive = archive;
    // a write added a version: the selector lists it
    if (!isOldVersion) allVersions = _archive.versions;
    generation++;
    // the items found were of the archive before the write
    _dropFound();
    _rows = null;
    _rowIndex = const {};
    _rowsSize = null;
    _selectedSizes.clear();
    _selectedSize = 0;
    _itemByPath = null;
    _foldersByPath = null;
    _folderStats = null;
    while (_dir.isNotEmpty && _archive[_dir] == null) {
      final k = _dir.lastIndexOf('/');
      _dir = k < 0 ? '' : _dir.substring(0, k);
    }
    _back.removeWhere((d) => d.isNotEmpty && _archive[d] == null);
    _forward.removeWhere((d) => d.isNotEmpty && _archive[d] == null);
    if (select != null) {
      _selection
        ..clear()
        ..addAll(select);
    }
    _selection.removeWhere((s) => _archive[s] == null);
    _selectedSizes.clear();
    _selectedSize = 0;
    final currentRows = rows;
    _recountSelection(currentRows);
    notifyListeners();
  }

  // ---- rows ----

  List<ZxItem> _computeRows() {
    final found = _found;
    var l = found == null
        ? _archive.children(_dir).toList()
        : [for (final (i, _) in found) i];
    if (_filter.isNotEmpty) {
      final f = _filter.toLowerCase();
      l = l.where((i) => i.name.toLowerCase().contains(f)).toList();
    }
    int cmp(ZxItem a, ZxItem b) {
      int c;
      switch (_sortColumn) {
        case SortColumn.name:
          c = 0;
        case SortColumn.size:
          c = _size(a).compareTo(_size(b));
        case SortColumn.packed:
          c = _packed(a).compareTo(_packed(b));
        case SortColumn.ratio:
          c = (ratioOf(a) ?? -1).compareTo(ratioOf(b) ?? -1);
        case SortColumn.modified:
          c = (a.modified?.millisecondsSinceEpoch ?? 0).compareTo(
            b.modified?.millisecondsSinceEpoch ?? 0,
          );
        case SortColumn.method:
          c = (a.method ?? '').compareTo(b.method ?? '');
        case SortColumn.encrypted:
          c = (a.encrypted ? 1 : 0).compareTo(b.encrypted ? 1 : 0);
        case SortColumn.crc:
          c = (a.crc ?? -1).compareTo(b.crc ?? -1);
        case SortColumn.found:
          c = (_rank[a.path] ?? 1 << 30).compareTo(_rank[b.path] ?? 1 << 30);
      }
      if (c == 0) c = _cmpName(a.name, b.name);
      return _ascending ? c : -c;
    }

    l.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      return cmp(a, b);
    });
    _rowIndex = {for (var i = 0; i < l.length; i++) l[i].path: i};
    _rowsSize = l.fold<int>(0, (sum, item) => sum + sizeOf(item));
    return l;
  }

  int _size(ZxItem i) => i.isDir ? statsOf(i.path).size : (i.size ?? 0);
  int _packed(ZxItem i) => i.isDir ? statsOf(i.path).packed : (i.packSize ?? 0);

  /// Packed size over size, when both are known.
  double? ratioOf(ZxItem i) {
    final s = _size(i);
    final pk = _packed(i);
    if (s <= 0 || (!i.isDir && i.packSize == null) || (i.isDir && pk == 0)) {
      return null;
    }
    // in a solid block the first item carries the packed size of the
    // whole block (as 7-Zip lists it): no ratio of its own
    if (_archive.solid && pk > s) return null;
    return pk / s;
  }

  int sizeOf(ZxItem i) => _size(i);
  int? packedOf(ZxItem i) {
    if (i.isDir) {
      final p = statsOf(i.path).packed;
      return p == 0 ? null : p;
    }
    return i.packSize;
  }
}

int _cmpName(String a, String b) {
  final c = a.toLowerCase().compareTo(b.toLowerCase());
  return c != 0 ? c : a.compareTo(b);
}
