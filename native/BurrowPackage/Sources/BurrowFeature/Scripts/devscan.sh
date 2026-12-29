#!/bin/bash
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
# Folders tools rebuild. Only ones git ignores and tracks nothing in are listed.
rebuilt=(\( -name node_modules -o -name .next -o -name dist -o -name target -o -name .build -o -name build -o -name .turbo -o -name .parcel-cache \))

# Which program is working in each folder (its current directory), so a worktree in use is left alone.
[ -n "${1:-}" ] || BURROW_CWDS=$(lsof -a -d cwd -u "$(id -u)" -Fcn 2>/dev/null | awk '/^c/{c=substr($0,2)} /^n\//{print substr($0,2) "\t" c}' | sort -u)
export BURROW_CWDS

ignored() {   # folder: is it ignored, with nothing tracked inside?
  local parent name
  parent=$(dirname "$1"); name=$(basename "$1")
  [ -z "$(git -C "$parent" ls-files -- ":(literal)$name" 2>/dev/null | head -1)" ] && git -C "$parent" check-ignore -q -- "$name" 2>/dev/null
}

# One worktree: W repo path branch committed touched uncommitted merged kb program, then B worktree folder modified kb.
worktree() {
  local repo wt br merged ts mt t dirty kb busy a
  IFS=$'\t' read -r repo wt br merged <<< "$1"
  if [ ! -d "$wt" ]; then printf 'W\t%s\t%s\t%s\t0\t0\t0\t0\t0\t\n' "$repo" "$wt" "$br"; return; fi
  ts=$(git -C "$wt" log -1 --format=%ct 2>/dev/null || echo 0)
  # Touched: the folder, the last commit or checkout here, or any uncommitted file.
  mt=$(cd "$wt" 2>/dev/null && { stat -f %m . "$(git rev-parse --git-path logs/HEAD 2>/dev/null)"; git ls-files -m -o --exclude-standard -z 2>/dev/null | xargs -0 stat -f %m; } 2>/dev/null | sort -rn | head -1)
  dirty=$(git --no-optional-locks -C "$wt" status --porcelain --untracked-files=normal 2>/dev/null | wc -l | tr -d ' ')
  busy=$(printf '%s\n' "$BURROW_CWDS" | WT="$(cd "$wt" 2>/dev/null && pwd -P)" awk -F'\t' '$1==ENVIRON["WT"] || index($1, ENVIRON["WT"] "/")==1 {print $2; exit}')
  find "$wt" -mindepth 1 -maxdepth 5 \( -name .git -o -name worktrees \) -prune -o -type d "${rebuilt[@]}" -prune -print 2>/dev/null | while IFS= read -r a; do
    ignored "$a" || continue
    kb=$(du -sk "$a" 2>/dev/null | cut -f1)
    [ "${kb:-0}" -gt 10240 ] && printf 'B\t%s\t%s\t%s\t%s\n' "$wt" "$a" "$(stat -f %m "$a" 2>/dev/null || echo 0)" "$kb"
  done
  kb=$(du -sk "$wt" 2>/dev/null | cut -f1)
  printf 'W\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$repo" "$wt" "$br" "${ts:-0}" "${mt:-0}" "$dirty" "$merged" "${kb:-0}" "$busy"
}

# One build folder outside the worktrees: A folder modified parent-modified kb.
build() {
  local a="$1" parent name mt pm kb
  parent=$(dirname "$a"); name=$(basename "$a")
  if git -C "$parent" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    ignored "$a" || return
  else
    case "$name" in node_modules|.next|.turbo|.parcel-cache) ;; *) return ;; esac
  fi
  mt=$(stat -f %m "$a" 2>/dev/null || echo 0); pm=$(stat -f %m "$parent" 2>/dev/null || echo 0)
  kb=$(du -sk "$a" 2>/dev/null | cut -f1)
  [ "${kb:-0}" -gt 51200 ] && printf 'A\t%s\t%s\t%s\t%s\n' "$a" "$mt" "$pm" "$kb"
}

# "worktree" and "build" run again as this script's children, four at a time: measuring is the slow part.
case "${1:-}" in --worktree) worktree "$2"; exit 0 ;; --build) build "$2"; exit 0 ;; esac

roots=("$HOME/Documents" "$HOME/Projects" "$HOME/GitHub" "$HOME/dev" "$HOME/code" "$HOME/Developer")
if [ -f "$HOME/.config/mole/purge_paths" ]; then
  while IFS= read -r l; do case "$l" in ''|'#'*) ;; *) roots+=("${l/#\~/$HOME}");; esac; done < "$HOME/.config/mole/purge_paths"
fi
repos=$(for r in "${roots[@]}"; do [ -d "$r" ] && find "$r" -maxdepth 5 \( -name node_modules -o -name Library -o -name .Trash -o -name worktrees \) -prune -o -name .git -type d -print 2>/dev/null; done | sort -u)

# Everything that isn't in a project, measured alongside the worktrees.
elsewhere() {
dd="$HOME/Library/Developer/Xcode/DerivedData"
[ -d "$dd" ] && printf 'X\t%s\t%s\n' "$dd" "$(du -sk "$dd" 2>/dev/null | cut -f1)"
for d in .claude .codex .cursor .gemini .ollama .windsurf .continue .aider .copilot; do
  [ -d "$HOME/$d" ] && printf 'G\t%s\t%s\n' "$d" "$(du -sk "$HOME/$d" 2>/dev/null | cut -f1)"
done
for pair in ".claude:$HOME/.claude/projects" ".codex:$HOME/.codex/sessions"; do
  name="${pair%%:*}"; dir="${pair#*:}"
  [ -d "$dir" ] || continue
  out=$(find "$dir" -type f -name '*.jsonl' -not -path '*/memory/*' -mtime +30 -print0 2>/dev/null | xargs -0 stat -f %z 2>/dev/null | awk '{n++; s+=$1} END{printf "%d\t%d", n, s}')
  printf 'O\t%s\t%s\t%s\n' "$name" "$dir" "$out"
done
loaded=$(launchctl list 2>/dev/null)
for f in "$HOME/Library/LaunchAgents"/*.plist; do
  [ -f "$f" ] || continue
  label=$(plutil -extract Label raw "$f" 2>/dev/null)
  prog=$(plutil -extract Program raw "$f" 2>/dev/null || plutil -extract ProgramArguments.0 raw "$f" 2>/dev/null)
  ex=0; [ -e "$prog" ] && ex=1
  pid=$(printf '%s\n' "$loaded" | awk -v l="$label" '$3==l{print $1}')
  printf 'L\t%s\t%s\t%s\t%s\t%s\n' "$f" "$label" "$prog" "$ex" "${pid:--}"
done
}
elsewhere &

list=$(while IFS= read -r g; do
  [ -n "$g" ] || continue
  repo="${g%/.git}"
  merged=$(git -C "$repo" branch --merged 2>/dev/null | sed 's/^[*+ ]*//')
  git -C "$repo" worktree list --porcelain 2>/dev/null | awk -v repo="$repo" '/^worktree /{p=substr($0,10)} /^branch /{b=substr($0,8)} /^detached/{b="(detached)"} /^$/{ if (p!="" && p!=repo) print p "\t" (b==""?"(no branch)":b); p=""; b=""} END{ if (p!="" && p!=repo) print p "\t" (b==""?"(no branch)":b)}' | while IFS=$'\t' read -r wt br; do
    br="${br#refs/heads/}"
    m=0; printf '%s\n' "$merged" | grep -Fxq -- "$br" && m=1
    printf '%s\t%s\t%s\t%s\n' "$repo" "$wt" "$br" "$m"
  done
done <<< "$repos")
# How many are coming, so Burrow can show progress.
printf 'N\t%s\n' "$(printf '%s' "$list" | grep -c '')"
[ -n "$list" ] && printf '%s\n' "$list" | tr '\n' '\0' | xargs -0 -P 4 -n 1 /bin/bash "$0" --worktree

for r in "${roots[@]}"; do
  [ -d "$r" ] || continue
  find "$r" -maxdepth 6 \( -name .git -o -name Library -o -name .Trash \) -prune -o -type d "${rebuilt[@]}" -prune -print 2>/dev/null
done | sort -u | WTS="$(printf '%s\n' "$list" | cut -f2)" awk 'BEGIN{n=split(ENVIRON["WTS"], w, "\n")} {for(i=1;i<=n;i++) if (w[i]!="" && index($0, w[i] "/")==1) next; print}' | tr '\n' '\0' | xargs -0 -P 4 -n 1 /bin/bash "$0" --build
wait
true
