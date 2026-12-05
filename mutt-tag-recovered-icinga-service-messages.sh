#!/bin/bash

mbox=/var/spool/mail/`id -u -n`

help() {
  echo 'usage: mutt-tag-recovered-icinga-service-messages.sh'
  echo '       mutt-tag-recovered-icinga-service-messages.sh --help'
  echo
  echo '   * finds the last email in /var/spool/mail/<current user>'
  echo '     whose subject matches "[RECOVERY] <service description> OK!"'
  echo '     or "[RECOVERY] Host <host>..."'
  echo '   * tags that message and all previous messages with subject'
  echo '     "...<service description> or ... <host>"'
  echo '   * then it opens the mbox in mutt for review'
  echo '   * which allows you to delete those messages with'
  echo "     ';' (apply) 'd' (delete) '\$' (expunge). Also"
  echo "     useful '/' (search) '~T' (tagged message)"
  echo
  echo '   Assumes the mbox is append-only, i.e. message order in'
  echo '   the file matches chronological order.'
  echo
  exit 1
}

[ "$1" == "--help" ] && help

set -e          # stop on error
set -u          # stop on undefined variable
set -o pipefail # stop part of pipeline failing

# avoid multibyte-decode warnings/errors on binary mail bodies
# makes every tool in the script (awk, sed, grep, cut) treat the
# mbox as raw bytes instead of trying to decode it as
# UTF-8/locale-specific multibyte text.
export LC_ALL=C

[ -f "$mbox" ]             || { echo "ERROR: mbox file not found: $mbox"           >&2; exit 2; }
command -v mutt >/dev/null || { echo "ERROR: mutt is not installed or not in PATH" >&2; exit 3; }

work_file=$(mktemp)
cmd_file=$( mktemp)
trap 'rm -f "$work_file" "$cmd_file"' EXIT

# dump "<index>\t<message-id>\t<subject>" for every message, in file order
awk '
  function flush() {
    print idx "\t" msgid "\t" subject
  }
  BEGIN { started = 0; idx = -1 }
  /^From / && started == 1 { flush(); idx++; msgid = ""; subject = "" }
  /^From / && started == 0 { started = 1; idx = 0; msgid = ""; subject = "" }
  /^[Mm]/ && tolower(substr($0, 1, 11)) == "message-id:" {
    line = $0
    sub(/^[^:]*:[ \t]*/, "", line)
    gsub(/^<|>$/, "", line)
    msgid = line
  }
  /^[Ss]/ && tolower(substr($0, 1, 8)) == "subject:" {
    line = $0
    sub(/^[^:]*:[ \t]*/, "", line)
    subject = line
  }
  END { if (started == 1) flush() }
' "$mbox" > "$work_file"

escape_regex() {
  # neutralize ERE metacharacters (. [ ] * ^ $ ( ) + ? { } | \) in each raw Message-ID
  sed -E 's/[.[\*^$()+?{}|\\]/\\&/g' <<< "$1"
}

escape_mutt() {
  # doubles any backslash that previous step introduced (plus escape stray
  # "), so the literal-match intent survives mutt's own string parsing.
  sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' <<< "$1"
}

tag_matches() {
  local awk_match="$1"
  local kind_of_check="$2"

  local recovery_line=$(awk -F'\t' "$awk_match" "$work_file" | tail -n 1)

  if [ "$recovery_line" == "" ]; then
    echo "INFO: there is no message with subject matching $kind_of_check with '[RECOVERY] ...!'." >&2

  else

    local recovery_idx=$(    cut -f1 <<< "$recovery_line")
    local recovery_msgid=$(  cut -f2 <<< "$recovery_line")
    local recovery_subject=$(cut -f3 <<< "$recovery_line")

    local check

    [ -n "$recovery_msgid" ] || { echo "ERROR: recovery message \"$recovery_subject\" has no Message-ID header, cannot tag it" >&2; exit 5; }

    if [ "$kind_of_check" == "service" ]; then
      check=$(sed -E 's/^\[RECOVERY\] (.+) OK!\r?$/\1/'         <<< "$recovery_subject")
      check="[PROBLEM] $check "

    elif [ "$kind_of_check" == "host" ]; then
      check=$(sed -E 's/^\[RECOVERY\] Host (.+) is UP!\r?$/\1/' <<< "$recovery_subject")
      check="[PROBLEM] Host $check "

    else
      echo "ERROR: unknown service" >&2
      exit 6

    fi

    mapfile -t prev_msgids < <(
      awk -F'\t' -v idx="$recovery_idx" -v check="$check" '
        $1 < idx && $2 != "" && index($3, check) > 0 { print $2 }
      ' "$work_file"
    )

    local all_msgids=("${prev_msgids[@]}" "$recovery_msgid")

    echo "Found recovery message for '$check', tagging ${#all_msgids[@]} message(s) and opening mutt."

    # push *prepends to the pending keystroke queue*, thus we
    # need to push the key combination to search the first tagged
    # message *before* tagging messages
    #
    printf  '%s\n' 'push "<first-entry><search>~T\n"'           >> "$cmd_file"

    for id in "${all_msgids[@]}"; do
      local id_pattern=$(escape_mutt "$(escape_regex "$id")")
      printf 'push "<tag-pattern>~i %s<enter>"\n' "$id_pattern" >> "$cmd_file"
    done

    printf 'color index brightyellow default "~T"\n'            >> "$cmd_file"

    mutt -f "$mbox" -e "source $cmd_file"
  fi
}

tag_matches '$3 ~ /^\[RECOVERY\] .+ OK!\r?$/'         service
tag_matches '$3 ~ /^\[RECOVERY\] Host .+ is UP!\r?$/' host

