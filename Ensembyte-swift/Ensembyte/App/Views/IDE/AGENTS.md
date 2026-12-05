# IDE/
> L2 | Parent: ../../../../../AGENTS.md

- IDEEditorStore.swift owns workspace splits, pane selections, and buffers and coordinates revision-checked saves through IDEFileIO.
- IDEEditorStore+Persistence.swift restores workspace splits and drafts, and sequences atomic snapshot writes off the main actor.
- IDEProjectFileSearch.swift finds bounded relative paths and revalidates the workspace before opening a result.
- IDESectionView.swift composes the IDE tabs, workspace file picker, and split editors, and checks workspace membership before opening search results and definition targets.
- IDESectionView+Files.swift maps file extensions to tree icons and editor language labels.
- IDESectionView+Changes.swift polls Git, presents the selected diff, and reviews exact tool hunks against the displayed revision.
- IDESectionView+Terminal.swift shares the live chat session and verifies the selected workspace before reconnecting an ended shell.
- IDEEditorSyntax.swift schedules incremental parsing, applies temporary AppKit colors, and rejects stale outline locations.
- IDELanguageServerConfiguration.swift stores exact executable approvals and presents explicit session controls.
- IDELanguageServerWorkspace.swift owns the active workspace session and routes versioned diagnostics to file editors.
- IDELanguageServerTools.swift binds requests, navigation, and completion previews to the mounted buffer and selection.
- IDETextEditor.swift forwards typing and undo into IDEEditorStore and routes keyboard navigation and language tools through the active pane.
- IDEWorkspaceTabBar.swift opens the file picker and routes tab navigation and split controls through IDEEditorStore.

[PROTOCOL]: Update this header on change, then check AGENTS.md
