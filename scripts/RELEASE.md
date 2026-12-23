# Cutting a Batty release

End-to-end checklist for producing a signed, notarized, stapled DMG that
Gatekeeper accepts on a clean Mac. Pairs with `scripts/release.sh`.

See `scripts/RELEASE-CREDENTIALS.md` for the fast "can this machine release
right now" check (`scripts/preflight.sh --credentials-only`), how to move
signing/notarization/Sparkle credentials to a second Mac
(`scripts/export-release-credentials.sh` /
`scripts/import-release-credentials.sh`), and what to back up so losing one
Mac doesn't mean losing the ability to ship updates.
`scripts/release.sh` itself runs the credentials-only check first and
refuses to start on a machine that fails it — see "Gate" in that doc.

## One-time setup

- **Apple Developer account** with a Developer ID Application certificate
  installed in your login keychain. Team ID: `XV8BAAVZ6V`
  (`Configuration/Build.xcconfig:DEVELOPMENT_TEAM`).
- **Provisioning profiles.** `Configuration/Profiles/` holds the Developer ID
  provisioning profiles that authorize the iCloud key-value entitlement.
  `scripts/install-profiles.sh` copies them where `xcodebuild` finds them
  (`release.sh` and `./build.sh package --sign` run it). Each profile must list the Developer
  ID Application certificate this Mac signs with; `scripts/preflight.sh`
  checks that, the install state and the expiry. See `docs/code-signing.md`,
  "Provisioning profiles".
- **Notary key file.** The App Store Connect API key at
  `~/.appstoreconnect/AuthKey_DWLP54ACTJ.p8`. `notarytool` reads it directly
  (`scripts/notary-auth.sh`), so notarizing works while the Mac's screen is
  locked. Never copy it into the repo or a build folder. A Keychain profile is
  used only when `NOTARY_PROFILE` is set; see "Using a Keychain profile on
  purpose" in `RELEASE-CREDENTIALS.md`.
- **Sparkle EdDSA key**: `generate_keys` stores the private key in your
  keychain; the public key goes into `Info.plist` as `SUPublicEDKey`.
  See `scripts/SPARKLE.md`.
- **Website deploy access**: an `~/.ssh/config` entry for `photon` that can
  write `/var/www/vhosts/batty.sstools.co` (target set in
  `scripts/website-target.sh`). `scripts/preflight.sh` checks it unless
  `--skip-ssh-check`.

Setting up a **second** release-capable Mac? Don't repeat the above by hand —
see "Replicate" in `scripts/RELEASE-CREDENTIALS.md` for
`export-release-credentials.sh` / `import-release-credentials.sh`, which
move all three credentials (ASC API key, Developer ID `.p12`, Sparkle
private key) in one pair of commands, non-destructively.

## Release steps

0. **Run the preflight**

   ```bash
   scripts/preflight.sh
   ```

   Walks every release-readiness gate (build, tests, version drift,
   Sparkle plist, signing cert, notary login, website env vars,
   fork pin, working tree). Fix every `[✗]` before continuing;
   warnings (`[!]`) are advisory but worth scanning. `--skip-build`
   for a faster ad-hoc check, `--strict` to promote warnings to
   failures, `--allow-dirty` for a dry-run scope. `--credentials-only`
   for just the fast "can this machine sign/notarize/publish" subset —
   this is what `release.sh` itself runs first and gates on.

1. **Choose the version**

   Bump `MARKETING_VERSION` in `Configuration/App.xcconfig` — that
   file is the single source of truth for the marketing version.
   `project.pbxproj` no longer carries per-target overrides and the
   Info.plist reads the value via `$(VAR)` substitution. The
   preflight enforces this: any `MARKETING_VERSION = …` line that
   appears in `project.pbxproj` is a `[✗]`. SemVer convention
   (`1.2.0`).

   **Do not bump `CURRENT_PROJECT_VERSION` by hand.** `release.sh`
   overrides it at archive time with the UTC date and time in
   `YYYYMMDDHHMM` form (e.g. `202610272315`) — the
   monotonically-increasing build number Sparkle compares against.
   `release.sh` and the preflight refuse a build number that is not
   strictly greater than the newest `sparkle:version` in
   `website/appcast.xml` or in `main`'s copy of it, so releases may
   happen any number of times a day, at most once a minute. `./build.sh package` (every
   variant, via `scripts/build-beta.sh`) stamps Beta packages with the
   same UTC `YYYYMMDDHHMM` number, without the appcast gate since Betas
   have no feed. The static `1` left in `App.xcconfig` is used only by
   `./build.sh`, `./build.sh unit`, Xcode and the VM runner, which
   Sparkle never sees. The auto-derived number is printed at the
   end of `release.sh` so it can be pasted into `appcast.xml` as
   `sparkle:version`.

   Commit the marketing-version bump on its own as
   `Bump version to <X.Y.Z>`.

   The preflight enforces that you actually bumped: its version gate
   `[✗]`-fails if `MARKETING_VERSION` is not strictly greater than the
   newest version already in `appcast.xml`. Forgetting this bump is what
   shipped a "1.0.3" DMG that self-reported as 1.0.2 (#0226).

2. **Sanity-check the build and run tests**

   ```bash
   ./build.sh          # confirms the build is clean
   ./build.sh unit     # BattyKit unit tests — fast, <30 s
   scripts/run-ui-tests.sh   # full UI test suite — ~10 min, locks the machine
   ```

   All three must pass clean. Don't proceed if anything is red.

   **Run the preflight on the Mac mini**, not the MacBook. The UI test
   suite locks the machine for ~10 minutes. The Mac mini keeps your
   development machine free.

   UI tests are the gate for releases. Any regression found here must be
   fixed and tracked as a new issue before cutting the release — do not
   ship over a failing UI test. Unit tests (`./build.sh unit`)
   should already be passing from routine development commits.

3. **Run the release pipeline**

   ```bash
   scripts/release.sh
   ```

   This archives → exports → signs → notarizes → staples → DMG-packages →
   verifies. Output lands at `dist/Batty-<sha>.dmg`. Notarization round-trip
   typically takes 2–10 minutes; the script waits for up to 30 minutes
   (`notarytool submit --wait --timeout 30m`). If it stops there, don't run it
   again: see "Notarization didn't finish" under Troubleshooting.

   `release.sh` deletes only its own `build/Batty.xcarchive`, `build/Export/`,
   `build/exportOptions.plist` and `build/app-entitlements.plist`. VM results in
   `build/ui-tests/` and `build/sparkle-tests/` and check logs in `build/checks/`
   survive the run (#0721). Still inspect or copy them before `git worktree remove`.

   **Do not run this step autonomously from an agent session.** The submission
   counts as modifying a shared system (Apple's notary service).

4. **Verify the DMG**

   ```bash
   scripts/verify-dmg.sh dist/Batty-<sha>.dmg
   ```

   Confirms signing, notarization, stapling, and Gatekeeper acceptance under
   quarantine. Should print all checks passing, including the inner app's
   embedded provisioning profile, its application identifier, the iCloud
   key-value entitlement, and the profile's `ExpirationDate`
   (`scripts/verify-profile.sh`).

5. **Smoke-test on a clean Mac**

   Either:
   - A fresh user account that has never run Batty, OR
   - A spare Mac / VM where the bundle ID hasn't been seen.

   Drag from the DMG to `/Applications`, double-click, confirm it opens
   without right-click bypass and without "from an unidentified developer"
   warning.

6. **Update the appcast and changelog**

   - **Generate the `<item>` from the DMG — do not hand-type it.**
     `release.sh` prints a ready-to-paste `<item>` at the end of its
     run; you can also regenerate it any time with:

     ```bash
     scripts/appcast-item.sh dist/Batty-<sha>.dmg
     ```

     Every attribute (`sparkle:version`, `sparkle:shortVersionString`,
     `length`, `sparkle:edSignature`) is read from the artifact itself,
     so the appcast can't drift from the DMG. **This is the fix for
     #0226**, where a hand-typed `sparkle:version` (20260521) didn't
     match the DMG's real `CFBundleVersion` (20260522) and the marketing
     version was never bumped (the "1.0.3" DMG self-reported as 1.0.2),
     producing a "You're up to date" dialog that named a newer version.
   - Paste the generated `<item>` as the **first** item in
     `website/appcast.xml` (newest first), fill in its `<description>`
     release notes, and copy the DMG to
     `website/downloads/Batty-<X.Y.Z>.dmg`.
   - Re-run `scripts/preflight.sh` after pasting — the
     "Appcast ↔ DMG consistency" gate mounts the newest item's DMG and
     verifies its real version fields and byte length match the
     advertised attributes.
   - Stamp `website/changelog.html` — add an `<article id="vX-Y-Z">`
     summarising user-visible changes for this version. Link closed
     `#NNNN` issues from the milestone.

7. **Deploy the website**

   ```bash
   scripts/deploy-website.sh -n    # dry run: read the list
   scripts/deploy-website.sh
   ```

   Runs `tools/check-website-hold.py` first, then rsyncs `website/` to
   `photon:/var/www/vhosts/batty.sstools.co/` over SSH without `--delete`
   (older DMGs and catalog images exist only on the server), excluding
   the paths in `website/.deploy-hold`, every `README.md` and
   `.deploy-hold` itself. `website/README.md` "Deployment" lists the
   other pre-deploy checks and the post-deploy `curl -sI` checks. Run it
   only with the user's go-ahead each time. Sparkle clients poll the appcast on a
   schedule, so the new version appears in "Check for Updates…" within
   a few hours.

8. **Tag the release**

   ```bash
   scripts/tag-release.sh
   ```

   Reads `MARKETING_VERSION` from `App.xcconfig`, creates an
   annotated `v<X.Y.Z>` tag on the current HEAD, and prompts before
   pushing to origin. `--push` or `--no-push` to skip the prompt.

   For an `X.Y.0` release from `main`, then create `release/X.Y` from
   the tag and bump `MARKETING_VERSION` on `main` to `X.(Y+1).0`
   (`Bump version to X.(Y+1).0`), so Betas from `main` don't report the
   shipped version. Patch releases bump `release/X.Y` instead. See
   "Release branches" in `AGENTS.md`.

9. **Write release notes**

   - User-visible changes only. Match the `## Changes` section style from
     the previous tag.
   - Link any closed `#NNNN` issues for the milestone.
   - Note any known regressions or Gotchas the user should be aware of.
   - Mirror these notes in `website/changelog.html` so the public site
     and the git tag stay in sync.
   - Save the same text as a Markdown file (for example
     `dist/release-notes-<X.Y.Z>.md`) for the next step. Existing
     GitHub releases use the version as the title (`1.1.0`) and the
     user-visible notes as the body.

10. **Publish the GitHub release and attach the DMG**

    Every release's notarized, stapled DMG is attached as an asset to the
    GitHub release for its tag (repo `brennanMKE/Batty`), in addition to
    being served from `website/downloads/`. Users can download from
    either place. The website copy and the Sparkle appcast are unchanged:
    the appcast `<enclosure>` keeps pointing at the
    `https://batty.sstools.co/downloads/Batty-<X.Y.Z>.dmg` URL.

    **User-run step. Agents must not run this autonomously** (creating a
    GitHub release is a shared-state action, like `git push` and
    `release.sh`); run it yourself or give an agent explicit go-ahead.
    The tag must already be pushed (step 8). Upload the website copy
    (`website/downloads/Batty-<X.Y.Z>.dmg`, copied and renamed in step 6) so
    both locations serve the identical file under the same name.
    Don't upload `dist/Batty-<sha>.dmg` with a `#Batty-X.Y.Z.dmg` suffix:
    in `gh` that suffix only sets the display label, and the asset keeps
    the `Batty-<sha>.dmg` filename.

    ```bash
    gh release create vX.Y.Z website/downloads/Batty-X.Y.Z.dmg \
        --repo brennanMKE/Batty \
        --verify-tag \
        --title "X.Y.Z" \
        --notes-file dist/release-notes-X.Y.Z.md
    ```

    If the release for the tag already exists (for example it was
    created earlier without the asset), attach the DMG instead:

    ```bash
    gh release upload vX.Y.Z website/downloads/Batty-X.Y.Z.dmg \
        --repo brennanMKE/Batty
    # add --clobber to replace an asset of the same name
    ```

    **Verify the uploaded asset.** Download it into a fresh empty
    directory and check it matches the website copy and passes
    Gatekeeper checks:

    ```bash
    mkdir -p /tmp/batty-asset-check && cd /tmp/batty-asset-check
    gh release download vX.Y.Z --repo brennanMKE/Batty \
        --pattern "Batty-X.Y.Z.dmg"
    shasum -a 256 Batty-X.Y.Z.dmg \
        "$OLDPWD/website/downloads/Batty-X.Y.Z.dmg"   # hashes must match
    cd "$OLDPWD" && scripts/verify-dmg.sh /tmp/batty-asset-check/Batty-X.Y.Z.dmg
    ```

    Releases up to and including `v1.1.0` have notes only and no DMG
    asset; attach theirs with `gh release upload` if wanted.

## Troubleshooting

- **`spctl --assess` fails on the freshly-signed `.app` but the DMG is
  fine.** Stapling-before-DMG vs after issue. The script staples the DMG;
  re-test via `verify-dmg.sh` rather than the raw `.app`.
- **Notarization didn't finish.** `release.sh` or `./build.sh package --sign
  --notarize` stopped with "notarization isn't confirmed". That is not
  necessarily a rejection: the upload may still be processing. **Don't submit
  again and don't run the script again**, because a new run replaces the DMG
  that was uploaded. Ask Apple about the submission ID from the output (without
  the ID, `xcrun notarytool history` with the same three options lists it):

  ```bash
  AUTH=(--key ~/.appstoreconnect/AuthKey_DWLP54ACTJ.p8 --key-id DWLP54ACTJ \
      --issuer 69a6de6e-9f19-47e3-e053-5b8c7c11a4d1)
  xcrun notarytool info <submission-id> "${AUTH[@]}"
  ```

  Once it's finished, the reasons are in the log:

  ```bash
  xcrun notarytool log <submission-id> "${AUTH[@]}"
  ```

  - `In Progress`: wait and check again.
  - `Invalid`: a rejection, see the next entry.
  - Not in the history: the upload didn't arrive, so submitting again is right.
  - `Accepted`: finish by hand with the same DMG, from the folder it was built
    in. Run the commands one at a time and stop at the first that fails. `<sha>`
    is the commit it was built from. For `release.sh`, it is also in the name
    of `dist/Batty-<sha>-<build>-dSYM.zip`:

    ```bash
    xcrun stapler staple dist/Batty.dmg
    xcrun stapler validate dist/Batty.dmg
    spctl -a -t open --context context:primary-signature -vv dist/Batty.dmg
    mv dist/Batty.dmg dist/Batty-<sha>.dmg
    fileicon set dist/Batty-<sha>.dmg build/Export/Batty.app/Contents/Resources/AppIcon.icns
    scripts/verify-dmg.sh dist/Batty-<sha>.dmg
    scripts/appcast-item.sh dist/Batty-<sha>.dmg
    rm -rf build/Batty.xcarchive build/Export build/exportOptions.plist build/app-entitlements.plist
    ```

    The last line is the script's own cleanup: a Release `Batty.app` left in
    `build/` can be opened instead of the installed one (#0026).

    For a Beta:

    ```bash
    xcrun stapler staple "dist/Batty Beta.dmg"
    xcrun stapler validate "dist/Batty Beta.dmg"
    scripts/verify-dmg.sh "dist/Batty Beta.dmg"
    mv "dist/Batty Beta.dmg" dist/Batty-Beta-<sha>.dmg
    rm -rf beta-build/notarize
    ```
- **Notarization rejected.** `xcrun notarytool log <submission-id>` with
  `--key`, `--key-id` and `--issuer` (as above) prints the actual issues. Most common
  causes: hardened runtime missing on a binary, embedded `.dylib`s without
  a signature, or a mismatched bundle ID.
- **DMG fails Gatekeeper on the test Mac.** Make sure the test Mac actually
  doesn't have a previous unstapled copy in its quarantine cache. `spctl
  --reset-default --type execute` clears it; sometimes a logout helps too.
