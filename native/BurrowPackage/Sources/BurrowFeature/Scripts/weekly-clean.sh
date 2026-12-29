#!/bin/bash
# The weekly clean. Like the app's own (Mole.clean in Engines.swift), it swaps in a temporary
# whitelist and starts Mole only once that is on disk. If anything is off, it cleans nothing.
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
D="$HOME/Library/Application Support/Burrow"
W="$HOME/.config/mole/whitelist"
B="$D/whitelist.weekly.bak"     # your whitelist while this runs
N="$D/whitelist.weekly.none"    # …or a note that you had none
T="$D/whitelist.weekly.tmp"
mark="# Burrow, this run only"

stop() {   # why (fixed text only: it goes into JSON and AppleScript)
  rm -f "$T"
  printf '{"t":%s,"kind":"weekly-clean","freed":0,"code":1,"how":"scheduled","note":"%s"}\n' "$(date +%s)" "$1" >> "$D/history.jsonl"
  osascript -e "display notification \"Nothing was cleaned. $1.\" with title \"Burrow\""
  exit 1
}

# One clean at a time: the app holds the same lock. This waits for it, up to the 30 minutes a
# clean may take. macOS drops the lock if its holder is killed.
if [ "${1:-}" != "--locked" ]; then
  mkdir -p "$D" || exit 1
  /usr/bin/lockf -k -s -t 1800 "$D/clean.lock" /bin/bash "$0" --locked
  code=$?
  [ "$code" = 75 ] && stop "Another clean was still running"
  exit "$code"
fi

mkdir -p "$(dirname "$W")" || stop "Could not open Mole's settings folder"
[ -L "$W" ] && W=$(readlink -f "$W")   # a linked file (dotfiles) is written where it really is
[ -n "$W" ] || stop "Could not find where your keep list is"

# Replaces the whitelist in one step, and only with a complete copy.
put() { cp "$1" "$W.burrow" && cmp -s "$1" "$W.burrow" && mv -f "$W.burrow" "$W" && cmp -s "$1" "$W"; }
restore() {
  if [ -f "$N" ]; then rm -f "$W" && rm -f "$N"
  elif [ -f "$B" ]; then put "$B" && rm -f "$B"; fi
  rm -f "$T" "$W.burrow"
}

# Left by a run that was killed. Without the mark the whitelist is yours, so it stays.
[ -f "$D/whitelist.restore.json" ] && stop "Open Burrow once so it can put your keep list back"
if [ -f "$B" ] || [ -f "$N" ]; then
  # What Burrow 0.3.0 added, without a mark.
  before() { cat "$B"; printf '%s\n' "$HOME/.Trash" "$HOME/.Trash/*" "$HOME/Library/CloudStorage" "$HOME/Library/CloudStorage/*" "$HOME/Library/Mobile Documents*"; }
  if grep -qF "$mark" "$W" 2>/dev/null || { [ -f "$B" ] && { [ ! -e "$W" ] || before | cmp -s - "$W"; }; }; then restore
  else [ -f "$B" ] && mv -f "$B" "$B.old"; rm -f "$N"; fi
  { [ -f "$B" ] || [ -f "$N" ]; } && stop "Could not put your keep list back after an interrupted clean"
fi
mo=$(command -v mo) || stop "Mole is not installed"

# A whitelist file switches off Mole's built-in one, so with none, start from those defaults
# (DEFAULT_WHITELIST_PATTERNS in Mole's lib/core/base.sh; Mole 1.74's copy as a fallback).
if [ -e "$W" ]; then
  { cat "$W" && echo; } > "$T" || stop "Could not read your keep list"
else
  base="$(dirname "$(readlink -f "$mo")")/../libexec/lib/core/base.sh"
  defaults=$(awk '/DEFAULT_WHITELIST_PATTERNS=\(/{p=1;next} p&&/^\)/{exit} p' "$base" 2>/dev/null | sed -n 's/^ *"\(.*\)"$/\1/p' | sed "s|\$HOME|$HOME|; s|\$FINDER_METADATA_SENTINEL|FINDER_METADATA|; s|\$DS_STORE_SENTINEL|DS_STORE|")
  if [ -z "$defaults" ]; then
    defaults=$(printf '%s\n' "$HOME/Library/Caches/ms-playwright*" "$HOME/Library/Caches/camoufox*" "$HOME/Library/Caches/Cypress*" \
      "$HOME/.gradle/caches/*" "$HOME/.gradle/daemon/*" "$HOME/.ollama/models/*" "$HOME/Library/Caches/com.nssurge.surge-mac/*" \
      "$HOME/Library/Application Support/com.nssurge.surge-mac/*" "$HOME/Library/Caches/org.R-project.R/R/renv/*" \
      "$HOME/Library/Caches/JetBrains*" "$HOME/Library/Caches/com.jetbrains.toolbox*" "$HOME/Library/Caches/tealdeer/tldr-pages" \
      "$HOME/Library/Application Support/JetBrains*" "$HOME/Library/Caches/com.apple.finder" "$HOME/Library/Mobile Documents*" FINDER_METADATA)
  fi
  printf '%s\n' "$defaults" > "$T" || stop "Could not save the keep list"
fi

# Never empty the Trash unattended: it is Burrow's undo for files it moved there.
# The rest is Guard.neverInsideHome (Safety.swift): places Burrow never touches. A test keeps the two the same.
never=(".Trash" "Library/Mobile Documents" "Library/CloudStorage" "Library/Keychains" "Library/Mail" "Library/Mail Downloads"
  "Library/Messages" "Library/Containers/com.apple.mail" "Library/Containers/com.apple.MobileSMS"
  "Library/Group Containers/group.com.apple.notes" "Library/Application Support/AddressBook"
  "Library/Application Support/CallHistoryDB" "Library/Application Support/Burrow" "Pictures/Photos Library.photoslibrary"
  ".ssh" ".gnupg" ".claude/memory" ".claude/settings.json" ".claude/CLAUDE.md" ".claude/projects/*/memory"
  ".codex/memories" ".codex/config.toml")
keep=("$mark" "$HOME/Library/Mobile Documents*")
for p in "${never[@]}"; do keep+=("$HOME/$p" "$HOME/$p/*"); done
printf '%s\n' "${keep[@]}" "# end" >> "$T" || stop "Could not save the keep list"
[ "$(tail -n 1 "$T")" = "# end" ] || stop "Could not save the keep list"

if [ -e "$W" ]; then
  cp "$W" "$B" && cmp -s "$W" "$B" || { rm -f "$B"; stop "Could not copy your keep list"; }
else
  echo none > "$N" || { rm -f "$N"; stop "Could not save the keep list"; }
fi
trap restore EXIT
trap 'exit 143' TERM INT HUP
put "$T" || stop "Could not save the keep list"

b=$(df -k / | awk 'NR==2{print $4}')
mo clean </dev/null > "$D/last-scheduled-clean.log" 2>&1
code=$?
a=$(df -k / | awk 'NR==2{print $4}')
f=$(( (a-b)*1024 )); [ "$f" -lt 0 ] && f=0
printf '{"t":%s,"kind":"weekly-clean","freed":%s,"code":%s,"how":"scheduled"}\n' "$(date +%s)" "$f" "$code" >> "$D/history.jsonl"
gb=$(awk -v f="$f" 'BEGIN{printf "%.1f", f/1073741824}')
if [ "$code" = 0 ]; then say="Weekly clean finished. Freed $gb GB."; else say="The weekly clean stopped early. Freed $gb GB."; fi
osascript -e "display notification \"$say\" with title \"Burrow\""
