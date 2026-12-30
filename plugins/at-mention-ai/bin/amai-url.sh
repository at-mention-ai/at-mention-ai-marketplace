# Shared check for AMAI_URL before a saved @ai key is sent or a script is fetched.
# Sourced by the plugin's shell hooks (amai-session-start.sh, amai-session-end.sh,
# amai-note-reminder.sh). amai and amai-wait.sh carry the same block inline so
# they keep working when downloaded and run on their own; scripts/check.sh checks
# that all three copies stay identical.
#
# --- amai-url-check ---
# Prints curl's --proto value (=https, or =http for this computer: 127.0.0.1,
# localhost or [::1]) when $1 is safe to send a key to or fetch a script from;
# returns 1 otherwise. Rejects "@" (userinfo can hide another host) and
# backslashes in the authority for both https:// and http://.
amai_url_proto() {
  local u auth port
  u="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$u" in
    https://*)
      auth="${u#https://}"
      case "$auth" in *\\*) return 1 ;; esac
      auth="${auth%%[/?#]*}"
      case "$auth" in ''|*[[:space:]]*|*@*) return 1 ;; esac
      printf '%s' '=https'
      return 0
      ;;
    http://*)
      auth="${u#http://}"
      case "$auth" in *\\*) return 1 ;; esac
      auth="${auth%%[/?#]*}"
      case "$auth" in *@*) return 1 ;; esac
      case "$auth" in
        localhost|127.0.0.1|'[::1]') printf '%s' '=http'; return 0 ;;
        localhost:*) port="${auth#localhost:}" ;;
        127.0.0.1:*) port="${auth#127.0.0.1:}" ;;
        '[::1]':*) port="${auth#??????}" ;;
        *) return 1 ;;
      esac
      case "$port" in ''|*[!0-9]*) return 1 ;; *) printf '%s' '=http'; return 0 ;; esac
      ;;
  esac
  return 1
}
amai_unsafe_url_message() {
  local raw="$1" src="${2:-}" shown
  shown="$(printf '%s' "$raw" | tr -cd 'A-Za-z0-9:/._~%?&=+@[]-' | cut -c1-200)"
  printf 'refusing to send the @ai key to %s%s: only https:// (without @ userinfo) is allowed, or http:// for this computer (127.0.0.1, localhost or [::1]).' "$shown" "${src:+ (from $src)}"
}
# --- /amai-url-check ---
