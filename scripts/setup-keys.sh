#!/usr/bin/env zsh
# Store the App Store Connect key in a notarytool Keychain profile.
#
# Releases don't need this: they use the key file directly
# (scripts/notary-auth.sh). It is for someone who wants a profile on purpose
# and then sets NOTARY_PROFILE. A profile can't be read while the screen is
# locked.
#
# Usage:
#   scripts/setup-keys.sh <profile-name>
#   NOTARY_PROFILE=<profile-name> scripts/setup-keys.sh

PROFILE_NAME="${1:-${NOTARY_PROFILE:-}}"

if [[ -z "$PROFILE_NAME" || "$PROFILE_NAME" == -* ]]; then
    print -u2 "usage: scripts/setup-keys.sh <profile-name>   (or set NOTARY_PROFILE)"
    print -u2 "       Releases don't need a Keychain profile; they use the key file directly."
    exit 2
fi

# export-release-credentials.sh and import-release-credentials.sh read the key
# file's path from the first key argument in this file. Keep that line as it is.
xcrun notarytool store-credentials "$PROFILE_NAME" \
    --key ~/.appstoreconnect/AuthKey_DWLP54ACTJ.p8 \
    --key-id DWLP54ACTJ \
    --issuer 69a6de6e-9f19-47e3-e053-5b8c7c11a4d1
