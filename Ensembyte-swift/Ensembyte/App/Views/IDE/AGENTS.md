# IDE/
> L2 | Parent: ../../../../../AGENTS.md

- IDEEditorStore.swift owns workspace tabs and buffers and coordinates saves, conflict review, and disk drift through IDEFileIO.
- IDEEditorStore+Persistence.swift restores workspace tab paths and drafts, and sequences atomic snapshot writes off the main actor.
- IDESectionView.swift selects the active workspace, composes the Files, Changes, and Terminal tabs, and revalidates search-selected artifact paths.
- IDESectionView+Files.swift maps file extensions to tree icons and editor language labels.
- IDESectionView+Changes.swift polls Git, presents the selected diff, and reviews exact tool hunks against the displayed revision.
- IDESectionView+Terminal.swift shares the live chat session and verifies the selected workspace before reconnecting an ended shell.
- IDETextEditor.swift forwards AppKit typing and completion from the mounted buffer's undo manager to IDEEditorStore.
- IDEWorkspaceTabBar.swift provides keyboard and pointer navigation and keeps dirty buffers available after their tabs close.

[PROTOCOL]: Update this header on change, then check AGENTS.md
