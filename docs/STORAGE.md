# NoteShelf storage, integrity, backup and recovery (Phase 3)

> **Verification status:** this phase was written in a sandbox with no
> Flutter/Dart SDK (the SDK hosts are unreachable there). The code parses
> (tree-sitter syntax check) but **has not been compiled, formatted, analysed or
> run**. Run `dart format .`, `flutter analyze` and `flutter test` before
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
