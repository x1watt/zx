# zx command line reference

Detailed reference of the zx command line (moved from the README). The README has the overview.

## Commands and switches

The package includes 7zr's command line as the `zx` program, with the same
commands and switches as 7-Zip:

```sh
zx <command> [<switches>...] <archive> [<files>...]
zx a -mx9 backup.7z docs/
zx x -psecret backup.7z -oout
zx l -slt backup.7z
zx a site.zip public/ -mm=deflate -mx9
zx a -psecret -mem=AES256 private.zip notes/
zx a src.tar.gz src/            # a tar written straight into gzip
zx x release.tar.xz -oout
zx a old.lzh docs/ -mm=lh7
zx t backup.arj
zx a backup.zpaq docs/          # a new version of a zpaq backup
zx l backup.zpaq -mversion=2    # as it was after version 2
zx a backup.zx docs/            # a new generation of a .zx archive
zx x backup.zx -mversion=2026-09-01 -oold   # as of a date
```

The format comes from the extension (`-t` chooses it: `-tzip`, `-ttar`,
`-tgzip`, `-tbzip2`, `-tLzh`, `-tArj`, `-tRar5`...), and the `-m`
switches are the ones 7-Zip has for that format.

**Compressed tar archives.** 7-Zip opens `x.tar.gz` as a gzip archive that
holds one file, `x.tar`. `zx` treats a tar inside gzip, bzip2, xz or lzma
as one archive when the names say so (`x.tar.gz`, `x.tgz`, `x.tar.bz2`,
`x.tbz2`, `x.tar.xz`, `x.txz`, `x.tar.lzma`, `x.tlz`..., or a stored name
ending in `.tar`): `l` lists the tar items (with a block for each level,
as 7-Zip prints nested archives), `x`, `e` and `t` read the tar in one
pass through the decompressor, `a` writes the tar straight into the
compressor, and `a`, `u`, `d` and `rn` on an existing archive decompress
the tar to a temporary file (in the `-w` folder or next to the archive),
update it and write the new archive in its place. `-m` switches go to the
compressor (`-mx`, `-mmt`...), except `-mm=gnu|pax|posix`, `-mtm`, `-mtc`,
`-mta`, `-mtp` and `-mcp`, which go to tar. `-ttar` opens any compressed
tar this way, and so does the type chain `-ttar.gzip` (7-Zip's order:
tar inside gzip). `-tgzip`, `-tbzip2`, `-txz` and `-tlzma` keep 7-Zip's
view of one compressed file.

**zpaq archives** are journals: every `a`, `u`, `d` or `rn` appends a new
version and never rewrites the old ones (the new file is the old one plus
the version). Files are cut into fragments and a fragment already stored
in any version is not stored again; unchanged files cost nothing, a
deleted file is recorded as a deletion, a renamed one reuses its
fragments. `l`, `x`, `e` and `t` show the last version, or the version N
with `-mversion=N` (`l -slt` prints `Versions` and each item's
`Version`); an archive opened at an older version is not updated.
Methods: `-mx=0` to `-mx=5` (zpaq's levels, default 1; higher values are
5) or `-mm=<zpaq method>` (`14`, `x4.3ci1`...), `-mfragment=N` (zpaq
`-fragment`), `-mhash=xxh64|sha1|off` (the zpaqfranz file hash, default
XXHASH64). `-p` encrypts a new archive as zpaq `-key` does (AES-256 in CTR
mode, scrypt); an encrypted archive has no signature and is recognized by
its `.zpaq` extension (or `-tzpaq`). The update runs on one thread
(`-mmt` is accepted and ignored). Archives stay readable and writable by
zpaq 7.15 and zpaqfranz, in both directions.

### The .zx format

`.zx` is zx's own container (specification: `docs/zx-format.md`, design:
`docs/zx-format-design.md`). The extension and the magic bytes
(`89 5A 58 0D 0A 1A 0A 00`) only say "zx can read this": every block
names its coder chain, so new codecs come without a new extension. Every
file states the oldest zx release that can read it and the features it
needs, and an older zx refuses cleanly ("needs zx 0.7.0 or later") before
reading any data.

- **Codecs**: LZMA2 (the default for now: the default chain will be
  chosen by benchmarks), LZMA, PPMd (var.H), PPMd8 (var.I), BZip2,
  Deflate, zpaq (context mixing, one zpaq block per zx block) and store,
  after the filters BCJ, ARM, ARMT, ARM64, PPC, SPARC, IA64, RISCV and
  Delta; zstd, LZ4 and LZO1X are read. Experimental codec families
  register in their own id range (`registerZxCodec`): **zcm** (id
  0x10000), context mixing in nine levels from about 0.6 MB/s (level 1)
  to paq8px style models (levels 6 to 8, 12 to 22 KB/s) and level 9 with
  PPMd and an optional LSTM (`-m0=zcm:level=3`, `-m0=zcm:cmix:mem=4g`;
  `lib/src/codec/zcm`, `docs/performance.md`). An archive that uses it
  can only be read by the zx version that wrote it or a later one.
- **Compression settings** (zx switches, not in 7-Zip): `-m0=zcm:auto`
  chooses the zcm level, its memory and the number of workers for this
  machine and this input, and prints the choice before compressing
  (`zcm level 6, 1.2 GiB, 2 threads, estimated 3 min`; `-bb1` adds the
  machine, the budget and the reason). The choice is the strongest level
  whose estimated time fits `-mtime` (`90s`, `10m`, `2h`, `1h30m`, or the
  presets `fast`, `balanced` (the default) and `max`, about 500, 100 and
  10 KB/s of input, and at least 5 s, 30 s and 5 min) within the memory zx may use: `-mmem=SIZE`, or 75% of
  the available memory and at most the available memory less 1.5 GiB
  (the default of `-mmemuse`, whose estimate the choice uses, so the
  memory guard never has to cut its workers). The workers each code one
  block (`-mmt`, `-mbs`, `-mmemuse` bound the choice when given). `-mcal` measures this machine first (a quarter of a
  second) instead of the nominal speeds of `docs/performance.md`.
  `-mtime` or `-mcal` without a method means `-m0=zcm:auto`. With a
  fixed level, `-mmem` is the model memory of each block and
  `-mlstm[=CELLS/LAYERS/HORIZON]` adds the LSTM of level 9 (with auto it
  sizes the LSTM when it is chosen; `-mlstm-` never chooses it). `-mx`
  takes names: with zcm `fast` (2), `normal` (4), `max` (6), `ultra` (8)
  and `cmix` (9, with the LSTM), with the other methods `store` (0),
  `fastest` (1), `fast` (3), `normal` (5), `max` (7), `ultra` (9). The
  archive stores plain settings (`zcm:6:m1024`), so any machine decodes
  it; decompression takes about as long as compression.
- **Blocks** of 16 MiB (`-mbs=4k..64m`), solid by default (`-ms=off`: a
  file per block), coded in parallel by worker isolates (`-mmt`; by
  default as many as half the processors). The workers of a write, an
  extraction or a compaction keep their estimated memory (from the codec
  settings: the LZMA dictionary, the PPMd model, the zpaq method, the zcm
  budget) under `-mmemuse=SIZE` (`4g`, or `p50` for half the RAM), by
  default 75% of the available memory and at most the available memory
  less 1.5 GiB; fewer blocks are coded at once when they would not fit. A damaged block fails only the files that use it; every block
  has a check (`-mcheck=xxh64|crc32c|sha256|blake2sp|none`).
- **Generations**: every `a`, `u`, `d` or `rn` appends a generation in
  place, with its time; the old bytes are never rewritten, and an
  interrupted update is ignored and overwritten by the next one. `l`, `x`,
  `e`, `t` read any generation: `-mversion=3`, `-mversion=2026-09-01`,
  `-mversion="2026-09-01 14:30"` (local time, the last generation up to
  the end of that day or minute). `l -mgenerations` lists them, `l
  -mtimeline=path` lists the versions of one file with the generation
  (and date) that wrote each and the one that replaced or deleted it.
  `a -mcompact[=N] x.zx` (without file names) rewrites the archive with
  the data of the last N generations only (1 by default; blocks used in
  part are repacked); `-mcompact` with an update compacts after it. `l
  -slt` shows `Wasted`, the bytes a compaction frees.
- **Dedup** (on by default, `-mdedup=off`): every file is cut into chunks
  of about 64 KiB where its content says (zpaq's fragmenter,
  `-mchunk=4k..4m`), and a chunk already stored, in this update or in an
  earlier generation, is stored once; a file with the size and SHA-256 of
  a stored one reuses its data at once. Copies, renamed or moved files,
  files sharing parts and data added again later cost almost nothing (a
  second version of a 7 MB source tree added as a new generation: 0.3 MB).
  The archive keeps a table of its chunks for the next updates; it is
  left out of a clear index of an encrypted archive.
- **Hashes**: every file has its SHA-256 (sorted in a lookup table) and a
  TLSH digest (similar files, `ZxArchive.findSimilar`).
- **Encryption**: `-p` (scrypt, AES-256-CTR, HMAC-SHA-256); the names are
  encrypted too unless `-mhe=off`. A wrong password is refused at once.
- **Streamed**: written to a pipe (`zx a -tzx -so x.zx dir | ...`) the
  file has inline records, and `zx x -tzx -si` reads it in one pass.
- **Volumes**: `-v` (repeat it for a list of sizes, the last one
  repeating: `-v4g -v25g`), `-mvdir=DIR[:SIZE|:full]` (destination
  folders in order, each with a budget or until its disk is full),
  `-mvsearch=DIR` (folders where volumes are looked for when reading;
  volumes are recognized by their header, whatever their names). An
  update of a set adds new volumes and leaves the old ones as they are.

```sh
zx a -m0=PPMd8:o=8:mem=256m notes.zx notes/
zx a -mf=ARM64 -m0=LZMA2:d=64m firmware.zx build/
zx a -m0=zcm:level=6 -mmt2 texts.zx texts/
zx a -m0=zcm:auto -mtime=2h -mmem=4g corpus.zx corpus/
zx a -mtime=max -mcal -bb1 notes.zx notes/
zx a -mx=ultra -m0=zcm -mmem=1g logs.zx logs/
zx a -v4g -v25g -mvdir=/mnt/disk1:100g -mvdir=/mnt/disk2:full big.zx data/
zx l -mvsearch=/mnt/disk2 /mnt/disk1/big.zx.001
zx l -mtimeline=docs/plan.txt backup.zx
```

In the library: `ZxArchive.create`, `open(version:, date:,
searchDirs:)`, `add`, `delete`, `rename`, `extract`, `test`, `compact`,
`timeline`, `findBySha256`, `findSimilar`, and `ZxOptions.volumeSizes`,
`volumeDirs` and `compression`: `ZxCompression.auto(timeBudget:, speed:,
memoryBudget:, calibrate:)` or `ZxCompression.manual(zcm: ZcmOptions(...))`
/ `manual(chain: 'BCJ LZMA2:d=64m')`. `ZxArchive.estimate(sources,
options:)` tells, without compressing, what an update would choose and
cost: the zcm level, threads, estimated time and peak memory, a range of
output sizes (from a 64 KiB sample of the input, which also measures this
machine's speed) and warnings (more memory than the machine can spare,
hours of work); its `compression` pins those settings for the update.
`ZxOptions.dedup` and `memoryLimit` give `-mdedup` and `-mmemuse`.
The synchronous building blocks (`ZxWriter`,
`ZxArchiveReader`, `ZxHandler`, `Tlsh`) are exported by `package:zx/zx.dart`.

### Self-extracting archives: `-sfx`

`zx a -sfx[CPUS] NAME files...` writes `NAME.zx.sfx` (the name gets
`.zx.sfx` when it has another ending): a .zx archive behind a small
POSIX sh program, which extracts it on a Linux machine where zx is not
installed:

```
zx a -sfx backup docs/            # backup.zx.sfx, for x86_64 and aarch64
zx a -sfxall -psecret backup docs/   # every CPU; encrypted
zx a -sfxx86_64,riscv64 -m0=zcm:auto backup docs/

sh backup.zx.sfx                  # extract here (./backup.zx.sfx too)
sh backup.zx.sfx -o out -y        # into out/, overwriting
sh backup.zx.sfx -l               # list; -t tests; -h help
sh backup.zx.sfx -psecret docs/a.txt   # one file, password given
```

- `CPUS`: a list of `x86_64`, `aarch64`, `riscv64` and `arm` (32-bit,
  hard float) separated by commas, or `all`; by default x86_64 and
  aarch64. Each CPU adds an engine of 97 to 125 KB; the decoder adds
  433 KB, whatever the CPUs. A machine of another CPU gets a message
  (zx itself still reads the archive).
- The archive is an ordinary .zx file after the stub: `zx l`, `zx x` and
  `zx t` read `NAME.zx.sfx` (and the app opens it), but it can not be
  updated: write a new one.
- What the decoder reads: store, LZMA, LZMA2, zcm (every level, the LSTM
  and the dictionary), the branch filters and Delta; encryption; solid
  and deduplicated blocks; the CRC-32C, xxHash64 and SHA-256 checks. zx
  refuses `-sfx` with another codec (PPMd, zpaq, BZip2...), BLAKE2sp
  checks, volumes, a pipe, or a zcm model above 2 GiB (`-mmem=2g`): the
  decoder runs in 32-bit WebAssembly. Use the default (LZMA2) for big
  archives: the decoder is interpreted, LZMA2 extracts at several MB/s,
  zcm at about 110 KB/s at level 1, 21 KB/s at level 2, 1.4 KB/s at
  level 6 and 0.3 KB/s at level 9 (docs/performance.md).
- The stub needs only `sh`, `uname`, `dd`, `chmod` and `mkdir` (or
  `mktemp`): it copies the engine of the machine's CPU into a temporary
  folder where a program may run (`$TMPDIR`, `/tmp`, `/var/tmp`,
  `/dev/shm`, the home folder or the current folder) and removes it at
  the end. Symbolic links are created after the files, and nothing is
  written through a link or outside the output folder.

### Nested archives

Firmware and disk images hold images inside images: a Reolink pak holds a
uImage kernel and UBI images whose volumes are UBIFS file systems, a disk
image holds FAT and ext partitions. By default `zx` behaves as 7-Zip and
opens one level: `zx l firmware.pak` lists the sections. The zx switch
`-snest[N]` (not in 7-Zip) shows the whole thing as one tree for `l`, `t`,
`x` and `e`: every item that is itself an archive or an image becomes a
folder holding its contents, down to N levels (default 4):

```sh
zx l -snest firmware.pak        # loader, fdt/..., kernel/..., rootfs/bin/...
zx x -snest firmware.pak -oout  # out/rootfs/ holds the root file system
zx t -snest disk.img
```

The items of the container formats (pak, uImage, UBI, MBR, GPT) are
always tried; any other item is tried when its first bytes match the
signature of a known format (so an ISO inside a tar opens, a text file
never does). A folder whose archive holds a single archive shows that one
directly (`rootfs/` holds the UBIFS files of the only UBI volume); a
compressed file or a device tree inside a file system (`x.gz`, `x.dtb`)
stays a file. `-t` chains work as before. Symbolic links of firmware file
systems often point up (`../bin/busybox`) or are absolute, which 7-Zip
refuses by default: add `-snld20` to create them.

The library does the same: `ZxArchive.open(path, flatten: true)` lists,
extracts, tests and reads the tree (`ZxItem.nestedFormat` marks the
folders of nested archives), and `archive.openNested(item)` opens one
item as an archive of its own, with `parent` and `nestPath` to go back.
Both are read only; `close()` deletes the temporary copies made for
formats without random access to their items (7z, rar).

Hard links (tar, cpio, SquashFS, UBIFS, ext...) are extracted as hard
links, or as copies where the file system has none.

`ZxArchive` handles zpaq like the other formats (`ZxArchive.create(
'backup.zpaq', sources)`, `add`, `delete`, `rename`, `extract`, `test`,
`readBytes`; `ZxOptions.method` is the zpaq method, `password` encrypts a
new archive). `archive.versions` lists the versions (`ZxVersion`: number,
time, added, deleted, packed size) and `ZxArchive.open(path, version: 2)`
opens the archive as it was after version 2, read only:

```dart
final a = await ZxArchive.open('backup.zpaq');
print('${a.numVersions} versions');
final old = await ZxArchive.open('backup.zpaq', version: 1);
await old.extract('/restore-v1');
```

### Database (zxdb) and `zx sql`

A `.zx` archive can hold a database next to its files (zxdb,
docs/zxdb-design.md): SQL tables in SQLite's dialect, key-value stores,
metadata tables keyed by content (descriptions, tags, subtitles,
screenshots) and read-only system tables over the archive (`zx_files`,
`zx_generations`, `zx_file_history`, `similar()`, `fts_search()`). Every
commit is a generation of the archive, so any table can be read as it was
(`SELECT ... FROM t AS OF '2026-09-01'`). The SQL reference is
docs/zxdb-sql.md.

`zx sql` (a zx extension command) runs SQL on it, like the `sqlite3`
program: statements given on the command line run in order; without them
it reads statements from the standard input, an interactive shell with
line editing and history on a terminal. The output modes and the dot
commands are sqlite3's (`.tables`, `.schema`, `.indexes`, `.mode
list|csv|json|line|table|box|markdown|quote|tabs`, `.headers`, `.import`,
`.export`, `.read`, `.param`, `.timer`...), plus `.asof GEN|DATE` (the
session reads an older generation), `.generations`, `.kv`, `.vacuum
[ultra]`, `.import-arca` / `.export-arca DIR` (arca manifests, subtitles
and previews) and `.import-sqlite` / `.export-sqlite FILE` (SQLite
database files, read and written by a pure Dart implementation of the
SQLite file format):

```sh
zx sql notes.zx "CREATE TABLE t (id INTEGER PRIMARY KEY, body TEXT)"
zx sql notes.zx "INSERT INTO t (body) VALUES ('first')"
zx sql -table notes.zx "SELECT * FROM t"
zx sql -json backup.zx "SELECT path, size FROM zx_files WHERE size > 1e6"
zx sql backup.zx "SELECT path, distance FROM similar('docs/a.pdf', 20)"
zx sql notes.zx ".export-sqlite notes.db"      # sqlite3 notes.db works
zx sql notes.zx < script.sql                   # a script, errors with lines
zx sql notes.zx                                # the shell (.help)
```

From Dart, `ZxDatabase.open(path)` gives the synchronous API (`db.sql`,
`db.kv(name)`) and `ZxDatabaseAsync.open(path)` the same in a worker
isolate for Flutter apps; `sqliteImport` and `sqliteExport`
(`lib/src/db/sqlite_io/sqlite_io.dart`) move tables between a session
and a SQLite file.

### Part sets: `zx parts`

    zx parts split [-size=95m] [-o DIR] FILE
    zx parts check MANIFEST
    zx parts join MANIFEST OUT
    zx parts list MANIFEST

`split` cuts FILE into parts of SIZE bytes (suffixes k, m, g; default
95m, under the 100 MB a GitHub file may have) named FILE.001, FILE.002,
... and writes the manifest FILE.parts (JSON: the name and size of the
whole, the part size, and each part's file, size and SHA-256). Any file
can be cut (a database, an archive with later generations); the parts are
plain slices, not volumes. `check` verifies sizes and SHA-256 sums,
`join` writes the whole file back, `list` shows the parts.

    zx parts warm MANIFEST -sql=SQL [-sql=SQL ...] [-sqlfile=FILE]
                  [-min=2] [-max=8m] [-block=64k]

records the warm set of a database in parts: it runs each query cold and
writes into the manifest the blocks that opening the database reads and
that at least `-min` queries share, up to `-max` bytes, in blocks of
`-block` (the web engine's, 64 KiB). The web version fetches them in
parallel when it opens the set, so the first questions skip the upper
levels of the trees. Give it a few dozen queries of the kinds the app
asks, with different values (other days, other titles).

A set is read in place, read only: `zx sql FILE ...` opens the database
of FILE.parts when FILE is missing, and `zx l FILE.parts` (or `x`, `t`)
reads the archive through the manifest. The web version opens the URL of
a manifest and reads only the ranges of the parts a query needs; a part's
file in the manifest may be a relative URL such as
`../other-site/FILE.012`, so a set larger than one site can hold is
spread over several sites of the same origin (docs/architecture.md,
section 21).

### Signed generations: `zx seal` and `-msign`

A .zx archive can be sealed with NOSTR keys (docs/zx-format.md section
17): each generation is signed by the admin or a maintainer, and anyone,
without the password, sees whether the archive was changed after that.
Keys are given as an nsec, 64 hex digits, `@FILE` (its first line) or,
with an empty value, the environment variable `ZX_NSEC`, so that they are
not on the command line.

```sh
zx a -msign=@admin.nsec book.zx chapters/      # a new archive, sealed: the key is its admin
zx seal -sign=@admin.nsec -add=npub1... book.zx # a maintainer (also -remove=, -rule=admin)
zx u -msign=@maint.nsec book.zx chapters/      # a maintainer's update, signed
zx seal book.zx                                # who signed what (quick check)
zx seal -full book.zx                          # every byte checked, exit code 1 if changed
zx l -slt book.zx                              # the "Seal" property
zx l -mverify=strict book.zx                   # shown as of the last valid seal
zx seal -sign=@admin.nsec -activate old.zx     # seal an archive with a history
zx seal -sign=@admin.nsec -off book.zx         # switch sealing off
```

An update without a key to a sealed archive is written with an unsigned
("pending") seal, until an allowed key signs a later generation; a key
that is neither the admin nor an allowed maintainer is refused. The admin
role is handed over in two steps: the new admin prints its acceptance
(`zx seal -acceptance=@new.nsec book.zx`), the admin writes it
(`zx seal -sign=@admin.nsec -admin=npub1... -accept=HEX book.zx`). A
compaction (`-mcompact`) needs the admin key, as it seals the rewritten
archive again. Volume sets can not be sealed.

### Finding files: `zx index` and `zx search`

`zx search` finds files inside .zx archives the way a web search does:
type the archive, then what you are looking for. It looks for words in
file names and inside files, and for a picture by how it looks.

#### In two steps

1. **Index the archive, once.** zx reads every file one time and keeps
   what it learns inside the archive. Later additions (`zx a`, `zx u`)
   are indexed by themselves.

   ```sh
   zx index docs.zx
   ```

2. **Search, as often as you like.**

   ```sh
   zx search docs.zx antenna
   ```

Without step 1, `zx search` still finds file names and exact copies of
a file, and says what to type to search inside the files.

#### Typing what you look for

Put the archive first, then the words, as in a web search:

| You type | It finds |
|---|---|
| `antenna` | files with this word |
| `radio antenna` | files with both words, in any order, anywhere |
| `"digital voice"` | these words together, in this order |
| `dipole OR yagi` | files with either word |
| `radio NOT antenna` | files with radio, but not antenna |
| `report*` | words that start with report: report, reports, reporting |
| `"radio log" 2026` | the phrase and the word |

Big or small letters and accents do not matter: `informacao` finds
`informação`, `ZX` finds `zx`. A file name counts too: `antenna` finds
`antenna-notes.txt` even when the word is not inside it.

Put a **file** instead of words to find that file in the archive:

```sh
zx search photos.zx holiday.jpg      # the same picture, even resized, turned or in another format
zx search backup.zx contract.pdf     # is this file in the backup? (exact copy, or similar bytes)
```

#### Examples, with what they print

```text
$ zx index trip.zx
Indexed sha1, text, image: 8 files, 95 KiB read in 0.3 s

$ zx search trip.zx antenna
Match Size  Gen  Path
text   127    1  Trip/notes/packing-list.txt

$ zx search trip.zx radio
Match Size  Gen  Path
name   201    1  Trip/notes/radio-log.md
text    68    1  Trip/README.md
text   127    1  Trip/notes/packing-list.txt

$ zx search trip.zx radio NOT antenna
Match Size  Gen  Path
name   201    1  Trip/notes/radio-log.md
text    68    1  Trip/README.md

$ zx search trip.zx "digital voice"
Match Size  Gen  Path
text   201    1  Trip/notes/radio-log.md

$ zx search trip.zx photo_from_my_phone.jpg
Match              Size  Gen  Path
image 6           40388    1  Trip/photos/IMG_2041.jpg
image 10           7361    1  Trip/photos/thumbs/IMG_2041_small.png
image turned 14   12780    1  Trip/photos/IMG_2041_portrait.gif
image mirrored 20 11350    1  Trip/photos/thumbs/mirror_print.bmp
```

More to try:

```sh
zx search docs.zx radio antenna            # both words
zx search docs.zx dipole OR yagi           # either one
zx search docs.zx report*                  # report, reports, reporting...
zx search 2025.zx 2026.zx antenna          # several archives at once
zx search docs.zx antenna -n=5             # at most 5 files of each kind
zx search photos.zx cat.jpg -json          # one JSON object per line, for scripts
zx search docs.zx antenna -mversion=3      # the archive as it was at generation 3
zx search docs.zx antenna -mversion=2026-09-01   # ... or on a date
zx search docs.zx -like=report.pdf         # files with bytes similar to report.pdf
zx search docs.zx -sha256=9f86d081...      # the file with this SHA-256
```

#### What the Match column says

| Match | Meaning |
|---|---|
| `name` | the file name has the words |
| `text` | the words are inside the file |
| `sha256`, `sha1` | the same file, byte for byte |
| `image 12` | the same picture: 12 of 256 bits differ (up to 31 is the same picture) |
| `image turned 14`, `image mirrored 20` | the same picture, turned by 90 or 180 degrees, or mirrored |
| `image points 40` | the picture cropped, framed or edited: 40 points agree (needs `image:good` or `image:best`) |
| `tlsh 35` | not the same file, but similar bytes: the lower, the closer |

The exit code is 0 when something was found, 1 when nothing was, 2 on an
error, so scripts can test it: `zx search backup.zx contract.pdf && echo
"already backed up"`.

#### Choosing what to index: `-mindex=`

`zx index ARCHIVE` with nothing else indexes the words, the pictures
and the SHA-1 of every file: what most people want. To choose, add
`-mindex=` and one or more of these words, separated by commas:

| `-mindex=` | What it adds | Cost |
|---|---|---|
| `text` (or `words`) | words inside text files: txt, md, html, xml, source code, the first MiB of each | about half the compressed text |
| `image` (or `pictures`) | pictures (JPEG, PNG, GIF, BMP) by how they look: found at any size or format, lighter or darker, turned 90 degrees or mirrored | 65 bytes a picture |
| `image:good` (or `good`) | also a picture cropped (a quarter, often a half cut away), in a frame, in a screenshot, turned at any angle | about 2 KB a picture |
| `image:best` (or `best`) | also a picture with text or a logo on top, or inside a collage | about 7 KB a picture, slower; asks first |
| `image:normal` | back to plain `image`: removes good and best | frees their space at the next compaction |
| `sha1` | the SHA-1 of every file, for `zx search -sha1=` | 20 bytes a file |

```sh
zx index docs.zx                            # words, pictures, SHA-1
zx index docs.zx -mindex=text               # words only
zx index photos.zx -mindex=image:good       # pictures, also cropped or framed
zx index photos.zx -mindex=text,image:good  # words and good pictures
zx index photos.zx -mindex=image:best       # says the cost, then asks: Go on? (y/N)
zx index photos.zx -mindex=image:best -y    # without asking (scripts must add -y)
zx index photos.zx -mindex=image:normal     # remove good and best again
zx index photos.zx -mstatus                 # what is indexed, and is it up to date?
zx index photos.zx -mreindex                # forget it and index again from nothing
zx a -mindex docs.zx docs/                  # make an archive and index it at once
zx a -mindex=image:good photos.zx new/      # add files, index them with good pictures
```

The switches can also be written `-index=`, `--index=`, `-status`,
`--yes`. A switch zx does not know gets a suggestion:

```text
$ zx index docs.zx -minedx=text
Unknown option: -minedx=text
Did you mean -mindex=text ?
See the switches and examples: zx index -help

$ zx index docs.zx -mindex=imgae
Error: unknown index "imgae"; did you mean image ? (choose from: all, sha1, text, image, image:normal, image:good, image:best)
```

And a search that could have found more says how:

```text
$ zx search notes.zx antenna
Note: only file names were searched in notes.zx. To search inside the files too, index it once: zx index notes.zx
Nothing found.
```

`zx index -help` and `zx search -help` print all of this, with examples.

#### Details

An index is made only when asked (`zx index`, or `-mindex` on `zx a` and
`zx u`), because it makes the archive larger. It reads only content not
indexed yet (a content stored twice is read once), commits a batch at a
time (an interrupted run keeps what it saved) and rewrites no data: each
batch is a small database generation. Once an archive has an index,
every later update adds what it wrote, so it stays up to date without
the option. A multi-volume archive has no database: `zx index` refuses
it with a warning, and `zx search` finds files in it by name, SHA-256
and similar bytes only.

The `text` index reads UTF-8 (the default), UTF-16 with a BOM, Latin-1
when the bytes are not UTF-8, HTML and XML without their tags, scripts
and styles; the first MiB of each file. Images, audio, video, archives
and executables (by extension) and files with NUL bytes are not read.
The files whose name matches come first, then the best text matches
(BM25). On the zx sources (15 MiB of text in 812 files) the index took
3 s and 4.1 MB, about half the compressed archive; positions (for
phrases) are about two thirds of it. PDF, docx, odt and epub come later
(docs/plan-find.md).

The `image` index keeps a PDQ hash (Meta's perceptual hash, 256 bits) of
every JPEG (baseline and progressive), PNG, GIF and BMP, decoded by zx
itself, only its brightness and at most 512 px a side (a large JPEG is
read from its DC terms only), turned as its EXIF orientation says. Very
plain pictures (one colour, a gradient) are not compared. A 12 MP JPEG
takes about 90 ms to read (15 ms when progressive), a 12 MP PNG 0.7 s.

`image:good` and `image:best` keep **feature points** of each picture
(corners and the pattern around them, as ORB) and find a picture whose
points agree on one placement, scale and angle:

| | `image:good` | `image:best` |
|---|---|---|
| Also finds | crops (19 of 20 with a quarter cut away, 17 of 20 with half), a picture in a frame or a screenshot, turned at any angle | also text or logos on top (17 of 20), a picture inside a collage (16 of 20 at 40% of its side, 11 of 20 at 25%) |
| Keeps | 64 points of the picture at 512 px a side, about 2 KB a picture | 256 points at 1024 px, about 7 KB a picture |
| Indexing | about 15 ms a picture more (40 ms for a JPEG of 1000 to 2000 px, read again more sharply) | about 75 ms a picture, a 12 MP JPEG decoded in full |
| A search | about 0.06 ms a picture (6 s for 100,000) | about 0.7 ms a picture (7 s for 10,000) |

Measured on 20 photos and 380 variants of them; no unrelated photo was
matched (at most 5 and 7 points agree, against 8 and 10 needed). The
search uses the highest level the archive has.

A FILE is an argument that is a file on disk but not a .zx archive
(`-file=` for a name that is one); any other argument is a word.
`-n` (20) bounds the files of each kind, `-mmaxdist` (100) the TLSH
distance of similar files.

From Dart, on an open archive: `ZxArchive.index()`, `indexStatus()` and
`search(words:, bytes:, file:)`, which gives the hits (path, how each
matched, distance) and notes for what could not be searched; `add` keeps
an index up to date. Lower down: `ZxContentIndexer.run(db, archive, [ZxSha1Extractor(),
ZxTextExtractor(), ZxImageExtractor(), ZxImagePointsExtractor(level)])`,
`ZxContentText.search(snapshot, query)`, `ZxContentImages.search(snapshot,
hashes)`, `ZxContentPoints.search(snapshot, level, points)`,
`zxDecodeLuma`, `ZxPdq.hashes` and `ZxFeaturePoints.detect` / `inliers`
(`lib/src/image`) and
`ZxContentIndexer.status` (`lib/src/db/index/content_index.dart`);
`ZxMetaSchema.lookupFingerprint(snapshot, 'sha1', digest)` gives the
contents with a fingerprint. In SQL the fingerprints are rows of
`zx_fingerprints` (algorithm `sha1`, the 20 byte digest as the value).

### The README of an archive: `zx readme`

An archive describes itself with a `README.md` at its top (and each folder
with its own), as a git repository does; docs/readme.md has the details.
Every image and linked file of it must be an entry of the archive: links to
other places (http, https, mailto) are allowed, images from other places
are never fetched. `zx readme` (a zx extension command, every format)
prints the README, and `-check` reports what can not work (exit code 1):

```sh
zx readme project.zx                 # the README at the top
zx readme project.zip docs           # the README of the folder docs
zx readme -check -all project.zx     # check every README of the archive
```

### Virtual drives: `zx mount`, `zx umount`, `zx mounts`

`zx mount ARCHIVE MOUNTPOINT` mounts an archive as a read-write drive
(Linux FUSE 3, Windows WinFsp), `zx umount MOUNTPOINT` writes the pending changes and
unmounts, `zx mounts` lists the drives and keeps the table of drives to
mount at login or boot (`enable-boot`, a per-user systemd unit). See
docs/mount.md.

### Installing

- With the Dart SDK: `dart pub global activate --source path <repo>` puts
  a `zx` command on the PATH (in `~/.pub-cache/bin`, which must be on it).
- Without it: copy a binary from `dist/` (or from a release) into a
  folder on the PATH, as `zx` (`zx.exe` on Windows), and make it
  executable (`chmod +x`).
- On Android the app is `zx.apk`, attached to each release (or built
  with `tool/build_apk.sh`); the command line is `zx`, the desktop app
  `zx-gui`.

Native binaries (no Dart SDK needed to run them):

| File | Platform |
|---|---|
| `zx-linux-x64`, `zx-linux-arm64` | Linux |
| `zx-windows-x64.exe`, `zx-windows-arm64.exe` | Windows |
| `zx-macos-arm64`, `zx-macos-x64` | macOS (Apple silicon, Intel) |

The GitHub workflow `.github/workflows/release.yml` builds all six on
native runners and attaches them to the release when a `v*` tag is pushed.
Locally, `tool/build_binaries.sh` writes them to `dist/`: the Dart SDK
cross-compiles only to Linux, so from Linux it builds the two Linux
binaries, plus `zx-windows-x64.exe` when `DART_WINDOWS` points to a
Windows Dart SDK and wine is installed; on a Mac it builds that Mac's
binary. Without a binary, `dart run zx:zx ...` runs the same program from
source.

