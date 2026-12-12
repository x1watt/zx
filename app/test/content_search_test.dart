// The search box of a .zx archive (docs/plan-find.md): Enter in the filter
// box searches the whole archive (names, and words inside files once it is
// indexed), "Index this archive" makes the index and searches again, the
// find button looks for a file from disk, Esc goes back to the folder.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:zx/zx.dart';
import 'package:zx_app/src/app.dart';
import 'package:zx_app/src/ui/browser_page.dart';

import 'helpers.dart';

void main() {
  late Directory tmp;
  late String tree;

  setUpAll(() {
    tmp = Directory.systemTemp.createTempSync('zx_search_');
    tree = makeTree(tmp.path);
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  List<String> rows(WidgetTester tester) => [
    for (final e
        in find
            .byWidgetPredicate(
              (w) =>
                  w.key is ValueKey<String> &&
                  (w.key as ValueKey<String>).value.startsWith('row:'),
            )
            .evaluate())
      (e.widget.key as ValueKey<String>).value.substring(4),
  ];

  // lets the isolates work until [done]
  Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
    }
    expect(done(), isTrue);
  }

  String summary(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(const Key('search-summary'))).data!;

  testWidgets('search, index, find a file, back to the folder', (tester) async {
    final a = (await tester.runAsync(
      () => ZxArchive.create(p.join(tmp.path, 's.zx'), [
        ZxSource(tree),
      ], overwrite: true),
    ))!;
    final picker = FakePicker();
    final s = testServices(tmp.path, picker: picker);
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final key = GlobalKey<BrowserPageState>();
    await tester.pumpWidget(ZxApp(services: s, browserKey: key));
    await tester.pump();
    final st = key.currentState!;
    st.showArchive(a);
    await tester.pump();
    expect(rows(tester), ['project']);

    // Enter searches the archive: no index yet, so names only
    await tester.enterText(find.byKey(const Key('filter')), 'hello');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await until(tester, () => st.model!.inSearch);
    expect(summary(tester), 'Nothing found for “hello”');
    expect(
      find.text('Only names were searched: this archive has no index yet.'),
      findsOneWidget,
    );

    // index it: the search runs again and finds the words inside README.md
    await tester.tap(find.byKey(const Key('search-index')));
    await until(tester, () => st.model!.inSearch && st.model!.rows.isNotEmpty);
    expect(rows(tester), ['project/README.md']);
    expect(summary(tester), '1 found for “hello”');
    expect(find.text('Words inside'), findsOneWidget);
    expect(find.byKey(const Key('search-index')), findsNothing);

    // a name
    await tester.enterText(find.byKey(const Key('filter')), 'guide');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await until(
      tester,
      () =>
          st.model!.rows.length == 1 &&
          st.model!.foundFor == 'guide' &&
          !st.model!.searching,
    );
    expect(rows(tester), ['project/docs/guide.txt']);

    // a file from disk: its copy in the archive
    picker.fileLists.add([p.join(tree, 'notes.txt')]);
    await tester.tap(find.byKey(const Key('search-file')));
    await until(
      tester,
      () =>
          st.model!.foundFor == 'notes.txt' &&
          !st.model!.searching &&
          st.model!.inSearch,
    );
    expect(rows(tester).first, 'project/notes.txt');
    expect(find.text('Same file'), findsOneWidget);
    expect(find.text('Found by'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('row:project/notes.txt')));
    await tester.pump(const Duration(milliseconds: 500));
    expect(st.model!.selection, isNotEmpty);

    // Esc: back to the folder
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(st.model!.inSearch, isFalse);
    expect(st.model!.selection, isEmpty);
    expect(rows(tester), ['project']);
  });
}
