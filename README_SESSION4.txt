NoteShelf Session 4 - changed files (copy over the repo, same paths)
Or apply the patch instead:  git checkout -b session-4-storage-location && git am noteshelf-session4.patch
Then run: dart format --language-version=3.3 . ; flutter analyze ; flutter test ; platform builds.
Unverified: Android SAF, Windows. See docs/STORAGE.md "Session 4".
