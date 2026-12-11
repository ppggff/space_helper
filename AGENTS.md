# Space Helper

## Public pushes and releases

- Keep the old private archive local. The public repository receives reviewed `main` updates and release tags.
- Before pushing, follow [the release guide](docs/RELEASING.md). Run the local public-content scan, then review the outgoing changes, commit metadata, screenshots, documentation and any prepared release assets. Redact or omit sensitive values when reporting findings. Resolve uncertain content with the maintainer before recording the review.
- Record only the review ID you inspected. Let Git's `pre-push` hook and the release script validate it. If a check fails or the review ID changes, resolve the cause and review again.
- When asked to publish, use `Scripts/release-macos.py --publish` after preparing and recording the review. That command pushes the exact reviewed source and publishes the GitHub Release, Sparkle feed and Homebrew cask.
