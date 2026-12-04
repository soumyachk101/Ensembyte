# IDE/
> L2 | Parent: ../../../../../AGENTS.md

- IDEEditorStore.swift owns workspace-scoped buffers and coordinates saves, conflict review, and disk drift through IDEFileIO.
- IDEEditorStore+Persistence.swift loads bounded editor recovery and sequences atomic snapshot writes off the main actor.
- IDESectionView.swift selects the active workspace, composes the Files, Changes, and Terminal tabs, and revalidates search-selected artifact paths.
- IDESectionView+Files.swift maps file extensions to tree icons and editor language labels.
- IDESectionView+Changes.swift polls Git for the active workspace and presents the selected file diff.
- IDESectionView+Terminal.swift displays the existing terminal session for the active thread.
- IDEEditorSyntax.swift schedules incremental parsing, applies temporary AppKit colors, and rejects stale outline locations.
- IDETextEditor.swift forwards typing and undo into IDEEditorStore and routes outline and line navigation to the mounted editor.

[PROTOCOL]: Update this header on change, then check AGENTS.md
