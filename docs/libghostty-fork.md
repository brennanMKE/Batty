# The libghostty-spm fork (binding, user directive 2026-11-30)

Moved from `AGENTS.md` (#1384). Read this before you change the pin in `BattyKit/Package.swift`, the fork, or anything
that seems to need a change in libghostty.

BattyKit depends on our fork, `brennanMKE/libghostty-spm`, never directly on upstream `Lakr233/libghostty-spm`. Batty does not wait for upstream PRs to be reviewed or merged.

- **Pin a fork commit.** `BattyKit/Package.swift` pins a `revision:` on the fork's `batty` branch: upstream's release plus our commits. Never pin a `file://` path or a commit that is only local; push it to the fork first.
- **Our changes.** Make a change on a topic branch in the fork (local checkout `~/Developer/brennanMKE/libghostty-spm`, remotes `origin` = fork, `upstream` = Lakr233). Build and test it per the fork's own `AGENTS.md`, merge it into `batty`, push, and re-pin Batty. Also open an upstream PR for it when it is generally useful, but don't block a Batty issue on that PR.
- **Upstream releases.** To take an upstream release, merge its tag or `upstream/main` into `batty` (no rebase or force-push of `batty`, since old pins must keep resolving), resolve conflicts, test, push, and re-pin through the normal issue workflow.
- **Binary.** Keep upstream's prebuilt `GhosttyKit.xcframework` `binaryTarget` (URL and checksum from the merged upstream release). Build the xcframework ourselves only if a change needs a libghostty or Ghostty patch, and ask the user first.
- Pushing to the fork's `batty` branch and to topic branches is approved. Never push to upstream, and never close an upstream PR.
