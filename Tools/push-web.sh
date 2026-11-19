#!/bin/zsh
# Sends today.json and week.md to daybook-web on the desktop, so the page there
# matches the Mac. Run by the launchd agent (make web-agent) whenever Daybook
# rewrites today.json, and every 10 minutes as a fallback.
#
# The token is in the login Keychain, never in a file:
#   security add-generic-password -U -s daybook-web -a push-token -w '<token>'
# DAYBOOK_WEB_URL overrides the desktop's address.
set -u

url=${DAYBOOK_WEB_URL:-http://arkans-pc1:8098}
dir="$HOME/Library/Application Support/Daybook"
token=$(security find-generic-password -s daybook-web -a push-token -w 2>/dev/null) || {
  echo "$(date '+%F %T') no daybook-web token in the Keychain" >&2
  exit 0
}

for f in today.json week.md; do
  [[ -f "$dir/$f" ]] || continue
  # The token goes through a header file on stdin so it never shows in `ps`.
  if ! printf 'Authorization: Bearer %s\n' "$token" |
      curl -fsS --max-time 5 -o /dev/null -X PUT -H @- \
        --data-binary @"$dir/$f" "$url/api/files/$f" 2>/dev/null; then
    # The desktop is off at night, so this is normal; stop after the first miss.
    exit 0
  fi
done
