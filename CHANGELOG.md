## 0.8.0

- **One-line installers for Linux, Windows and macOS.** Linux installs
  `zx`, the `zx-gui` app bundle on x86_64 desktops, and `zx-mount` (x86_64
  and arm64) under the current user's home, no root needed. macOS and
  Windows PowerShell install the command line (`zx.exe` and, on x64,
  `zx-mount.exe` on Windows) under the user profile. The scripts keep
  settings on upgrades and support version pinning, uninstall and purge.
- **Signed releases.** Every release now publishes `SHA256SUMS.sig`, an
  SSHSIG signature of `SHA256SUMS` with the release key in
  `site/zx-release.pub`; both installers verify the signature before
  trusting any checksum or downloading binaries.
- **Cheaper database commits.** The LZ4 compressor reuses its hash table
  between blocks instead of clearing it (a 4 KiB page compresses in 22 us
  instead of 170 us, same output), and a `fast` store compresses its
  index with LZ4 too. An `UPDATE` that leaves a row unchanged still
  counts in `changes()` and `RETURNING`, but no longer writes a
  generation.

## 0.7.0

- **Find files in an archive: `zx index` and `zx search`.** Search a .zx
  archive as on the web: `zx search docs.zx radio antenna`, `"a
  phrase"`, `dipole OR yagi`, `radio NOT antenna`, `report*`, in file
  names and, once indexed, inside text files (BM25 ranking). Put a file
  instead of words to find its copies, the same picture and similar
  files. `zx index` (or `zx a -mindex`) makes the index once; every later
  update keeps it up to date. Guide: https://x1watt.github.io/zx/search.html
- **Pictures found by how they look.** `-mindex=image`: the same picture
  at any size or format, lighter or darker, turned 90 degrees or
  mirrored (PDQ, bit for bit Meta's reference; JPEG, PNG, GIF and BMP
  decoded in pure Dart). `image:good`: also cropped, framed, in a
  screenshot, turned at any angle (feature points, about 2 KB a picture).
  `image:best`: also with text on top or inside a collage (about 7 KB a
  picture; says the cost and asks first).
- **The command line teaches.** `zx index -help` and `zx search -help`
  explain every switch with examples; a mistyped switch or index gets the
  nearest one ("Did you mean -mindex=text ?"); a missing index or query
  says the command to type.
- **The app searches .zx archives.** Enter in the box above the files
  searches the whole archive; the picture button finds a file from disk;
  results show how each file was found; "Index this archive" when needed.
- **Library:** `ZxArchive.index()`, `indexStatus()`, `search()`; the
  result types also in `zx_client.dart`.
- **Fixed: extracted files kept their modes again on recent Dart
  versions** (the umask was read as 0077 from a temporary directory, so
  every mode was cut to 0700).
- The 0.6.0 tag was never published as a release (its tests failed on
  CI); 0.7.0 holds everything since 0.5.0.


- **`package:zx/zxdb.dart` and `ZxSqlDb`: zxdb as an application
  database.** The database without the archiver, used like an SQLite
  binding: synchronous SQL with rows by column name, prepared statements,
  `transaction(fn)`, `updatedRows`, plus KV stores, time series, `stats()`
  and `maybeCompact()`; `ZxSqlDb.memory()` for tests. docs/api.md, "An
  application database".
- **Derived keys are cached per process.** `ZxKeys.derive` keeps the keys
  of the last 64 (password, KDF parameters) pairs, so a database refreshing
  after another writer's commit, its SQL session and a vacuum no longer
  run scrypt again (`zxKdfRuns` counts the runs; `ZxKeys.clearCache`).
- **`ZxDbStoreOptions.scryptLog2N`** sets scrypt's N for a new encrypted
  database: 1 for a program's random secret (no stretching needed).
- **One handle: `ZxDb`.** Two sqlite3-shaped handles were written at once
  (`ZxDb`, and `ZxSqlDb` for the XPRS stores); they are one now, `ZxDb`
  (`lib/src/db/handle/zx_db.dart`), and `ZxSqlDb` / `ZxSqlDbStatement` are
  other names for it. From `ZxDb`: one database per file per isolate,
  statements that survive a compaction, compaction by itself, lazy rows
  (`row[i]`, `rows`), the wrong-password message. From `ZxSqlDb`: the
  writer-lock wait (`lockWaitMs`), `transaction` taking the lock at BEGIN
  (IMMEDIATE), KV stores, time series, `textIndex`, `stats()`,
  `maybeCompact()` with the size after the last compaction kept in the file
  (the self-compaction uses it, so it holds across restarts), the system
  tables, `ZxDb.open` with defaults for many small databases, and
  `autoCompact: false` for a program that compacts when idle.
- **`ZxDbError.wrongPassword`** for a wrong or missing password (was
  `generic`).
- **`ZxSql.lockWaitMs`**: how long a SQL write waits for another writer.
- **`ZxTextIndex` and `ZxSqlDb.textIndex(name, fields)`: full-text search
  for application data.** Documents under a key with named, weighted
  fields, ranked by BM25, with the metadata index's query language (AND,
  OR, -word, word*, "quoted", field:word) and tokenizer (lowercase, accents
  folded). Writes join an open transaction, so a row and its index entry
  commit together.
- **The database compiles with dart2js.** 64-bit literals that a JavaScript
  double cannot hold are written as `((high << 32) | low)` (same value on
  the VM and dart2wasm), so an app whose web build is dart2wasm with
  Flutter's dart2js fallback compiles; zxdb itself still needs dart2wasm or
  the VM to run.
- **A writable database in the browser.** Compiled for the web (dart2wasm),
  the library's files are held in memory (`lib/src/host/web_fs.dart`,
  exported by `host/io.dart` instead of dart:io's file classes), so zxdb
  databases are written, compacted and read in a page; `ZxWebFs.changes()`
  and `restore` let the host persist them (IndexedDB, OPFS).
  docs/architecture.md section 20.
- **ext: inodes in use that no folder names are listed as
  `[UNKNOWN]/<inode>`, as 7-Zip lists them.** e2fsprogs 1.47 gives every
  new ext4 file system an orphan file (inode 12) that no folder names; it
  was missing from zx's listing (the CI failed on it since mke2fs 1.47
  reached the runners).
- **zxdb: `replace(x, '', y)` returns x as text**, as SQLite 3.45 does
  (3.44 kept a number a number).
- **`zxPackBytes` / `zxUnpackBytes`: one file in an in-memory .zx.** A
  small file (a key, a settings file, a blob kept beside a database)
  packed into a one-entry archive with the archive's own encryption and
  compression, and read back, synchronously and without an isolate.
  `zxLooksPacked` tells such bytes apart.
- **zxdb: `ZxDbStoreOptions.scryptLog2N`.** The scrypt cost of a new
  encrypted database. The default costs about a second per open on a
  phone; a password that is already a random key passes 1 and opens at
  once. The cost is stored in the header, so later opens need no option.
- **zxdb: `package:zx/zxdb.dart`, the synchronous API, and `ZxDb`.** The
  database opened in the calling isolate (`ZxDatabase`, `ZxSql`,
  `ZxMemoryStore`), and `zxDbOpenFile` / `zxDbOpenMemory`: a handle shaped
  like package:sqlite3's (`execute`, `select` with rows read as maps,
  `prepare`, `updatedRows`, `lastInsertRowId`, `transaction`), sharing one
  database per file per isolate and compacting the file when it has
  doubled. The XPRS app replaced SQLite with it.
- **zxdb: `ZxDbStore.livePages`.** The pages the last generation uses: a
  database's live size, without the history a vacuum has not dropped.
- **zxdb: full-text search with SQLite's FTS5 syntax.** `CREATE VIRTUAL
  TABLE t USING fts5(a, b, id UNINDEXED, tokenize = 'unicode61')`,
  `INSERT` / `UPDATE` / `DELETE`, `t MATCH '"hello" "wor"*'` (phrases,
  prefixes, AND, OR, NOT, column filters, `^`) and `ORDER BY bm25(t)` with
  SQLite's values, also when the table is joined with ordinary tables. The
  definition and the index persist in the database; writes are in the
  statement's transaction. Modules of `CREATE VIRTUAL TABLE` can be added
  with `ZxSql.registerModule`. The tokenizer and BM25 code are shared with
  the metadata index (`lib/src/db/fts_text.dart`). Deviations in
  docs/zxdb-sql.md.

## 0.6.0

- **`zx mount` on Windows (WinFsp).** The same server, protocol and
  commands as on Linux; the daemon is `native/fuse/zx-mount-fuse2.c` on
  WinFsp's FUSE compatible layer (it would also build for macFUSE), cross
  compiled with MinGW (`make -C native/fuse windows`, headers from
  `tool/fetch_winfsp_headers.sh`). Mount points are drive letters or new
  folders; `zx umount` stops the server through a state file; drives at login
  are `Run` values of the registry. The protocol code moved to
  `native/fuse/zx-rpc.h`. The app's Virtual drives section works on Windows
  too (it asks for a drive letter). Untested on a real Windows system.
- **App: "Virtual drives" in Settings (Linux).** A switch "Mount my drives
  at login" (the per-user systemd unit of `zx mounts enable-boot`), the list
  of drives of `~/.config/zx/mounts.conf` with a remove button, and "Add a
  drive..." (pick an archive and an empty folder). It needs the zx command
  line tool, which does the work (`zx mounts add|remove|enable-boot`);
  `enable-boot` gets `-exe=PROGRAM` for the program the unit runs.
- **`ZxArchive.readRange(item, offset, length)`: part of a file without
  extracting it.** Only the blocks that hold the bytes are decoded (.zx,
  zip, tar, disk images and file systems; null for solid 7z and the
  compressed tars). `zx mount` uses it for files of 8 MiB and more, in
  chunks of 4 MiB with read ahead, so a big file opens at once.
- **Virtual drives: `zx mount` (Linux).** `zx mount ARCHIVE MOUNTPOINT`
  mounts any archive as a drive with FUSE 3, read-write for the formats zx
  can update. Reads extract a file once to a bounded cache; writes are
  staged and committed as one update (one generation for .zx) after a few
  idle seconds, on fsync and on unmount. Several archives can be mounted at
  once (one `zx mount -f` and one C daemon, `native/fuse/zx-mount`, per
  drive; the library stays pure Dart). `zx umount`, `zx mounts` (list,
  add, remove) and `zx mounts enable-boot [-linger]`, which installs a
  per-user systemd unit `zx-mount@NAME.service` for the drives of
  `~/.config/zx/mounts.conf`. See docs/mount.md. New: `ZxFs`
  (`lib/src/mount`), `tool/fetch_fuse_headers.sh`; the .deb installs the
  daemon in `/usr/lib/zx`.
- **Part sets: a warm set, fetched in parallel when a set opens (`zx parts
  warm`).** A cold query over HTTP walks its trees one request after
  another (about 10 per question, each 0.4 to 0.7 s on Hugging Face's
  CDN). `zx parts warm MANIFEST -sql=... [-min=2] [-max=8m]` runs the
  given queries cold, one by one, notes the blocks each reads, and writes
  into the manifest (`"warm"`) the blocks that opening reads and that at
  least -min queries share (the roots and upper levels of the trees). The
  web engine fetches them in parallel (asynchronous fetch, 16 at a time)
  when it opens the set, puts them in the parts' block caches and takes
  the signed URL a redirect gave. English Wikipedia test database on
  Hugging Face, four cold questions not used to record it: 14.3 s and 34
  requests without a warm set; with one of 1.9 MB (blocks shared by 5 of
  35 typical queries) open 0.75 s instead of 1.5 s and 8.9 s with 19
  requests; with 9.9 MB (shared by 2) 6.5 s and 13 requests but 6.8 s to
  open. `tool/web_check/remote_bench.sh` measures it.
- **Web: URLs behind a redirect cost one round trip, not two.** Hosts
  such as Hugging Face answer every file request with a redirect to a
  signed CDN URL (valid an hour) and forbid caching the redirect, so each
  range request paid for two. The XMLHttpRequest transport now keeps the
  URL that answered (`responseURL`) and sends the next ranges there,
  until a minute before its `Expires` (or `X-Amz-Date` plus
  `X-Amz-Expires`), or until it fails, then asks the original URL again
  (`RedirectCachingTransport`). Measured from Europe on a Hugging Face
  dataset: 0.16 s for the redirect plus about 0.17 s for the range,
  so about 0.17 s per request instead of 0.33 s.
- **Part sets: a file in parts, read in place (`zx parts`).** `zx parts
  split FILE` cuts any file into parts of a fixed size (default 95 MiB,
  under GitHub's 100 MB limit) with a manifest `FILE.parts` (sizes and
  SHA-256 of the parts); `check`, `join` and `list` go with it. zx reads
  a set as one read-only stream, opening a part when it is first read and
  keeping at most four open: `zx sql FILE` (FILE missing, FILE.parts
  there) opens the database in it read only, `zx l FILE.parts` lists the
  archive, and `ZxDatabase.open(FILE, readOnly: true)` works the same.
  The web engine opens a manifest's URL (`url` with a path ending in
  `.parts`): it fetches the manifest, then reads each part with range
  requests in 64 KiB blocks when a query needs it; part URLs are relative
  to the manifest, so the parts of one set may live on several sites of
  one origin. Opening the 3.2 GB English Wikipedia test database (33
  parts) took 2 requests; four cold queries took 27 requests and 3.3 MiB.
  A database in parts can not be written (join it first).
- **zxdb: CREATE INDEX on a filled table in bounded memory.** It held
  every decoded row of the table before writing the index, about 4 GB for
  a 7 million row table with a text column (an offline Wikipedia), until
  the system killed it. It now streams the table and writes the keys in
  sorted chunks of `indexBuildChunkBytes` (32 MiB), so each index leaf is
  written once per chunk; unique checks still see every earlier key.
- **zxdb: big transactions with random writes.** A tree decided once per
  transaction whether its writes go through the delta layer, from its size
  when first used, so a table created and filled in one transaction kept
  writing its indexes straight into the B+tree: every spill rewrote the
  same leaves again (6 million rows had written 7.7 GB). Such a tree now
  moves to the delta layer within the transaction once it passes
  `lsmMinEntries` with at least a quarter of its puts out of order (sorted
  loads stay direct; not while one of its cursors is open). 3 million
  random index keys in one transaction: 43 s instead of 110 s.
- **zxdb: index writes no longer read the tree for the undo log.** Inside
  an explicit transaction each statement logged the old value of every
  key it wrote, which for index entries meant reading a cold page per
  key; an index entry written for a row is always new and every index
  value is empty, so nothing needs reading. 10 million random index keys
  in one transaction: 149 s instead of 858 s, under 700 MB.
- **zxdb: INSERT ... SELECT, UPDATE and DELETE use less memory.** INSERT
  ... SELECT streams its rows when the SELECT does not read the table it
  writes (it still collects them first when it does, so a statement never
  sees its own rows); DELETE, and UPDATE without FROM or subqueries in
  SET, keep only the rowids between their two passes. 2 million rows:
  616 MB instead of 853 MB to copy, 647 MB instead of 1009 MB to update
  (`tool/zxdb_dml_bench.dart`).
- **Worker isolates of synchronous operations no longer keep their
  input.** The VM holds a spawn message until the caller's event loop
  runs, and the synchronous pool (folds, the .zx writer and reader) never
  lets it run, so every block handed to a worker stayed in memory until
  the operation ended: a fold of a 14 GB database grew past 4 GB and was
  killed. Block arguments (`ZxEncodeArg`, `ZxDecodeArg`, any
  `SyncJobBulk`) now reach the worker through a file next to its result
  file; 900 jobs of 256 KiB: 57 MiB flat instead of 300 MiB and rising.
- **Self-extracting archives** (docs/cli.md, `-sfx`): `zx a -sfx NAME
  files` writes `NAME.zx.sfx`, which `sh NAME.zx.sfx` extracts (`-o`,
  `-l`, `-t`, `-p`, `-y`) on a Linux machine without zx, on x86_64,
  aarch64, riscv64 or 32-bit arm, for less than 1 MB of overhead: a sh
  stub, an engine per CPU (wasm3) and one decoder in WebAssembly, the C
  port of the zx reader and of zcm's decoder (every level, bit for bit
  with the Dart encoder), LZMA and LZMA2, the branch filters and Delta,
  with encryption. zx opens the archive after the stub too (list,
  extract, test, the app); it can not be updated.
- **zx in the browser** (https://x1watt.github.io/zx/online/, docs/app.md
  "The web version"): the app, with the library compiled to WebAssembly
  in a worker. Archives from the user's files (read in place, not
  uploaded), from an address (only the needed byte ranges are fetched
  when the server allows it, else a download into the library on
  request), or from a library in the browser's storage.
  Links (`online/ADDRESS#path=PATH&theme=NAME`, the archive's address
  pasted after the page's) open an archive at a folder or file in a
  theme; Share link copies the link of the current view. Themes: Dark,
  Light, Green and Orange (phosphor), 80s (the early Macintosh desktop).
  Everything is served by the site (renderer, fonts): no request to
  other hosts but the archive addresses the reader gives.
- **New archive in the browser**: picks files, asks for a name,
  compression (Auto or Manual), solid and a password, like the desktop
  dialog, and writes the .zx archive straight into the browser's library
  (no size limit of the tab's memory), opening it there; Download
  archive offers it as a file. The one write path of the web version
  (lib/src/web/zx_web_create.dart): it drives the writer directly over a
  non-seekable OPFS stream instead of the native, disk-bound create/add,
  which also turns dedup off automatically and keeps everything to one
  thread.
- A wrong password for a .zx archive with encrypted names is asked again
  (it failed at once).
- **Two programs**: `zx`, the command line, and `zx-gui`, the app (the
  app's executable was `zx_app`); on Android the app is `zx.apk`,
  attached to each release and signed with the release key (release
  builds were signed with the debug key; tool/build_apk.sh builds it
  locally).
- **New logo**: a database marked ZX squeezed in a clamp (logo/), in the
  app, the web page and the Windows executables (icon and version
  information, tool/windows_exe_icon.sh).
- **Signed generations** (docs/zx-format.md section 17): .zx versions
  signed with NOSTR keys by an admin and maintainers, checked by anyone
  without the password (`zx seal`, `-msign`); the Footer is 40 bytes.
  The app (docs/app.md): the status bar badge and its dialog (who signed,
  full check) read it with no password; Archive > Seal... writes it
  (sign, activate, maintainers, who may sign, admin handover and its
  acceptance signature), and the Add and New archive dialogs take a key
  to seal what they write.
- **Archive READMEs** (docs/readme.md): a README.md in an archive describes
  it; `zx readme`, and the app shows it below the items.
- **The app is a file explorer** (app/README.md "Using it",
  docs/architecture.md section 11): a sidebar with the places, drives and
  volumes, pinned folders and recent archives; breadcrumbs with an
  editable path (Ctrl+L, also into archives); Back, Forward, Up; details
  or icons with image thumbnails; hidden files; filter and a recursive
  search in a worker isolate; free space in the status bar. File
  operations: open, open with, cut, copy, paste, drag and drop, rename,
  new folder, move to the freedesktop.org trash, permanent delete,
  properties with SHA-256; in worker isolates with progress, cancel and
  a Replace / Skip / Keep both question. Archives open as folders in
  place: copy out is an extract, paste in is an add with the default
  settings, the breadcrumbs go on into the archive and nested archives;
  Compress to .zx, Extract here and Extract to "name/" in the context
  menu. A phone layout below 600 pixels (drawer, large rows, long press
  selection, bottom actions, Paste here). The places, free space, open
  with and share are behind `PlatformPlaces` (app/lib/src/platform).
- **Data view**: DATETIME columns (tables, views, time series and query
  results) come from the declared types of the SQL result and show in
  local time; the version selector lists the versions written after the
  archive was opened.
- **Android app** (app/android, app/lib/src/platform/android_*.dart,
  app/README.md "Android"): Android 7.0 (API 24) and later, APKs per ABI
  (arm64-v8a, armeabi-v7a, x86_64). Storage through "All files access"
  (MANAGE_EXTERNAL_STORAGE, asked for after an in-app explanation; the
  runtime storage permissions on Android 7 to 10) with the Storage Access
  Framework as the fallback (document tree picker; list, copy in and out,
  delete, rename and make folders through the `zx/android` channel).
  Places: internal storage and its standard folders, SD cards and USB
  drives (StorageManager), the app's own folder. zx opens archives from
  other apps (ACTION_VIEW by MIME type and extension: zip, 7z, rar, tar,
  gz, bz2, xz, lzma, lzh, arj, zpaq, iso, zx, split volumes), "Share to
  zx" compresses the shared files into a new archive, and files open
  with other apps and are shared out through a FileProvider. TMPDIR and
  HOME point into the app's private storage, so the library's temporary
  files and the settings work unchanged. zcm Auto reads /proc/meminfo on
  Android (checked on an emulator with 678 MB available: level 5 with
  64 MiB).
- **zxdb time series** (`lib/src/db/ts/`, docs/zxdb-design.md section 12,
  docs/zxdb-sql.md "Time series"): `CREATE TIMESERIES ... PARTITION BY
  HOUR|DAY|WEEK|MONTH RETENTION '400d' WITH (compression, fts, tags)`,
  `DROP TIMESERIES`, `CREATE ROLLUP name ON series EVERY '1h' AS SELECT
  ... GROUP BY ...` (materialized, kept up to date at each seal) and
  `DROP ROLLUP`, and the Dart API `db.series(name)` (`appendAll`, `seal`,
  `scan`/`query` by time range, columns, tag equality and full-text
  words, AS OF by generation or time). Rows are buffered, then sealed per
  partition into column segments: delta of delta timestamps, delta
  integers, XOR floats, per segment dictionaries, text coded with the
  series' compression (zcm by default), Bloom filters on tag columns, an
  optional full-text index. SQL scans read only the partitions, segments
  and columns they need and give `ORDER BY ts` without a sort (the
  planner passes ORDER BY to virtual tables now). Retention drops whole
  partitions at seal and VACUUM. Importers for JSON lines, CSV, syslog
  (RFC 3164 and 5424) and `journalctl -o json`. Benchmark:
  `tool/zxdb_bench_ts.dart`. Rollups take any WHERE expression over the
  series' columns (the SQL evaluator) and include rows still in the
  write buffer at read time (merged with the stored buckets). A hot tier
  (`hot_days`, one day by default) keeps an LZ4 copy of recent
  partitions' text for series with slow text coding, so a cold read of
  the last day of `max` logs runs at 156 MB/s instead of 0.16 MB/s.
  `ZxDatabaseAsync` exposes the series (`ZxSeriesAsync`: create, drop,
  `appendAll` packed by column across the isolate boundary, `seal`,
  `stats`, and `scanBatches`, a Stream of row batches with
  backpressure). Time constraints need no `zx_ns()` any more: the DATETIME
  columns of virtual tables compare as time, so `ts >= '2026-09-01'`,
  `ts BETWEEN '2026-09-01 10:00' AND '2026-09-02'`, `ts > datetime('now',
  '-1 day')` and `ts > unixepoch('now') - 86400` prune partitions and
  filter the same rows (plain tables keep SQLite's rules);
  `datetime(ts)` and the other date functions read DATETIME columns as
  ns; `ZxSqlResult.types` / `isDatetime(i)` let UIs format them, and the
  `zx sql` shell prints them as ISO text (`.datetime off` for ns).
  `FROM HISTORY OF series` lists the rows each generation appended and
  the partitions retention dropped.
- **`zx sql`** (zx extension command, docs/zxdb-sql.md "The zx sql
  shell"): SQL on the database of a `.zx` archive from the command line,
  in batch (`zx sql x.zx "SELECT ..."`) or as a shell reading the
  standard input (scripts with line numbers in errors; on a terminal line
  editing and history). sqlite3's output modes (list, csv, json, line,
  table, box, markdown, quote, tabs, checked against sqlite3) and dot
  commands (`.tables`, `.schema`, `.indexes`, `.mode`, `.headers`,
  `.import` CSV/JSON, `.export`, `.read`, `.param`, `.timer`, `.bail`...),
  plus `.asof`, `.generations`, `.kv`, `.vacuum [ultra]`,
  `.import-arca` / `.export-arca` and `.import-sqlite` / `.export-sqlite`.
- **SQLite import and export** (`lib/src/db/sqlite_io/`): a pure Dart
  reader and writer of SQLite database files (all page sizes, overflow
  pages, WITHOUT ROWID tables, UTF-8/16; exported files pass sqlite3's
  `PRAGMA integrity_check`).
- **App: Data view** for archives with a database: tables, views, KV
  stores, time series and system tables; a table browser with paging and
  sorting; a query box with CSV/JSON export; file metadata (description,
  tags, subtitles, screenshots) in Properties and the preview; Find
  similar files, Find by SHA-256 and Archive > New database. Nested and
  older-version views are read only. All database work runs in a worker
  isolate (`ZxDatabaseAsync`).

- **zxdb storage engine** (`lib/src/db/engine`, docs/zxdb-design.md
  section 11): a database inside any `.zx` archive, next to its files.
  Copy-on-write B+trees of logical pages (4 to 64 KiB, prefix-compressed
  keys, large values in overflow pages) named by id through a page map
  versioned per generation; every commit is an archive generation
  (snapshots of any generation or time, crash safe), file updates and
  database commits interleave in one archive under a writer lock shared
  by processes and isolates. Pages go to a write buffer coded with LZ4 at
  commit and are folded to their tree's compression (`store`, `fast`,
  `balanced`, `max` = zcm, `ultra`, or a chain) by worker isolates,
  without holding the lock; vacuum compacts the archive (database
  included) and can recompress everything. Large transactions spill their
  pages to the file. Format: feature bit `database`, block type 7, Index
  record 0x49 (docs/zx-format.md section 16).
- **Key-value stores** (`ZxDatabase.open(path).kv(name)`, `kv.dart`):
  get, put, delete, prefix and range scans, batches, `watch`, TTL per
  store or per key, group commit; `ZxDatabaseAsync` runs the database in
  a worker isolate for Flutter apps. `ZxMemoryStore` implements the
  storage contract in memory.
- **LZ4 encoder** (`codec/lz4/lz4_encode.dart`): the LZ4 block and frame
  formats with a hash chain match finder; `.zx` writes LZ4 now (codec 9).
- **.zx updates and compaction** take the writer lock of an archive that
  has a database (or a lock file), refuse an archive another writer
  changed since it was opened, and compaction keeps the database.
- **zcm 1.0**: zcm is experimental and its stream version is fixed at 1
  (it is not bumped when the output changes; streams of earlier builds
  may not decode). The budget of small inputs follows the level
  (up to 2 KiB of tables per input byte at levels 8 and 9, 1 KiB at 7,
  256 bytes at 6, 64 bytes below: the strong levels were starved of
  context map memory, -2 to -4% on text, code and x86), paq8px's match
  model with four candidates, recovery and minimum lengths per data type
  (levels 7 to 9), paq8px's text model with its English stemmer and word
  classes (levels 8 and 9, with its state in the text SSE chain). Ported
  but not used by any level (measured, gains below 0.05%): paq8px's
  sparse match, sparse bit and linear prediction models
  (`zcm_sparse.dart`). Level 9 adds paq8px's similarity model pair on
  binary and x86 data (-0.25% there) and gates PPMd and DMC by a quick
  gain check, so it is below level 8 on every file (it was above on
  compressed data). `tableBytes` counts every table, the dictionary word
  list is regenerated by `tool/zcm_gen_dict.dart`. With the LSTM at
  level 9 (the cmix preset) the LSTM is cmix's byte mixer: PPMd's byte
  distribution is a dense input beside the previous byte (-0.2% against
  no LSTM on 32 KiB of text and code, where the plain LSTM lost 0.06%).
  cmix's FXCM model was reviewed and not ported (docs/performance.md).
  The x86 model's inputs are doubled on exe blocks as in paq8px (x86.bin
  -0.8% at level 4, -0.2% at level 9).
- **.zx dedup at scale**: the chunks of earlier generations are kept in
  chunk runs (block type 6, Index record 0x36, `docs/zx-format.md`
  section 6.4.1), sorted by SHA-256 and searched on disk through fences
  and a Bloom filter (1.5 bytes of memory a chunk instead of about 100),
  written once per generation and merged in size tiers, instead of a
  chunk table loaded whole and written in every Index (58 MB per Index
  for 100 GiB of unique data). Chunk tables of 0.5.0 are migrated. The
  whole-file check is streamed (a file of the size of a stored one keeps
  its new chunks in a temporary spill file, never in memory). Encrypted
  archives with a clear Index now deduplicate across generations.
- **.zx from a pipe**: the input is copied (memory, or a temporary file
  with `-mpipetemp=DIR`) and read as a file, so entries deleted or
  replaced by a later generation are not extracted and `-mversion` works;
  `-mpipe=onepass` keeps the one pass reader (every version, in order).
- **.zx updates**: an archive that can not be opened for appending (held
  by another program) is written again and renamed, with retries;
  compaction keeps the zpaq method of zpaq blocks (stored in the chain
  props; blocks of 0.5.0 are copied whole); `-mvdir=DIR:full` works
  without `df`/PowerShell by reserving each volume's space as it is
  written.
- **Compression settings for .zx** (zx switches): `-m0=zcm:auto` chooses
  the zcm level, memory and workers for the machine and the input and
  prints the choice (`zcm level 6, 1.2 GiB, 2 threads, estimated 3 min`,
  details with `-bb1`); `-mtime=90s|10m|2h|fast|balanced|max` (the time
  budget; alone it means zcm:auto), `-mmem=SIZE` (the zcm memory: the
  budget of all workers with auto, the model of each block with a level),
  `-mlstm[=C/L/H]` and `-mlstm-`, `-mcal` (measure the machine first),
  named `-mx` levels (`-mx=ultra`: zcm 8, the other methods 9). A bad
  zx switch prints its reason before E_INVALIDARG.
- `ZxOptions.compression`: `ZxCompression.auto(timeBudget:, speed:,
  memoryBudget:, calibrate:, allowLstm:, threads:)` and
  `ZxCompression.manual(zcm: ZcmOptions(...) | chain: '...', threads:,
  blockSize:)`; `ZxArchive.estimate(sources, options:)` returns the
  chosen settings, the estimated time, peak memory and output size range
  and warnings without compressing (`ZxEstimate`, with `compression` to
  pin them). `ZcmOptions`, `zcmLevelByName`, `zcmDefaultMemoryMiB` and
  `ZxAutoSpeed` are exported.
- App: a Compression section for .zx archives in the New archive and Add
  dialogs and in Settings (Auto with a speed preset or minutes and the
  estimated choice; Manual with the method, zcm level names, memory with
  the machine's safe maximum, LSTM and threads; warnings for memory and
  long runs); the progress dialog shows the speed and the time left.

## 0.5.0

- **.zx**, the format of zx itself (`docs/zx-format.md`, format version 1),
  read and written by the command line tool (format `zx`, `.zx`, the magic
  `89 5A 58 0D 0A 1A 0A 00` at offset 0, found whatever the extension),
  `ZxArchive` and the app, where it is the default format of new archives
  (MIME type `application/x-zx`, installed with a shared-mime-info file by
  the integration and the .deb).
  - A container: each block names its coder chain from a registry
    (`lib/src/format/zx/zx_codecs.dart`, `registerZxCodec`): store, LZMA2,
    LZMA, PPMd (var.H), PPMd8 (var.I), BZip2, Deflate, zpaq, the branch
    filters (BCJ, ARM, ARMT, ARM64, PPC, SPARC, IA64, RISCV) and Delta;
    zstd, LZ4 and LZO1X are read. Every file states the oldest zx that
    reads it and the features it needs; older readers refuse with a clear
    message (a newer format or reader version, an unknown required
    feature, an unknown critical record, an unknown codec).
  - Solid blocks of 16 MiB (`-mbs`, `-ms=off`), coded in parallel by
    worker isolates from the synchronous handler (`lib/src/sync_pool.dart`)
    and decoded in parallel at extraction, with the same bytes as one
    thread; block checks CRC-32C (new, `lib/src/util/crc32c.dart`),
    xxHash64, SHA-256 or BLAKE2sp; a damaged block fails only its files.
  - Every file has its SHA-256 (with a sorted lookup table) and a TLSH
    digest (new, `lib/src/util/tlsh.dart`, identical to the reference
    tool); `ZxArchive.findBySha256`, `findSimilar`.
  - Updates append generations in place, with their UTC times: `-mversion=N`
    or `-mversion=YYYY-MM-DD[ HH:MM[:SS]]` (also `ZxArchive.open(version:,
    date:)`), `l -mgenerations`, `l -mtimeline=path` (`ZxArchive.timeline`),
    `a -mcompact[=N]` (`ZxArchive.compact`), crash safety (the last valid
    Footer is used, the next update overwrites a partial one).
  - Encryption: scrypt keys, AES-256-CTR, HMAC-SHA-256, a password check
    (a wrong password is refused at once), the names encrypted by default.
  - Streamed files for pipes (`-so`, `-si`), with resynchronisation after
    damage.
  - Multi-volume sets: `-v` lists of sizes, `-mvdir=DIR[:SIZE|:full]`
    destination folders, `-mvsearch=DIR` search folders; volumes are
    recognized by their header; an update adds new volumes.
- The zx version is `lib/src/version.dart` (`zxVersionString`).
- The Split handler leaves `x.zx.001` to the zx handler.
- **zcm** (experimental, `lib/src/codec/zcm`): a family of context mixing
  codecs in nine levels, from a fast nibble model (about 0.6 MB/s) to
  paq8px style model sets with text, x86 and byte history models (levels
  6 to 8) and a level 9 that adds PPMd and an optional LSTM (after cmix).
  Deterministic (integer models, IEEE-exact float code for the LSTM,
  golden hashes in the tests), the memory budget stored in the stream,
  independent segments coded on worker isolates
  (`zcmCompressParallel`), automatic settings from the machine
  (`zcm_auto.dart`), `tool/zcm_bench.dart`. Codec id 0x10000 for the .zx
  registry (experimental range). Credits to paq8, paq8px and cmix in
  LICENSE and README.

## 0.4.0

- Firmware and disk image formats, read only, in the command line tool
  and `ZxArchive`: Reolink pak, U-Boot uImage (payload decompressed),
  device trees (nodes, properties and a `.dts`), cpio, ISO 9660 (Joliet,
  Rock Ridge, El Torito, zisofs), UDF, SquashFS, cramfs, JFFS2, UBI,
  UBIFS, MBR and GPT disk images, FAT and ext2/3/4. New codecs for them:
  LZO, LZ4, zstd and a zlib helper.
- Nested archives (zx extension): container formats (pak, uImage, UBI,
  MBR, GPT) mark their items as images. `-snest[N]` for `l`, `t`, `x`
  and `e` shows an archive as one tree in which every item that is an
  archive or an image (a container item, or any item whose first bytes
  match a known signature) is a folder with its contents, down to N levels
  (default 4); a folder whose archive holds a single archive shows that
  one directly (a firmware's `rootfs/` holds the UBIFS files). Without the
  switch nothing changes.
- `ZxArchive.open(path, flatten: true, maxDepth: 4)`: the same tree in the
  library (`ZxItem.nestedFormat`, `ZxItem.nestChain`), with extract,
  test, readBytes and extractToTemp; `ZxArchive.openNested(item)` opens
  an item as an archive (in place through the handler's item stream, or
  from a temporary copy), with `parent` and `nestPath`; `close()` deletes
  the temporary files. Nested and flattened archives are read only.
- Hard links are extracted as hard links (`ln`, `mklink /H`), or as
  copies where the file system has none, by the command line tool (which
  printed "Cannot create hard link") and by the library (which copied).
- zpaq journaling archives, read and write, in the command line tool,
  `ZxArchive` and the app (format `zpaq`, `.zpaq`, `application/x-zpaq`),
  with the engine vendored from zpaq-flutter (`lib/src/zpaq`,
  `tool/sync_zpaq.sh`). Every update appends a version: deduplicated
  fragments, deletions recorded, renames without recompression, the old
  versions untouched. `-mversion=N` lists, extracts and tests the archive
  as of version N (`l -slt` prints `Versions` and each item's `Version`);
  `ZxArchive.open(path, version: N)`, `ZxArchive.versions` and
  `ZxVersion`. Methods 0 to 5 (`-mx`, default 1) or a zpaq method string
  (`-mm=`), encryption of new archives as zpaq `-key` (`-p`), the
  zpaqfranz hashes and CRC-32. Checked both ways against zpaq 7.15 and
  zpaqfranz.
- `ZxArchive.probeNested(item)`: the format of an item as the signatures
  at its start say (an item of a container is tried with the full
  detection), read in the background isolate; `ZxVersion` is exported.
- The app: nested archives. Double click, Enter or "Open as archive" on
  a file that is an archive (a firmware section, a partition, an ISO in a
  tar, a zip in a 7z...) opens it as a new level; a level that holds a
  single archive shows that one (a pak's `rootfs` shows its UBIFS files).
  The path bar shows the chain (`firmware.pak > rootfs > etc > init.d`)
  with a mark at each archive boundary, the title bar too; Back and Up
  leave the level at the item it was opened from. Nested levels are
  read-only (the actions say why); extract, test, preview and "Open with
  default program" work in them. Other files still open with their
  program.
- The app: View, "Show inner filesystems" (saved, off by default) opens
  archives with their nested file systems as folders, read-only.
- The app: a version selector for zpaq archives in the status bar and in
  the Archive menu ("Show version"), with the date of each version; an
  older version is shown read-only.
- The app: icons for disk, firmware and file system images and for the
  sections of containers; the Info dialog shows the nesting chain, the
  formats and the container details (the MTD table of a pak, the uImage
  header), the item properties the details of a section.

## 0.3.0

- zx, a desktop archive manager (Flutter, `app/`) for Linux, Windows and
  macOS on the `ZxArchive` API: folder tree, sortable file list with
  multi selection, path bar with history, quick filter, preview of text
  and images, open with the default program; extract (all, selection,
  with or without paths, overwrite questions), test, add (dialog and drag
  and drop), delete, rename, new folder, comment, new archives in every
  writable format with level, method, password, encrypted names and
  solid; password and progress dialogs with cancel; light and dark
  themes; recent archives.
- `zx_app --extract-to-folder <archive>...`: extracts each archive into a
  folder named after it, in a small window.
- Desktop integration at user level, from the settings or the command
  line (`--install-integration`, `--remove-integration`,
  `--integration-status`): on Linux a desktop entry with the archive MIME
  types, the default application in mimeapps.list (restored when switched
  off), a Nautilus script and nautilus-python extension and a Thunar
  custom action for "Extract to folder"; on Windows the HKCU ProgID,
  OpenWithProgids and an "Extract to folder" verb; on macOS the document
  types of the bundle.
- `tool/install_linux.sh` and `tool/uninstall_linux.sh`.

## 0.2.0

- New formats in the command line tool, each registered with 7-Zip's
  name, extensions and switches:
  - zip (and jar, zipx, docx, epub...): extract Store, Shrink, Reduce,
    Implode, Deflate, Deflate64, BZip2, LZMA, xz, PPMd with ZipCrypto and
    WinZip AES; create and update with Store, Deflate, BZip2, LZMA, xz and
    PPMd (`-mm=`), ZipCrypto or AES (`-mem=`, `-p`), `-mcu`.
  - tar: ustar, GNU and pax headers, long names, sparse files; writes GNU
    or pax (`-mm=gnu|pax|posix`).
  - gzip and bzip2 files (several members or streams).
  - LZH: every method lhasa decodes; writes lh5, lh6, lh7 and lh0.
  - ARJ: methods 0 to 4, both ways.
  - RAR: extracts RAR 2.9, 3.x and RAR5; creates RAR5.
- Codecs: Deflate and Deflate64 (zlib 1.3.1), BZip2 (bzip2 1.0.8), PPMd
  var.I, the LHA and ARJ codecs, the RAR codecs; SHA-1, ZipCrypto, WinZip
  AES, the RAR5 key derivation and BLAKE2sp. `zx i` lists them.
- Compressed tar archives as one archive: x.tar.gz, x.tgz, x.tar.bz2,
  x.tbz2, x.tar.xz, x.txz (and x.tar.lzma, x.tlz for reading) are listed,
  tested and extracted as tar archives (read in one pass, no temporary
  file), created by writing the tar straight into the compressor, and
  updated through a temporary tar. `-ttar` and the type chain
  `-ttar.gzip` do the same for any name; `-tgzip`, `-tbzip2`, `-txz` keep
  7-Zip's single level.
- Format names `Arj` and `Lzh` as 7-Zip writes them.
- Install notes for the `zx` command in the README.

## 0.1.0

- First version: a Dart port of the LZMA SDK 26.01 (the 7zr program).
  LZMA, LZMA2 and PPMd encoders and decoders with the SDK's output; the
  x86, PPC, IA64, ARM, ARMT, ARM64, SPARC and RISCV branch filters, BCJ2,
  Delta, SWAP2, SWAP4; AES-256 and 7zAES.
- The 7z handler: reading, writing and updating archives (solid blocks,
  filter analysis, header compression and encryption, anti items), byte
  for byte the archives 7-Zip writes with the same switches.
- The xz handler (all checks, filters, multi-block and multi-stream files),
  the lzma and lzma86 handler, split volumes.
- Isolate based API: `SevenZipArchive` (list, extract, test, readFile, add,
  delete, rename) with progress and cancellation, xz and lzma file helpers,
  in memory helpers.
- Parallel xz compression in worker isolates, with the same bytes as
  `7z a -txz -mmt=N`.
- The `7z` command line tool with 7zr's commands and switches.
