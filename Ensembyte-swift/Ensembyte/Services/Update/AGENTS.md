# Update/
> L2 | Parent: ../../../../AGENTS.md

- ReleaseAssetURLPolicy.swift restricts release requests to GitHub and strips credentials before the asset CDN redirect.
- ReleaseUpdatePipeline.swift owns private temporary storage for sidecars and the image, authenticates signed manifests or published asset digests, and verifies the bounded image before staging.

[PROTOCOL]: Update this header on change, then check AGENTS.md
