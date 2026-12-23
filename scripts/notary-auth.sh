#!/usr/bin/env zsh
# Sourced by release.sh, build-beta.sh, preflight.sh and verify-dmg.sh; not
# run on its own.
#
# Notary credentials: the App Store Connect key file, so notarizing doesn't
# depend on the Keychain. A Keychain profile can't be read while the Mac's
# screen is locked (#1078), so it is used only when NOTARY_PROFILE is set, and
# neither route ever falls back to the other.
#
#   NOTARY_KEY_PATH, NOTARY_KEY_ID, NOTARY_ISSUER   override the key file route
#   NOTARY_PROFILE=<name>                           use this Keychain profile
#
# Sourcing only sets variables. It must not print, exit or check anything:
# unsigned and --no-submit packages need no notary login.

NOTARY_KEY_ID="${NOTARY_KEY_ID:-DWLP54ACTJ}"
NOTARY_ISSUER="${NOTARY_ISSUER:-69a6de6e-9f19-47e3-e053-5b8c7c11a4d1}"
NOTARY_KEY_PATH="${NOTARY_KEY_PATH:-$HOME/.appstoreconnect/AuthKey_$NOTARY_KEY_ID.p8}"
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    NOTARY_AUTH=(--keychain-profile "$NOTARY_PROFILE")
    NOTARY_ROUTE="Keychain profile '$NOTARY_PROFILE'"
else
    NOTARY_AUTH=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
    NOTARY_ROUTE="key file $NOTARY_KEY_PATH (key ID $NOTARY_KEY_ID)"
fi

# NOTARY_AUTH quoted for pasting into a shell. A path and identifiers, never
# the key's contents.
notary_auth_quoted() {
    print -r -- "${(j: :)${(@q-)NOTARY_AUTH}}"
}

notary_config_ok() {
    if [[ -n "${BATTY_NOTARY_PROFILE:-}" ]]; then
        print -u2 "error: BATTY_NOTARY_PROFILE is no longer used."
        print -u2 "       Unset it to notarize with the App Store Connect key file, or set"
        print -u2 "       NOTARY_PROFILE=<name> instead to choose a Keychain profile."
        return 1
    fi
}

# One read-only request to Apple; uploads nothing.
notary_check() {
    notary_config_ok || return 1
    if [[ -z "${NOTARY_PROFILE:-}" && ! -r "$NOTARY_KEY_PATH" ]]; then
        print -u2 -r -- "error: can't read the notary key file: $NOTARY_KEY_PATH"
        print -u2 "       See scripts/RELEASE-CREDENTIALS.md."
        return 1
    fi
    local out
    if ! out=$(xcrun notarytool history "${NOTARY_AUTH[@]}" 2>&1); then
        print -u2 -r -- "error: notarytool can't log in with $NOTARY_ROUTE:"
        print -r -- "$out" | tail -5 | sed 's/^/       /' >&2
        if [[ -n "${NOTARY_PROFILE:-}" ]]; then
            print -u2 "       A Keychain profile can't be read while the Mac's screen is locked."
        fi
        print -u2 "       See scripts/RELEASE-CREDENTIALS.md."
        return 1
    fi
}

# notary_unfinished <dmg>
notary_unfinished() {
    local auth
    auth="$(notary_auth_quoted)"
    {
        print
        print -r -- "error: notarization isn't confirmed for $1"
        print -r -- "       This is not necessarily a rejection: Apple may still be processing the upload."
        print -r -- "       Don't run this script again and don't submit again yet. That uploads another"
        print -r -- "       copy, and a new run replaces this DMG."
        print
        print -r -- "       The submission ID is in the output above. If it isn't, find it with:"
        print -r -- "         xcrun notarytool history $auth"
        print -r -- "       Status, and the reasons once it's finished:"
        print -r -- "         xcrun notarytool info <id> $auth"
        print -r -- "         xcrun notarytool log <id> $auth"
        print
        print -r -- "       In Progress         wait and check again"
        print -r -- "       Accepted            staple this same DMG and finish by hand, see"
        print -r -- "                           \"Notarization didn't finish\" in scripts/RELEASE.md"
        print -r -- "       Invalid             that is a rejection: read the log"
        print -r -- "       not in the history  the upload didn't arrive"
    } >&2
}

# notary_submit <dmg>
# notarytool's output goes straight to the terminal: it holds the submission
# ID, which is the only handle on an upload that outlives the time limit.
notary_submit() {
    notary_config_ok || return 1
    print -r -- "    Notary login: $NOTARY_ROUTE"
    if ! xcrun notarytool submit "$1" "${NOTARY_AUTH[@]}" --wait --timeout 30m; then
        notary_unfinished "$1"
        return 1
    fi
}
