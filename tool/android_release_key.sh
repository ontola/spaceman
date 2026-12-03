#!/usr/bin/env bash
# Makes the key SpaceMan's Android releases are signed with and stores it in
# the repository secrets, so CI signs every APK with it. Run once, on your own
# machine, and keep the .jks and its password somewhere safe (a password
# manager): Android only installs updates signed with the same key, so losing
# it means every user has to uninstall and reinstall.
#
# Usage: tool/android_release_key.sh [path/to/spaceman-release.jks]
# Needs keytool (comes with any JDK or Android Studio), openssl and gh,
# logged in with access to the repository's secrets.
set -euo pipefail

keystore="${1:-$HOME/spaceman-release.jks}"
alias=spaceman
repo=ontola/spaceman

# The password goes in a file next to the keystore (readable only by you),
# never on screen, so it stays out of terminal logs.
passfile="$keystore.password"
if [ -e "$keystore" ]; then
  echo "$keystore exists; using it."
  if [ -e "$passfile" ]; then
    password="$(cat "$passfile")"
  else
    read -rsp "Its password: " password; echo
  fi
else
  umask 077
  password="$(openssl rand -base64 24 | tr -d '/+=')"
  printf '%s' "$password" > "$passfile"
  keytool -genkeypair -keystore "$keystore" -alias "$alias" \
    -keyalg RSA -keysize 4096 -validity 36500 \
    -storepass:file "$passfile" -keypass:file "$passfile" \
    -dname "CN=SpaceMan, O=Ontola, C=NL"
  echo "Made $keystore, password in $passfile."
  echo "Back both up somewhere safe (a password manager), then you may delete them here."
fi

base64 < "$keystore" | tr -d '\n' | gh secret set ANDROID_KEYSTORE --repo "$repo"
printf '%s' "$password" | gh secret set ANDROID_KEYSTORE_PASSWORD --repo "$repo"
printf '%s' "$password" | gh secret set ANDROID_KEY_PASSWORD --repo "$repo"
printf '%s' "$alias" | gh secret set ANDROID_KEY_ALIAS --repo "$repo"
echo "Secrets set on $repo. The next CI build signs the APK with this key."
