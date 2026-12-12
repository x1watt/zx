// Searching a .zx archive by content (docs/plan-find.md): the words that say
// how a file was found, and the bar above the results (what was searched,
// what could not be, and the way back to the folder).

import 'package:flutter/material.dart';
import 'package:zx/zx_client.dart';

import '../archive_model.dart';

/// How [h] was found, in words.
String foundBy(ZxSearchHit h) => switch (h.match) {
  ZxMatch.name => 'Name',
  ZxMatch.text => 'Words inside',
  ZxMatch.sha256 || ZxMatch.sha1 => 'Same file',
  ZxMatch.image => 'Same picture',
  ZxMatch.imageTurned => 'Same picture, turned',
  ZxMatch.imageMirrored => 'Same picture, mirrored',
  ZxMatch.imagePart => 'Same picture, cropped or edited',
  ZxMatch.similar => 'Similar file',
};

/// The folder of [path] in the archive ('' at its top).
String folderOf(String path) {
  final k = path.lastIndexOf('/');
  return k < 0 ? '' : path.substring(0, k);
}

/// The line under or beside a result: its folder and how it was found.
String foundLine(String path, ZxSearchHit h) {
  final f = folderOf(path);
  return f.isEmpty ? foundBy(h) : '$f  ·  ${foundBy(h)}';
}

/// The bar above the results of a search.
class ContentSearchBar extends StatelessWidget {
  final ArchiveModel model;

  /// Makes the index of the archive (null: it can not be written).
  final VoidCallback? onIndex;
  const ContentSearchBar({super.key, required this.model, this.onIndex});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final n = model.rows.length;
    // a phrase already has its quotes
    final f = model.foundFor;
    final what = f.startsWith('"') ? f : '“$f”';
    final notes = model.foundNotes;
    final noIndex =
        notes.contains(ZxSearchNote.noTextIndex) ||
        notes.contains(ZxSearchNote.noImageIndex);
    final String? missing = notes.contains(ZxSearchNote.multiVolume)
        ? 'A multi-volume archive can not be indexed: only names and '
              'exact copies were searched.'
        : notes.contains(ZxSearchNote.noImageIndex)
        ? 'Pictures were not compared: this archive has no index yet.'
        : notes.contains(ZxSearchNote.noTextIndex)
        ? 'Only names were searched: this archive has no index yet.'
        : null;
    return Material(
      color: cs.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(Icons.search_rounded, size: 18, color: cs.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    model.searching
                        ? 'Searching for $what…'
                        : n == 0
                        ? 'Nothing found for $what'
                        : '$n found for $what',
                    key: const Key('search-summary'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: t.labelLarge,
                  ),
                ),
                if (model.searching)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 8),
                    child: SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                IconButton(
                  key: const Key('search-close'),
                  tooltip: 'Back to the folder (Esc)',
                  visualDensity: VisualDensity.compact,
                  onPressed: model.closeSearch,
                  icon: const Icon(Icons.close_rounded, size: 18),
                ),
              ],
            ),
            if (missing != null && !model.searching)
              Padding(
                padding: const EdgeInsets.only(left: 26, top: 2, right: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        missing,
                        style: t.bodySmall!.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    if (noIndex && onIndex != null)
                      TextButton.icon(
                        key: const Key('search-index'),
                        onPressed: onIndex,
                        icon: const Icon(Icons.manage_search_rounded, size: 18),
                        label: const Text('Index this archive'),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
