# Finding files in an archive (plan, draft 1, 2026-12-12)

Goal: find a file in a `.zx` archive by what it is, not by its name:

| Query | Answer |
|---|---|
| a SHA-1 or SHA-256 (hex), or a file on disk | the entries with exactly those bytes |
| a TLSH digest, or a file | entries with similar bytes (TLSH distance) |
| words | entries whose text (content and metadata) matches, best first |
| an image (any format, size, resolution) | entries that show the same picture, nearest first |

It must work on archives that already exist, without rewriting their
data, and from the command line, the library and SQL alike.

## 1. What is there today

- Every file entry has its **SHA-256** (attribute 0x6A) and a sorted lookup
  table (record 0x30): `ZxArchive.findBySha256`, `zx_files WHERE sha256 = ?`.
- Every file has a **TLSH** digest (0x6C, list 0x32), with a band index
  (`db/system/tlsh_index.dart`, persisted as `zx_tlsh_*` trees when the
  archive has a database): `ZxArchive.findSimilar`, `similar(q, n)` in SQL.
- **zxdb** (format section 16): metadata tables keyed by content (SHA-256):
  `zx_meta` (title, description, mime, `sha1` text from arca, tags, extra),
  `zx_layers` (subtitles, transcripts, OCR...), `zx_media` (previews,
  width/height), `zx_fingerprints` (sha256, algorithm, value, tool,
  created), and a BM25 full-text index over the metadata
  (`meta/fts.dart`, `fts_search()`), not over the files' own text.
- A database commit is a generation that may write an **incremental Index**
  (9.1.2): it does not rewrite entries or data.
- Pieces to reuse: `crypto/sha1.dart`, `codec/deflate` (PNG), the zip
  reader (docx, odt, epub), `ZxTextIndex` / `fts_text.dart`, the TLSH
  band index shape, `ZxArchive.readRange`, the worker pool and memory
  guard (`-mmemuse`), the image size reader in `meta/arca_io.dart`.

There is no SHA-1 per file, no index of file content text, no image
decoder and no `search` command.

## 2. Where the new facts live: the database, keyed by content

Every new fact is **derived from the bytes**, so it is stored once per
content (SHA-256), in the archive's database, like the TLSH band index:

- it applies to every copy and every generation that holds those bytes,
  and follows renames;
- adding it to an existing archive is a database commit: an incremental
  Index, no entry or data block rewritten;
- `AS OF` filters hits through the SHA-256 table of the generation asked,
  as `similar()` does.

Tables (trees of the storage contract, shown as their SQL view):

| Tree / view | Key | Value |
|---|---|---|
| `zx_fingerprints` (exists) | sha256, algorithm | value, tool, created |
| `zx_fp_lookup` (new) | algorithm, value, sha256 | empty: exact lookup by value (SHA-1, MD5 later) |
| `zx_img_bands` (new) | band, band value, sha256 | empty: candidates for an image query (section 5) |
| `zx_index_state` (new) | extractor id | version, last generation indexed, counts, errors |
| full-text trees (exist) | | gain a `content` field (section 4) |

Algorithms are values, not columns (`sha1`, `md5`, `pdq`, `pdq-dihedral`,
later others), so a new one is a row, not a format change.

**Why not new entry attributes?** A SHA-1 attribute would make every
reader of the Index pay for it, and could only be added to an old
archive by writing a full Index. The database costs nothing to those who
do not search.

**Multi-volume sets are left out** (owner, 2026-12-12): they have no
database, so they get no extra index. `zx index` and `zx a -mindex` on a
set stop with a warning (`a multi-volume archive has no index: search by
SHA-1, text and image is not available`), and `zx search` there answers
by SHA-256 and TLSH only (they are in the Index), saying what it cannot
search.

## 3. Extractors and `zx index`

One mechanism computes everything, now and later (metadata included):
an **extractor** has an id and a version, says which files it takes (by
size, name, magic bytes) and returns rows for the tables above. Planned:

| Extractor | Takes | Gives |
|---|---|---|
| `sha1` | every file | `zx_fingerprints` + `zx_fp_lookup` |
| `text` | text files, HTML, markdown, source, then PDF, docx/odt, epub | the `content` field of the full-text index |
| `image` | JPEG, PNG, GIF, BMP, WebP (section 5) | `pdq` fingerprints, `zx_img_bands`, width/height in `zx_media` |
| `exif` (later) | JPEG, TIFF, HEIC headers | date taken, camera, GPS in `zx_meta.extra` |
| `tags` (later) | MP3, FLAC, MP4, PDF info | title, artist, album, duration in `zx_meta` |

`zx_index_state` keeps, per extractor, its version and the last
generation it covered, so:

- the next run reads only content added since (by SHA-256: a content
  already indexed is never read again);
- a new extractor version reindexes only what it changed;
- an interrupted run keeps what it committed (one commit per batch of
  files or of N MiB, which is a generation).

### Command line

```sh
zx index photos.zx                          # every extractor, what is missing
zx index photos.zx -mindex=sha1,image       # only these
zx index photos.zx -mindex=text -mreindex   # again from scratch
zx index -mstatus photos.zx                 # what is indexed, by extractor
zx a -mindex=all photos.zx new/             # computed while adding (no second read)
```

- `zx index` reads each content once (solid blocks in order, through the
  worker pool, under `-mmemuse`), runs every chosen extractor on it, and
  commits in batches. It prints progress and a summary (files indexed,
  skipped, failed, time).
- `zx a -mindex=...` runs the extractors on the source files as they are
  read for compression, so a new archive is born indexed.
- **Optional, never by default** (owner, 2026-12-12): the index makes the
  archive larger, so nothing is computed unless asked, with `-mindex` on
  `zx a` or with `zx index` at any time later (the data is all in the
  archive). Without it an archive stays as today: SHA-256 and TLSH.
- Encrypted archives: the database is encrypted with the archive, so the
  index needs the password, like the data.

## 4. Text

- The `text` extractor turns a file into words: UTF-8 / UTF-16 / Latin-1
  text (BOM and a byte check), HTML and XML with tags removed, markdown,
  source code; then PDF text streams (Flate through `codec/deflate`), docx,
  odt and epub (zip + XML), with a size cap per file (the first 1 MiB of
  text by default, `-mtextmax`).
- The words go into the existing full-text index as a new field `content`
  (weight 1, below title and tags), with `ftsTokenize` / `ftsFold`, so
  queries keep their language (`a OR b`, `-word`, `prefix*`,
  `content:word`, `name:`, `tag:`).
- **Phrases** (owner, 2026-12-12): the `content` field keeps word
  positions, so `"digital voice"` finds the words next to each other, in
  that order. Stemming stays English only for now.
- **As built (phase 2)**: the text is an index of its own
  (`content_text.dart`), not a field of the metadata index, which keeps
  no positions; `name:`/`tag:` with content words in one query comes
  later. Measured on the zx sources (15 MiB of text, 812 files, n5):
  3 s, 4.1 MB in the archive (LZ4 pages; 8.5 MB compressed archive). The
  positions are about two thirds of that, not the 1.5 to 2 times first
  guessed: one position per word of the text. Smaller options to weigh:
  words without positions, phrases checked by reading the candidate files
  at query time (about a quarter of the size); and coding the index pages
  with the strong codec at compaction (VACUUM gets about 2.8 MB, but it
  keeps only the last generation; `-mcompact` keeps the pages as they
  are).

## 5. Images

### The algorithm: PDQ

The requirement is the same picture found whatever its format, size or
resolution: a JPEG of a PNG, a thumbnail of a photo, a recompressed copy.
That is a **perceptual hash**. Candidates:

| | Robust to | Not to | Size |
|---|---|---|---|
| aHash / dHash | resize, format | strong recompression, contrast | 64 bit |
| pHash (DCT) | resize, format, recompression | crop, rotation | 64 bit |
| **PDQ** (Meta, open source, BSD) | resize, format, recompression, brightness, light blur | crop beyond a few %, rotation (except its 8 dihedral variants) | 256 bit |
| feature points (ORB, SIFT) | crop, rotation, overlays | (heavy: hundreds of descriptors per image) | KBs |

Choice: **PDQ**. It is pHash's idea (the DCT of a downsampled luminance
image) done carefully: a 64x64 image after a two-pass Jarosz box filter,
the 16x16 low frequencies of its DCT, each bit set by comparison with the
median, plus a quality score (flat or tiny images say so instead of
matching everything). It is documented, has a reference implementation
and test vectors to check a port bit for bit, and is used at scale for
exactly this question (same picture, different file). Two images match
when the Hamming distance of their hashes is at most about 31 of 256
bits, a threshold `-mmaxdist` can change.

Its 8 **dihedral variants** (rotations by 90 degrees and mirrors) come
from the same DCT almost for free, so `-mrotate` finds a picture turned
sideways or flipped, by querying 8 hashes instead of one.

PDQ alone is the first of three levels (below): the others add what PDQ
misses, crops and pictures inside other pictures, at a cost the person
chooses knowingly.

### Three levels: normal, good, best

The person picks how much an image search should find, and pays for it
in archive size and indexing time. Each level includes the one before,
so a search can always use the lower levels.

| | **normal** | **good** | **best** |
|---|---|---|---|
| What is kept | PDQ of the whole picture | PDQ of the whole picture, its centre and its 4 quarters (6 hashes) | normal + about 500 feature points (ORB corners) |
| Finds | the same picture at any format, size, resolution or compression, brightness changes, light blur; turned by 90 degrees or mirrored (`-mrotate`) | also moderate crops (up to about half cut away), a picture enlarged inside a frame or a border, a screenshot of a photo | also strong crops, rotation at any angle, text or logos on top, a picture inside a collage or a larger photo |
| Misses | crops beyond a few % of the edges, pictures inside others | strong crops, small pictures inside large ones, rotation at other angles | heavily edited or redrawn pictures |
| Size per picture | 32 bytes | about 200 bytes | about 16 KB (500 times normal) |
| Index for 100,000 photos | about 6 MB | about 30 MB | about 1.6 GB |
| Indexing time | 1x (a reduced decode, one small DCT) | about 1.5x (one decode, six small DCTs) | 10 to 50x (a near full resolution decode, corner detection) |
| A search | under 1 ms | a few ms | tens to hundreds of ms |
| Memory while indexing | small (the reduced image) | small | the full grey image, up to about 50 MB for a 50 MP photo |

The sizes and times above are the first estimates; the measures, and
what good became, are in "As built (levels good and best)" below, and `zx index -mstatus` and the end of every `zx index` print
the real figures for that archive (pictures, index size, time).

Command line:

```sh
zx index -mindex=image photos.zx          # normal (the default level)
zx index -mindex=image:good photos.zx     # adds the region hashes
zx index -mindex=image:best photos.zx     # adds feature points
zx search photos.zx -image=cat.jpg        # uses the best level indexed
zx search photos.zx -image=cat.jpg -mlevel=normal   # faster, whole pictures only
```

- Going up a level adds only what is missing (good adds the 5 region
  hashes to the normal ones already there). Going down (`-mlevel=normal`
  on `zx index`) removes the extra rows and frees their space at the next
  compaction.
- Before indexing at `best`, `zx index` prints the estimate for this
  archive (pictures, expected index size and time) and asks to go on;
  `-y` skips the question.
- `zx search` reports at which level each hit matched (`image 12`,
  `image region 18`, `image points 64%`), so a person sees why a picture
  was found.

### As built (levels good and best, 2026-12-12)

Measured first, on 20 photos (system wallpapers and pictures, not
committed) and 380 variants: crops of 10, 25, 50 and 75% (centre,
corner, one side), frames at 80 and 60%, a screenshot with a bar, turned
by 15 and 45 degrees, text and a block on top, the photo at 40 and 25%
of a collage.

- **PDQ of fixed regions does not find crops.** With the centre and 4
  quarters (or corners at two thirds), a crop of 10% from a corner is as
  far (median 90 bits) as an unrelated photo (from 70): PDQ hashes the
  whole frame, any shift changes it. Only a crop that happens to be one
  of the regions matched. So good is not region hashes.
- **Feature points find them**, at both levels, with different budgets.
  ORB-like (FAST-9 on a pyramid, Harris ranking, intensity-centroid
  angle, 256 steered tests of zx's own seeded pattern); two pictures
  match when their mutual best pairs (ratio 0.8) agree on one similarity
  transform (RANSAC, scale 1/10 to 10, 3% of the side): 8 points at
  good, 10 at best. No unrelated pair reached 6 (good) or 8 (best).

| found of 20 | normal | good | best |
|---|---|---|---|
| crop 10% / 25% / 50% / 75% | 5 / 0 / 0 / 0 | 19 / 19 / 18 / 9 | 20 / 20 / 19 / 15 |
| frame 80% / 60% | 0 / 0 | 19 / 18 | 20 / 19 |
| screenshot (bar on top) | 0 | 20 | 20 |
| turned 15 / 45 degrees | 0 / 0 | 18 / 16 | 19 / 19 |
| text and a block on top | 0 | 4 | 17 |
| in a collage at 40% / 25% | 0 / 0 | 0 / 0 | 16 / 11 |

| | normal | good | best |
|---|---|---|---|
| Kept | PDQ (65 bytes) | 64 points of the 512 px read (about 2 KB) | 256 points of a 1024 px read (about 7 KB) |
| Indexing, a picture | the decode (13 ms here) and the hash | + 15 ms; JPEGs of 1024 to 2047 px are read again in full (their DC terms give under 256 px) | 75 ms; JPEGs decoded in full up to 8192 px |
| A search, a picture kept | 1 µs | 60 µs | 0.7 ms |

- The decoders take `maxSide` and `dcFrom` (the JPEG side from which
  the DC terms alone are read); PDQ's defaults are unchanged, so its
  hashes are too.
- Normalising every picture to one working size before finding points
  made things worse; the pyramid already covers the scales.
- `-mindex=image:good|best` adds the level (and normal); `image:normal`
  drops both; `all` stays sha1, text, image. `image:best` prints its
  cost and asks (`-y`).
- Not yet: an index for the points (a search reads them all, which is
  fine to some 10,000 pictures at best); measuring on a larger photo set.

### Decoding, in pure Dart

zx has no dependencies, so it decodes images itself, and only as far as
PDQ needs (a luminance image of at most about 512 px a side):

| Format | How |
|---|---|
| JPEG (baseline and progressive) | the DC coefficients only when the image is large: an 8x smaller image without the inverse DCT, which is what PDQ wants anyway; a full decode for small images |
| PNG | inflate (exists) and unfilter, every colour type and bit depth, Adam7 |
| GIF | LZW, the first frame |
| BMP | uncompressed and RLE |
| WebP | VP8L (lossless) and VP8 (lossy, the key frame), later if the first four are not enough |
| HEIC / AVIF | its embedded JPEG thumbnail when there is one, else skipped (the codecs are too large to port) |

Only the luminance (Y) is kept, so memory stays small: a decode is bounded
by the reduced image, never the full one, and workers run under the
memory guard. EXIF orientation is applied before hashing.

### As built (phase 3)

- PDQ is the reference bit for bit (its C++ hashing code built here and
  run on raw pictures: 13 pictures, 8 orientations each, identical).
- Decoders: JPEG baseline and progressive (DC terms only from 1024 px a
  side; a progressive file stops after its DC scans), PNG (all types,
  16-bit, Adam7; inflated a row at a time), GIF (first frame), BMP (1 to
  32 bit, RLE4/8); EXIF orientation. On 140 variants (sizes, qualities,
  subsamplings, restart markers, palettes, greys) the hash is within 16
  bits of the reference's on the same picture, 0 to 4 at native size.
- Store: no band index. A batch's pictures are one record (65 bytes a
  picture) and a search compares the query, in its 8 orientations, with
  all of them: exact, any distance, 6.5 MB read for 100,000 pictures. A
  band index stays an option if archives with millions of pictures need
  it (section 7).
- Speed (n5): a 12 MP JPEG 90 ms (progressive 15 ms), a 12 MP PNG 0.7 s,
  the hash 10 ms.
- Not yet: WebP, HEIC thumbnails, `similar_image()` in SQL, the threshold
  measured on a real photo set (31, Meta's, for now).

### The index for "nearest images"

256-bit hashes compared by Hamming distance, searched like the TLSH band
index: the hash cut into 16 bands of 16 bits, a band value a term in
`zx_img_bands`. By the pigeonhole principle two hashes within distance 15
share a band exactly; to reach the matching threshold (about 31) the
query also probes each band's values at distance 1 (16 x 17 probes), as
the TLSH index does with its probe level, and candidates are ranked by
the exact distance. Measured before choosing the band width (section 7);
an exact scan (32 bytes a hash, 32 XOR-popcount operations) stays as the
`exact` mode and the reference for recall.

## 6. Searching: `zx search`, the library and SQL

```sh
zx search notes.zx antenna dipole             # both words, in names and inside files
zx search notes.zx "digital voice"            # together and in order, as on the web
zx search notes.zx antenna OR dipole          # either
zx search photos.zx cat.jpg                   # this file: exact copies, then
                                            # similar bytes, then the same picture
zx search backups/*.zx cat.jpg                # several archives at once
zx search photos.zx -sha1=2fd4e1c6...         # for scripts: by a hash
```

- **Made for people** (owner, 2026-12-12): words are typed after the
  archive, as in a web search, with quotes for a phrase; a file on disk is
  looked for as it is. Switches are only for the rare cases (a hash, a
  TLSH digest, `-n`, `-mversion`, `-json`); the image search needs none:
  a picture given as the file finds the same picture.

- The answer lists, per hit: archive, path, generation that wrote it,
  size, how it matched (`sha256`, `sha1`, `tlsh 23`, `image 12`, `text
  4.1`) and every path of the same content in that generation.
- A file given without a switch is hashed (SHA-256, SHA-1, TLSH, PDQ when
  it is an image) and all of them are asked: the "is this already in my
  backups" question in one command.
- An archive with no index for an algorithm says so and suggests
  `zx index` (`no image index: run zx index -mindex=image photos.zx`);
  SHA-256 and TLSH always work (they are in the Index).

Library (`ZxArchive`): `findBySha1`, `findSimilarImages(bytes or digest,
n, maxDistance, rotate)`, `searchText(query, n)`, `index(extractors,
progress)`, and `ZxSearch.file(path)` for the combined query.

SQL (zxdb, zx deviations like `similar()`):

```sql
SELECT path FROM zx_files WHERE sha1 = x'2fd4...';          -- via zx_fp_lookup
SELECT path, distance FROM similar_image('photos/cat.jpg', 20);
SELECT path, distance FROM similar_image(:pdq, 50, 31);
SELECT path, score FROM fts_search('content:antenna', 20);
SELECT pdq(:bytes), sha1(:bytes);                           -- scalar functions
```

## 7. Measuring before deciding

Done before any default changes, on n5 and on a Pi (the slowest machine
the archives are used on), under the 2 GB build limit:

- **Correctness**: PDQ against the reference test vectors (bit exact).
  The decoders against reference decodes of a fixture set.
- **Image matching**: one fixture set of photos, each written as JPEG at
  qualities 95/75/40, PNG, GIF, WebP, at full size, half, 512 px and
  thumbnail, plus rotations and mirrors, crops of 10, 25 and 50%, the
  picture inside a frame and inside a collage, and unrelated photos.
  Report, per level, recall (same picture found) and false matches
  against `-mmaxdist`, to pick each level's threshold and to fill the
  level table with measured figures.
- **Cost**: files per second and MiB per second of `zx index` per
  extractor, peak memory, database growth per 10k files; query time for
  each kind at 10k and 1M files (synthetic hashes, as the TLSH bench).
- Then decide which extractors `zx a` runs by default.

## 8. Phases

| Phase | Content | Done when |
|---|---|---|
| 1 (done 2026-12-12) | extractor framework, `zx_index_state`, `zx index` (batches, progress, resume), `sha1` extractor, `zx_fp_lookup`, `zx search -sha1/-sha256/-like` and a plain file query | an existing archive gets SHA-1 by `zx index` without data rewritten; tests on resume and AS OF |
| 2 (done 2026-12-12) | `text` extractor for text-like files, `content` field, `zx search -text` | search finds words inside files; incremental = rebuild (tested) |
| 3 (done 2026-12-12) | image level **normal**: PDQ port and its test vectors, JPEG/PNG/GIF/BMP luminance decoders, `image` extractor, band index, `zx search -image`, `similar_image()` | the fixture set measured, threshold chosen |
| 4 (done 2026-12-12, but SQL functions; the app's search box done 2026-12-12) | `zx a -mindex`, library API, SQL functions, docs (cli.md, zxdb-sql.md, format section 16 for the new trees), the app's search box | |
| 5 | PDF/docx/odt/epub text, WebP, rotations (`-mrotate`), image level **good** (feature points, done 2026-12-12) | the crop fixtures found at good, not at normal (done) |
| 6 | metadata extractors (EXIF, audio and video tags, PDF info) feeding `zx_meta`, and `zx meta` to read and set metadata from the command line | |
| 7 | image level **best**: ORB feature points (done 2026-12-12, without an index of the points), the size and time estimate before indexing (done) | collage and strong crop fixtures found; size and time printed match the measures |

## 9. Decisions (owner, 2026-12-12)

1. Multi-volume sets: no index; a warning when one is asked for, and
   search there by SHA-256 and TLSH only.
2. Fingerprints are optional: only with `-mindex` or `zx index`, never by
   default, on new and existing archives alike.
3. Image search has three levels, normal, good and best (section 5), each with its cost said before and after indexing.
4. Phrase search: yes, with positions in the `content` field.
5. The command is `zx search`.
