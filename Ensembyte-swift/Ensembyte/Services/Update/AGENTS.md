# Update/
> L2 | Parent: ../../../../AGENTS.md

- ReleaseAssetURLPolicy.swift restricts release requests to GitHub and strips credentials before the asset CDN redirect.
- ReleaseUpdatePipeline.swift authenticates release metadata, downloads into private temporary storage, and verifies the bounded image before stages can use it.

[PROTOCOL]: Update this header on change, then check AGENTS.md
