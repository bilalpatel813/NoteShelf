# NoteShelf storage, integrity, backup and recovery (Phase 3)

> **Verification status:** this phase was written in a sandbox with no
> Flutter/Dart SDK (the SDK hosts are unreachable there). The code parses
> (tree-sitter syntax check) but **has not been compiled, formatted, analysed or
> run**. Run `dart format --language-version=3.3 lib test`, `flutter analyze` and `flutter test` before
> relying on it. See "Testing" below.

## Layout (unchanged)

```
BookNotes/
  library.json          registry (which books exist + shelf snapshot)
  recovery-log.json     NEW  recent repair/recovery events (advisory)
  Books/<Folder>/       booknotes.json + <Heading>-NNN.txt pages + cover
  Books/.restore-*/     NEW  hidden staging for imports/restores (see below)
  Trash/<Folder>-<ms>/  deleted internal books, purged after 30 days
```

Backends are unchanged: `IoBackend` (Windows, Android app-private) and
`SafBackend` (Android SAF) behind `StorageBackend`.

## Safe writes

| Case | Behaviour |
|---|---|
| `IoBackend` overwrite | temp file + rename (atomic); retried on Windows lock errors (codes 5/32/33) for rename, delete and folder moves |
| `SafBackend` overwrite | SAF providers truncate in place, so a complete `<name>.bntmp` copy is written first and removed after. An interrupted write leaves the full text in `.bntmp`; the checker offers to recover it |
| Page renumbering | unchanged two-phase rename through `.<pageId>.bntmp` |
| ZIP import | now staged: files go to `Books/.restore-*`, then one rename into place. A crash can no longer leave a half-imported book that the next scan adopts. Leftover staging folders are deleted at start-up |

## Metadata versioning

`booknotes.json` carries `schemaVersion` (current = 1; `metadata_schema.dart`).

* No version (v0): validated, migrated in memory, original copied to
  `.booknotes.json.v0.bak` first, then rewritten as v1. If the backup cannot be
  written the file is left alone.
* Current: no migration.
* Newer than this app: read, **never rewritten**. Structure edits (create / delete /
  move / rename page, cover/font changes) are refused with a clear message; page
  text can still be edited. Export/backup include the file untouched.
* Unknown top-level keys are preserved on every rewrite.
* A newer `library.json` is copied to `library.json.newer-vN.bak`.

There is no v1→v2 step because no format change has been needed; the framework
(`migrateMeta`, a step table) is in place for when one is.

## Integrity checker (`library_integrity.dart`)

`IntegrityChecker(store).checkLibrary()` / `.checkBook(id)` is **read-only**: no
writes, no probe files. It reports `IntegrityIssue`s (code, severity
error/warning/info, book, subject, repairability) for: missing/corrupt/legacy/
newer metadata, missing fields, id mismatch, invalid/duplicate page entries,
missing page files, unlisted ("orphan") TXT files, interrupted renames, page
numbering, leftover `*.txt.bntmp`, missing/invalid cover, unexpected files,
saved `.corrupt-*` copies, unregistered folders in `Books/`, duplicate linked
folders, unavailable/permission-lost linked folders, damaged Trash entries.

## Repair

`RepairPlan.fromIssues(report.issues)` previews steps; `store.applyRepairPlan`
applies them. Steps are idempotent and reload metadata from disk first:

* **resyncBook** – rebuild the page list from the folder. Dropped entries are
  only list entries (flagged `removesReferences` in the preview); orphan files
  are *added* as pages; a corrupt `booknotes.json` is kept as `.corrupt-<ms>`.
  Title/subject/cover/design come from the registry snapshot, page order and
  headings from file names; **font settings reset** to defaults in that case.
* **normalizeNames** – rename files to `Heading-NNN.txt` (existing crash-safe path).
* **clearMissingCover** – drop a reference to a cover file that is gone.
* **preserveTempFile** – a `X.txt.bntmp` is deleted only if byte-identical to
  `X.txt`; if `X.txt` is gone it is restored under that name; otherwise it is
  kept as an extra page `X recovered`.
* **adoptUnregisteredFolders** – register book folders found in `Books/`.

Never done automatically: deleting orphans, discarding metadata, overwriting a
valid file, choosing between conflicting `booknotes.json` ids. Those are
reported only ("Needs you"). Outcomes go to `store.recoveryEvents` and
`recovery-log.json`.

## Backup format and restore

One ZIP: `noteshelf-backup.json` (format, version, createdAt, per book
id/title/subject/folder and every file's size + CRC-32) plus
`Books/<Folder>/…` identical to a single-book export. Pages, cover image and all
customisation live in those files. Linked books are included as content (restored
as internal copies); unreachable linked books are skipped and listed. Temp,
hidden and `.corrupt-*` files are never included.

* **Create**: library snapshot taken under the store lock, archive written via
  the backend, then re-read and re-validated.
* **Restore** (`LibraryBackupService`): validate → plan (conflict detection by
  id and title; safest default per book: invalid/same-id = skip, same-title =
  add as copy) → stage into hidden folders and verify size+CRC → commit by
  rename → verify with the integrity checker → clean staging. Per-book choices:
  *add as copy* (new id/unique name if needed), *replace* (old book moves to
  Trash first and keeps its id), *skip*. If any commit fails, everything that
  run committed is rolled back (replaced books are brought back from Trash). A
  crash leaves only hidden staging, removed at the next start.
* **Limits**: `archive` decodes ZIPs in memory; archives over 512 MB are
  refused rather than risking out-of-memory. Fine for text notebooks; not
  streaming. Replace is not offered for linked books.

## Trash

`store.listTrash / restoreFromTrash / deleteFromTrash / emptyTrash /
purgeExpiredTrash`. Restore picks a unique folder name and a fresh id on clash;
damaged entries are listed, can be deleted, cannot be restored; entries without
a timestamp are never auto-purged; permanent delete verifies the folder is gone.
Linked books never enter Trash (deleting only unlinks).

## Linked folders

`store.linkedBookStatuses()` reports available / permission lost / missing /
error. `checkRelinkTarget` + `relinkBook(…, confirmUnverified:)`: same book id →
accepted; another id → refused; no id → accepted only if ≥50% of known page files
match **and** the user confirms; folder already linked by another book or
without TXT pages → refused. The book keeps its id; nothing is deleted.

## UI

Bookshelf ▸ ⋮ ▸ **Library tools** (only with the real storage wiring): tabs
Check (run, review repairs, recent recovery activity), Backup (create /
restore with per-book choices, progress, cancel), Trash, Linked folders.

## Platform limits

* SAF cannot atomically replace or move folders; the `.bntmp` write-ahead copy
  narrows but does not remove the interruption window. Folder moves (Trash) are
  only used on the app-private library.
* Windows lock retries are bounded (5 attempts); a file held longer still fails
  with a clear "in use" error.
* The SAF native plugin (`android_native/SafPlugin.kt`) was not changed.

## Testing

New tests in `test/storage/`: `metadata_schema`, `integrity`, `recovery`,
`backup_restore`, `trash`, `linked_folder`, `backend_edge` (IoBackend error
mapping/retry, SAF through a mocked MethodChannel). They use real temp
directories and `test/support/fault_backend.dart`. Real SAF providers and real
Windows file locks are not testable here (need a device / Windows). Results
must be taken from your own run of `flutter test`.

---

# Session 4: user-selected storage location and verified relocation

Built on the existing `BookStore` / `StorageBackend` (`IoBackend`, `SafBackend`).
No second storage or autosave system was added.

## What already existed (reused, not rebuilt)

Debounced autosave, manual Save, the Saved / Saving / Unsaved / Save failed chip,
a serialised save chain, flush on navigate-away and on app pause
(`ReaderController`, `reader_screen.dart`); per-book store mutex; atomic writes
(temp + rename on `IoBackend`, write-ahead `.bntmp` on SAF); outside-edit
conflict detection; metadata versioning; integrity checker, repair, recovery
log; backup/restore; Trash; ZIP/folder import-export; duplicate; rename; delete.

## What Session 4 added

* **Choose where a book is stored at creation.** `NewBookRequest.parentFolderRef`.
  The wizard's Preview step shows "Stored in: …" with *Choose folder…* /
  *Use app storage* before *Create book*. A NEW sub-folder is created in the
  picked folder; existing content there is never touched or overwritten. The
  pick is validated at once (exists, is a folder, readable, writable, not the
  library, not itself a book). If it fails, the error is shown and *Create book*
  stays disabled until the user picks again or explicitly chooses app storage -
  nothing is silently stored elsewhere.
* **Change storage location later.** Bookshelf ▸ book menu ▸ *Storage location…*
  → `BookStore.relocateBook` (folder → folder, app storage → folder, folder →
  app storage). Transactional:
  1. validate destination (not the source or inside it; writable; source readable);
  2. create a new folder, copy pages + `booknotes.json` + cover;
  3. verify every file byte-for-byte, the metadata id, and that the source did
     not change while copying;
  4. switch the registry reference (old location stays authoritative until then);
  5. clean up: an app-private original goes to **Trash** (30 days, restorable);
     a user's own folder is **never deleted**. Cleanup failure is reported and
     never undoes the verified move.
  Any failure before/at the switch restores the old reference and removes only
  the folder that call created. The store lock blocks page saves, renames and
  other writes during the move; a save queued meanwhile lands in the new
  location. Page modification-time records are refreshed after the switch, so
  the next save is not mistaken for an outside edit (a test covers this).
* **`modifiedAt`** in `booknotes.json` and `BookStore.lastModified`
  (see `BOOK_FORMAT.md`). Additive; schema stays version 1.
* **Migration:** none required. The registry record shapes (`internal` /
  `linked`), `booknotes.json` v1 and the page files are unchanged, so existing
  books open as before. The new `modifiedAt` key is written on the next metadata
  save; older builds preserve it as an unknown key.

## Limitations (read before relying on this)

* **Android SAF is unverified.** Nothing here ran on an Android device or
  emulator. SAF logic is unchanged `SafBackend`/`SafPlugin.kt`; relocation uses
  only `StorageBackend` calls (`createFolder`, `readBytes`, `writeBytes`,
  `stat`, `list`, `checkAccess`). SAF cannot atomically replace or move folders,
  so the verified copy and the registry switch are the safety mechanism.
  Created sub-folder refs are tree-document URIs covered by the parent's
  persisted grant; releasing a grant for such a child ref is a no-op, so a grant
  can outlive the book (harmless, not a leak of data).
* **Windows filesystem is unverified on Windows.** The logic was exercised on
  Linux with real directories only. Windows lock retries, long paths and
  OneDrive/network folders were not tested.
* If cleaning up an app-private original fails, the old folder stays in `Books/`
  and may be adopted as a duplicate by the next start-up scan or shown under
  Library tools ▸ unregistered folders.
* Relocation buffers a book's files in memory (fine for text notebooks).
* **No PDF export** and **no single-file book format** were implemented.
* A page edit made while a relocation is running is queued, not lost; the UI
  does not show a dedicated "moving" progress indicator.
* Typography changes that fail to persist are reported as an operation error but
  are not counted as "unsaved changes" in the save chip (pre-existing).
