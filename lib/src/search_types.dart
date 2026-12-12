// The results of a search by content (ZxArchive.search, zx search): what
// a user interface holds, so plain Dart that also builds for the browser
// (lib/zx_client.dart). The search itself is db/index/content_search.dart.

/// How a file was found.
enum ZxMatch {
  sha256('sha256'),
  sha1('sha1'),
  name('name'),
  text('text'),
  image('image'),
  imageTurned('image turned'),
  imageMirrored('image mirrored'),

  /// By its feature points (image levels good and best): cropped, framed,
  /// turned at any angle, with text on top, in a collage.
  imagePart('image points'),
  similar('tlsh');

  /// The word `zx search` shows.
  final String label;
  const ZxMatch(this.label);
}

/// What a search could not do in an archive.
enum ZxSearchNote {
  /// SHA-1 asked, and the archive has no SHA-1 index (zx index).
  noSha1Index,

  /// Words were looked for in names only: no text index.
  noTextIndex,

  /// A picture was not compared: no image index.
  noImageIndex,

  /// The picture asked is too plain (one colour, a gradient) to compare.
  plainPicture,

  /// A multi-volume archive: no database, so no index of any kind.
  multiVolume,

  /// A picture was compared whole only: the archive has no feature points
  /// (image:good or image:best), so crops and edits are not found.
  noImagePoints,
}

/// One file found.
class ZxSearchHit {
  final String path;

  /// Its entry number in the generation searched.
  final int entry;
  final int size;

  /// The generation that wrote its content.
  final int generation;
  final ZxMatch match;

  /// Bits that differ (image), the feature points that agree (image
  /// points), or the TLSH distance (similar).
  final int? distance;
  const ZxSearchHit(this.path, this.entry, this.size, this.generation,
      this.match, this.distance);
}

class ZxSearchResult {
  final List<ZxSearchHit> hits;
  final Set<ZxSearchNote> notes;
  const ZxSearchResult(this.hits, this.notes);
}
