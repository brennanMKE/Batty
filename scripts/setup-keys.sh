#!/usr/bin/env zsh

NOTARY_PROFILE="${BATTY_NOTARY_PROFILE:-sstools-notary}"

xcrun notarytool store-credentials "$NOTARY_PROFILE" \
    --key ~/.appstoreconnect/AuthKey_DWLP54ACTJ.p8 \
    --key-id DWLP54ACTJ \
    --issuer 69a6de6e-9f19-47e3-e053-5b8c7c11a4d1
