# IDE/
> L2 | Parent: ../../../../../AGENTS.md

- IDEEditorStore.swift owns workspace splits, pane selections, and buffers and coordinates revision-checked saves through IDEFileIO.
- IDEEditorStore+Persistence.swift restores workspace splits and drafts, and sequences atomic snapshot writes off the main actor.
- IDEProjectFileSearch.swift finds bounded relative paths and revalidates the workspace before opening a result.
- IDESectionView.swift composes the IDE tabs, workspace file picker, and split editors, and revalidates search-selected artifact paths.
- IDESectionView+Files.swift maps file extensions to tree icons and editor language labels.
- IDESectionView+Changes.swift polls Git, presents the selected diff, and reviews exact tool hunks against the displayed revision.
- IDESectionView+Terminal.swift shares the live chat session and verifies the selected workspace before reconnecting an ended shell.
- IDEEditorSyntax.swift schedules incremental parsing, applies temporary AppKit colors, and rejects stale outline locations.
- IDETextEditor.swift forwards typing and undo into IDEEditorStore and binds keyboard line navigation to the active pane.
- IDEWorkspaceTabBar.swift opens the file picker and routes tab navigation and split controls through IDEEditorStore.

[PROTOCOL]: Update this header on change, then check AGENTS.md
