# Backing up the release credentials (runbook)

A step-by-step runbook for making an off-machine backup of everything a Batty
release needs. The background (what each credential is, why it matters, how to restore
onto a fresh Mac) is in `scripts/RELEASE-CREDENTIALS.md`; this doc is the
"do it now" part.

## Where things stand (checked 2026-12-18)

| Credential | cameron (Mac mini, release Mac) | MacBook Air |
|---|---|---|
| Developer ID Application identity | `B3D61A3414743127561307C4188B27B31BD0C4D1`, the release identity the committed Prod profile expects | A different Developer ID certificate (`3174FF2E…`); it fails the Prod-profile gate, so release builds don't happen here |
| ASC API key `AuthKey_DWLP54ACTJ.p8` (the notary login) | Present (`~/.appstoreconnect/`, 2026-12-06) | Present (`~/.appstoreconnect/`) |
| Sparkle EdDSA private key (`--account Batty`) | Expected (appcast signing) | Not checked |

Nothing was lost. Since #1078 the release scripts notarize with the key file
directly, so a Mac needs no `notarytool` Keychain profile. To check the login:

```bash
xcrun notarytool history --key ~/.appstoreconnect/AuthKey_DWLP54ACTJ.p8 \
    --key-id DWLP54ACTJ --issuer 69a6de6e-9f19-47e3-e053-5b8c7c11a4d1 | head -2
# expect: Successfully received submission history.
```

## Why back up, and from which Mac

| Item | If lost | Recoverable? |
|---|---|---|
| Sparkle EdDSA private key | Installed copies of Batty can never verify another update | **No.** This is the one that must have a backup |
| Developer ID `.p12` | Can't sign releases on any Mac that doesn't already have it | Re-issuing is a last resort; see the certificate rules in `AGENTS.md` |
| ASC API key `.p8` | Can't notarize | A new key can be generated in App Store Connect |

A Keychain profile needs no backup: releases don't use one.

**Run the backup on cameron.** It holds the release `.p12`. A bundle exported
from the MacBook Air would carry the wrong certificate.

## Steps on cameron

Do this **at cameron's desktop** (Screen Sharing is fine), not over SSH: the
login Keychain is locked in an SSH session, and the `.p12` export asks for a
passphrase in a macOS dialog.

1. Pull this doc and the scripts:

   ```bash
   cd ~/Developer/brennanMKE/Batty && git pull
   ```

2. Check what this Mac can do (read-only):

   ```bash
   scripts/preflight.sh --credentials-only
   ```

   Every line should pass. If the notary login fails, read the message under
   it: it names the key file or the profile that was used.

3. Export the bundle **outside the repository** (the script refuses a path
   inside it):

   ```bash
   scripts/export-release-credentials.sh ~/Backups/batty-release-credentials
   ```

   - It only reads from the Keychain and filesystem; nothing is changed or
     removed.
   - It copies the `.p8`, exports the Developer ID identity as
     `DeveloperID.p12`, and exports the Sparkle key with `generate_keys -x`
     (export only, never `-f`).
   - A `security` dialog asks you to **set a passphrase** for the `.p12`.
     Choose a new one and store it next to the bundle in the password manager;
     the bundle is useless without it.
   - `security export -t identities` exports every identity in the login
     Keychain, so the `.p12` also carries cameron's Apple Development identity.
     That's expected.
   - The folder is created with mode 700 and each file with mode 600.

4. Confirm all three items were exported: the script prints `[✓]` per item.
   A `[!]` or `[✗]` means that item is **not** in the bundle; stop and look
   into it before going on.

5. Move the bundle to its long-term home, the password manager or an encrypted
   volume, together with the `.p12` passphrase. Then delete the plain copy:

   ```bash
   rm -r ~/Backups/batty-release-credentials
   ```

   Don't leave it in `~/Downloads`, iCloud Drive, a synced folder, a Time
   Machine-only location, or anywhere inside a git checkout.

6. Note in this doc's "Backup log" below **where** the backup lives and the
   date. Never record the passphrase or any key contents.

## Restoring

See "Restore, end to end, on a fresh Mac" in `scripts/RELEASE-CREDENTIALS.md`.
In short: `scripts/import-release-credentials.sh <bundle-dir>`, which skips any
item that's already present rather than overwriting it.

## Backup log

| Date | Exported from | Stored in | Items |
|---|---|---|---|
| | | | |
