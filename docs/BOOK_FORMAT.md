# NoteShelf book format (schema version 1)

A book is a **folder**. Writing content and presentation settings live in
different files, so a cover change never rewrites page text and an autosave of
page text never rewrites the cover.

```
<Book folder>/
  booknotes.json        metadata + presentation (this document)
  <Heading>-NNN.txt     one UTF-8 text file per page (the writing content)
  cover.<png|jpg|...>   optional cover artwork
```

The same shape is used on disk (Windows folder, Android app-private folder,
Android SAF folder), in a folder export, and inside a single-book ZIP export
(`<Title>/…`). Library backups wrap many such folders plus `noteshelf-backup.json`
(see `STORAGE.md`).

## `booknotes.json`

| Key | Type | Meaning |
|---|---|---|
| `schemaVersion` | int | Format version. Current = 1. |
| `id` | string | Unique book id (UUID v4). Stable across moves, renames, exports. |
| `title` | string | Book title. |
| `subject` | string | Shelf subject. |
| `createdAt` | ISO-8601 | Creation time. |
| `modifiedAt` | ISO-8601 | Last time this file was written (added in Session 4, additive). |
| `cover.colorValue` | int | ARGB cover colour. |
| `cover.imagePath` | string? | Cover artwork file name inside the folder. |
| `cover.design` | object? | Theme and cover customisation: `theme`, `subtitle`, `author`, `icon`, `decoration`, `texture`, `bookmark`. **Author lives here.** |
| `lastOpenedPage`, `lastOpenedAt`, `preferredReadingMode` | | Reader state. |
| `fontSettings` | object | Typography (family, size, lineHeight, weight, paragraphSpacing, align, colorValue). Presentation, not content. |
| `pages` | array | **Page order.** Each `{ id, file, heading }`; `id` is stable across renumbering, `file` is the TXT file name. |

**Last-modified of a book** = newest of `modifiedAt` and the page files'
modification times (`BookStore.lastModified`). Page edits only rewrite the page
file, so autosave stays a single small write.

Unknown top-level keys are preserved on every rewrite. A file with a
`schemaVersion` newer than the app is read but never rewritten (structure edits
are refused, page text stays editable).

## Validation on load

Metadata is validated (`metadata_schema.dart`) before use: required fields,
types, page entries, duplicate ids/files. A missing or corrupt file is not
trusted: the integrity checker reports it and the repair plan rebuilds it from
the folder, keeping the corrupt original as `booknotes.json.corrupt-<ms>`.
Page files are plain text; there is no executable or deserialised-object
content, so loading cannot run code. ZIP imports are bounded (entry count,
uncompressed size) and always create a new book.

## Relationship to the Session 4 brief

The brief describes "a saved book file". NoteShelf's established format is the
folder above (it predates Session 4 and Phase 3 integrity/recovery/backup depend
on it), so it was extended rather than replaced. Not provided: a single-file
`.book` format, and PDF export (see `STORAGE.md`, "Session 4 limitations").
