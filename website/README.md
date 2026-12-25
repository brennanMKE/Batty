# Batty website

The static site that backs [batty.sstools.co](https://batty.sstools.co/).
Serves three purposes:

1. Landing page (`index.html`) — what Batty is + download link.
2. Sparkle appcast endpoint (`appcast.xml`).
3. Direct DMG download (`downloads/`). The same DMG is also attached to
   the matching [GitHub release](https://github.com/brennanMKE/Batty/releases);
   users can download from either location.

No build step. Plain HTML + a single hand-written stylesheet.

## Preview locally

```bash
cd website
python3 -m http.server 8000
open http://localhost:8000/
```

Pages to spot-check:

- `/` — landing
- `/changelog.html`
- `/privacy.html`
- `/backgrounds.html` — the Background Sets page, generated from the catalog
- `/appcast.xml` — should parse as RSS
- `/backgrounds/catalog.json` — the built-in background catalog
- `/docs/cli/index.html` — the CLI reference, generated from `docs/cli/capabilities.json`
- `/docs/cli/capabilities.json` — expect `Content-Type: application/json`
- `/robots.txt` — allows all agents and names the sitemap
- `/sitemap.xml` — should parse as XML and list no held path
- `/llms.txt` and `/llms-full.txt` — the agent-facing index and full docs

## Deployment

The site is served from `photon:/var/www/vhosts/batty.sstools.co/` (defined in `scripts/website-target.sh`). Deploying is user-run, or done with the user's go-ahead each time.

**Pre-deploy checks.** Run from the repo root; all must exit 0:

```bash
python3 -I tools/check-backgrounds.py website/backgrounds/catalog.json
python3 -I tools/build-backgrounds-page.py --check
python3 -I tools/build-docs-page.py --check
python3 -I tools/check-website-hold.py
python3 -I tools/build-site-index.py --check
python3 -I tools/build-site-index-selftest.py
python3 -I tools/build-cli-reference.py --check
python3 -I tools/build-cli-reference-selftest.py
python3 -I tools/build-agent-downloads.py --check   # on release day, once the skill zips are committed
tidy -e -q website/*.html
tidy -e -q website/docs/cli/index.html
git lfs ls-files        # must list the background images, not pointer stubs
```

`sitemap.xml`'s `<lastmod>` is each page's last commit day in UTC (today, in
UTC, for an uncommitted page). Pages land on `main` by squash-merge, which
makes a new commit with a new date, so after squash-merging a branch that
touched a `.html` page run `python3 -I tools/build-site-index.py --check` on
`main`; if it reports `sitemap.xml` stale, regenerate and commit it.

Later generators add their `--check` here.

**Held files.** `website/.deploy-hold` lists files that are on `main` but must not reach the server until the release that ships them. It is in rsync `--exclude-from` format: one entry per line, each anchored with a leading `/` relative to `website/` (`/docs/` means `website/docs/` only), a trailing `/` for a directory, no wildcards. It is empty since 1.6.0 shipped the Remote Terminals (Preview) page (#0840). A release's changelog draft waits in `drafts/changelog-<version>.html` (#0839); the change that adds one adds `/drafts/` to the hold; the release that ships a held file removes its entry once the DMG exists ("Per-release workflow" step 4). A file on `main` under a held path never reaches the server, and no deployable page (`website/*.html`, `sitemap.xml`, `robots.txt`) may link a held path; `tools/check-website-hold.py` enforces that. It also fails when a file to be sent isn't readable by everyone, and prints the `chmod` command that repairs it (a shell with umask 077 makes such files, and rsync keeps the mode).

**Deploy**, from the repo root:

```bash
scripts/deploy-website.sh -n   # dry run: read it; no held path, no README.md
scripts/deploy-website.sh
```

The script runs `tools/check-website-hold.py` and stops if it fails, then rsyncs with `--exclude-from=website/.deploy-hold --exclude=README.md --exclude=.deploy-hold`. A hand-run rsync must use the same flags.

Never add `--delete`: older DMGs and catalog images exist only on the server, and it would remove them. A file removed from `website/` stays on the server until deleted there by hand.

**Post-deploy checks.** First compare the live appcast with the local file by a real GET. A HEAD or the deploy's exit code isn't enough: the update feed once answered 403 after a deploy that succeeded (#1294). This must print `appcast OK`:

```bash
curl -fsS https://batty.sstools.co/appcast.xml | cmp - website/appcast.xml && echo "appcast OK"
```

Then, with `curl -sI`:

- `https://batty.sstools.co/`, `/appcast.xml` and `/changelog.html` return 200.
- `/backgrounds/catalog.json` returns 200 with `Content-Type: application/json` and an `ETag` or `Last-Modified` header; one full-size and one thumbnail URL return 200 with the expected `Content-Length`; `/backgrounds.html` returns 200. A 403 usually means a file was deployed without world read (`stat -f %Lp website/backgrounds.html` should print `644`).
- `/robots.txt` and `/sitemap.xml` return 200.
- A held path returns 404 while held.
- `/docs/index.md` returns `Content-Type: text/markdown` or `text/plain` with UTF-8; anything else needs an Apache `AddType` (user's change).

The `SUFeedURL` in the Batty app's Info.plist must match wherever
`appcast.xml` ends up — by default
`https://batty.sstools.co/appcast.xml`.

## Per-release workflow

When `scripts/release.sh` produces `dist/Batty-<sha>.dmg` and
`scripts/verify-dmg.sh` passes, in this order, from the repo root:

1. Copy the DMG to `website/downloads/Batty-<version>.dmg` and point the
   home page's download button (`index.html`, `Download Batty <version>`)
   at it.
2. Paste the `<item>` that `release.sh` printed (or
   `scripts/appcast-item.sh website/downloads/Batty-<version>.dmg`) as the
   first item in `appcast.xml`; never hand-type it (`scripts/SPARKLE.md`).
3. Add an `<article id="vX-Y-Z">` to the top of `changelog.html`
   summarising user-visible changes. The id is the one the appcast's
   `<sparkle:releaseNotesLink>` references. If
   `website/drafts/changelog-<version>.html` exists, paste its article at
   the top of `changelog.html`, set the date in its `<h2>`, and delete the
   draft.
4. If this release ships pages that `.deploy-hold` holds, remove their
   entries now, not earlier: the DMG exists, so nothing goes live before
   the app it documents. Add the links to them in the same change.
5. Mount the DMG and regenerate the CLI reference from its CLI, byte for
   byte (`capabilities` never contacts the app):

   ```bash
   hdiutil attach -nobrowse -readonly website/downloads/Batty-<version>.dmg
   python3 -I tools/build-cli-reference.py --refresh-json --cli /Volumes/Batty/Batty.app/Contents/Resources/bin/batty
   python3 -I tools/build-docs-page.py --check --capabilities website/docs/cli/capabilities.json
   hdiutil detach /Volumes/Batty
   ```

   The last check fails if the Docs page names a verb or flag the release
   doesn't have; fix `docs/index.md` and run
   `python3 -I tools/build-docs-page.py`.
6. Regenerate the MCP snippets: `tools/build-agent-snippets.sh`
   (`--check` must then exit 0).
7. Package the skill: `python3 -I tools/build-agent-downloads.py`, which
   writes `docs/skill/batty-cli-skill-<version>.zip` and
   `batty-cli-skill-latest.zip`; `--check` confirms them.
8. Regenerate the site index last, since it reads every page and the hold:
   `python3 -I tools/build-site-index.py` (`sitemap.xml`, `llms.txt`,
   `llms-full.txt`).
9. Run every pre-deploy check in [Deployment](#deployment), including
   `python3 -I tools/build-agent-downloads.py --check`, and commit
   `website/` on `main`. After the commit lands on `main` (a squash-merge
   makes a new date), run `python3 -I tools/build-site-index.py --check`
   again and commit `sitemap.xml` if it reports it stale.
10. Update the Claude Code marketplace (user-run): in your clone of
    `brennanMKE/batty-plugins`, run
    `tools/sync-claude-marketplace.sh <clone> --version <version>`
    (`--dry-run` first), review the diff, then commit, tag `v<version>`
    and push it yourself.
11. Deploy the site as described in [Deployment](#deployment) (pre-deploy
    checks, dry run, real run, post-deploy checks). For a release that
    released held pages, also check each of them and every link in
    `llms.txt` and `sitemap.xml` returns 200.
12. Attach the same DMG, as `Batty-<version>.dmg`, to the GitHub release
    for the tag (`gh release create` / `gh release upload`; user-run or
    explicitly approved, see `scripts/RELEASE.md` step 10). The appcast
    enclosure keeps pointing at the website URL, not the GitHub asset.

Sparkle picks up the new entry on the next poll. Most users see the
update prompt within a few hours.

## Background images

`backgrounds/catalog.json` is the built-in background catalog (format: the "Make your own set" section of `backgrounds.html`). Its image URLs are relative: a file on another host wouldn't be deployed with the site, and `build-backgrounds-page.py` refuses one. It is in git, and so are the images it lists, full-size and thumbnails: they are the official sets, stored in Git LFS (`.gitattributes` routes `website/backgrounds/**/*.png`, `*.jpg` and `*.jpeg` to LFS). A clone needs `git lfs` installed to get the real files rather than pointer stubs; check with `git lfs ls-files` before deploying.

Adding an image:

1. Generate it from `docs/background-image-prompts.md`, saved at the path named there. PNG is preferred; JPEG is fine (use `.jpg` and change the catalog's `full` or `thumbnail` to match).
2. Make the thumbnail from it, never generate one: `sips -z 300 480 <full> --out <thumb>` (for a JPEG thumbnail add `-s format jpeg`).
3. Add `{ "title": …, "description": …, "thumbnail": …, "full": … }` to its set in `catalog.json`. The description is for AI agents only and is written by looking at the picture ("Catalog" in `docs/background-image-prompts.md`). The format leaves it optional, but `build-backgrounds-page.py` refuses a built-in image without one.
4. Regenerate the page: `python3 -I tools/build-backgrounds-page.py`.
5. Commit `catalog.json` and `backgrounds.html` only. `git status` must show no image files.

A changed picture gets a new file name; never replace the bytes behind an existing path. Batty knows a downloaded image by its full-size URL.

`examples/background-catalog.json` is the example catalog that `backgrounds.html` shows and links for download. It lives outside `backgrounds/` so the check never sees it as an orphan, and `build-backgrounds-page.py` validates it on every run.

Deploy as described in [Deployment](#deployment); its checks include the two background checks. Because the deploy never uses `--delete`, removing an image from the catalog doesn't remove it from the server; delete it there by hand if needed.

## Assets

Pulled from the repo's `Artwork/` directory:

| `assets/`             | source |
|-----------------------|--------|
| `batty-icon.png`      | `Artwork/AppIcon.png` |
| `batty-icon-glow.png` | `Artwork/AppIcon-glow1.png` |
| `batty-logo.png`      | `Artwork/BattyLogo.png` |
| `batty-projects-icons.jpg` | The home page picture with the symbols-only Sidebar, 1800x1155; also the repo README screenshot |
| `batty-projects-names-2.jpg` | The same window with Session names, same size; the home page's other option. `make-hero.sh build` writes it as `batty-projects-names.jpg`; rename it when the deployed picture changes |
| `batty-projects-phone.jpg` | A narrower window, 880x1020, shown on screens up to 600 px wide |
| `batty-social-projects.jpg` | 1280x640; the home page's link preview (`og:image`) |
| `batty-social.png`    | The user's earlier social image, 1280x640. Unused by the site; kept until GitHub's social preview, which the user uploads by hand, is replaced |

The four `*projects*` images come from `tools/demo/make-hero.sh` (#1031). To retake them,
commit, then from a tree with the released app code run `tools/demo/make-hero.sh record`
(Tart VM only), pick frames with the same background strength from
`build/demo/hero-<run-id>/`, and run
`tools/demo/make-hero.sh build <icons.png> <names.png> <phone.png>`. Give a changed picture a
new file name if the old one is already deployed.

Screenshots (`assets/screenshots/*.png`) are user-curated — capture
them with Cmd-Shift-4 against a real Batty window before each release.

## House rules

- No tracking. No analytics. No external JS.
- Validate HTML with `tidy -e -q website/*.html` before committing.
- Test in Safari and Firefox at minimum; everything else inherits.
- Keep the CSS in one file. Resist a build pipeline.
