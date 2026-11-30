// A .zx archive kept open in one worker isolate for many range reads
// (docs/api.md, "Range reads"). ZxArchive.readRange opens the archive for
// every call; this opens it once, keeps the stream of the item read last,
// and is told to look again when the archive grew (reload).

import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'zx_worker.dart' show zxRangeReaderMain;

class ZxRangeReader {
  final String path;
  final SendPort _cmd;
  final ReceivePort _replies;
  final Isolate _isolate;
  final StreamSubscription<Object?> _sub;
  final Map<int, Completer<Object?>> _calls = {};
  int _next = 1;
  bool _closed = false;

  /// Opens [path] in a new isolate. Throws when it does not open.
  static Future<ZxRangeReader> open(String path, {String? password}) async {
    final replies = ReceivePort();
    final first = Completer<List<Object?>>();
    late StreamSubscription<Object?> sub;
    final iso = await Isolate.spawn(
        zxRangeReaderMain, <Object?>[replies.sendPort, path, password],
        debugName: 'zx range reader');
    // The first reply says whether it opened; the rest go to the reader.
    final controller = StreamController<Object?>();
    sub = replies.listen((m) {
      if (!first.isCompleted) {
        first.complete(m as List<Object?>);
      } else {
        controller.add(m);
      }
    });
    final r = await first.future;
    if (r.length > 2 || r[1] is! SendPort) {
      await sub.cancel();
      replies.close();
      iso.kill();
      throw StateError('zx range reader: ${r.length > 2 ? r[2] : 'no port'}');
    }
    return ZxRangeReader._(path, r[1] as SendPort, replies, iso, sub, controller);
  }

  ZxRangeReader._(this.path, this._cmd, this._replies, this._isolate,
      this._sub, StreamController<Object?> replies) {
    replies.stream.listen(_onReply);
  }

  void _onReply(Object? msg) {
    final m = msg as List<Object?>;
    final c = _calls.remove(m[0] as int);
    if (c == null) return;
    if (m.length > 2) {
      c.completeError(StateError('zx range reader: ${m[2]}'));
    } else {
      c.complete(m[1]);
    }
  }

  Future<Object?> _call(String op, [List<Object?> args = const []]) {
    if (_closed) return Future.error(StateError('zx range reader closed'));
    final id = _next++;
    final c = _calls[id] = Completer<Object?>();
    _cmd.send(<Object?>[id, op, ...args]);
    return c.future;
  }

  /// [length] bytes of the file at [itemPath] from [offset] (fewer at its
  /// end, empty past it), or null when the archive has no such file.
  Future<Uint8List?> read(String itemPath, int offset, int length) async {
    final r = await _call('read', [itemPath, offset, length]);
    return r is TransferableTypedData ? r.materialize().asUint8List() : null;
  }

  /// The paths of the archive's items, as last opened.
  Future<List<String>> paths() async =>
      ((await _call('paths')) as List).cast<String>();

  /// Opens the archive again: after it grew (a new generation), reads see
  /// the newest version.
  Future<void> reload() async => _call('reload');

  Future<void> close() async {
    if (_closed) return;
    await _call('close');
    _closed = true;
    await _sub.cancel();
    _replies.close();
    _isolate.kill();
  }
}
