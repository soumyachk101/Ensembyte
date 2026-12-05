# IDE/
> L2 | Parent: ../../../../AGENTS.md

- IDEFileIO.swift loads workspace text through authorized paths and writes against the displayed file revision.
- LanguageServerSession.swift confines editor protocol requests to the authorized workspace and retires requests when their document revision changes.
- IDEHunkReview.swift matches displayed hunks to tool edit evidence and preserves unrelated bytes when applying a decision.

[PROTOCOL]: Update this header on change, then check AGENTS.md
