# IDE/
> L2 | Parent: ../../../../../AGENTS.md

- IDEEditorStore.swift owns workspace-scoped buffers and coordinates saves, conflict review, and disk drift through IDEFileIO.
- IDEEditorStore+Persistence.swift loads bounded editor recovery and sequences atomic snapshot writes off the main actor.
- IDESectionView.swift selects the active workspace, composes the Files, Changes, and Terminal tabs, and revalidates search-selected artifact paths.
- IDESectionView+Files.swift maps file extensions to tree icons and editor language labels.
- IDESectionView+Changes.swift polls Git for the active workspace and presents the selected file diff.
- IDESectionView+Terminal.swift displays the existing terminal session for the active thread.
- IDETextEditor.swift forwards AppKit typing and completion from the mounted buffer's undo manager to IDEEditorStore.

[PROTOCOL]: Update this header on change, then check AGENTS.md
