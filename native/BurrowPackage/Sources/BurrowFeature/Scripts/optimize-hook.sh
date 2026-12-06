# Burrow: loaded through BASH_ENV for `mo optimize` only. Inside Mole's
# bin/optimize.sh it prints one line per task, "@@burrow <action> <outcome>",
# so Burrow reads Mole's own result (applied, unchanged, skipped, unavailable,
# attention, failed) instead of guessing from the wording. Every other bash
# process Mole starts returns at once. If Mole changes its internals this does
# nothing and Burrow falls back to reading the text.
__burrow_self="$(ps -o args= -p $$ 2>/dev/null)"
case "$__burrow_self" in *"/bin/optimize.sh"*) ;; *) unset __burrow_self; return 0 ;; esac
__burrow_script="${__burrow_self#*/bin/bash }"
__burrow_script="${__burrow_script%% -*}"
__burrow_lib="$(dirname "$__burrow_script")/../lib/optimize/outcomes.sh"
unset __burrow_self __burrow_script
[[ -f "$__burrow_lib" ]] || { unset __burrow_lib; return 0; }
# optimize.sh sources the same file later; its load guard keeps this copy.
source "$__burrow_lib" || return 0
unset __burrow_lib
set +euo pipefail
declare -F optimize_task_finish > /dev/null || return 0
eval "$(declare -f optimize_task_finish | sed '1s/^optimize_task_finish/__burrow_finish/')"
optimize_task_finish() {
    local __o="${MOLE_OPTIMIZE_TASK_OUTCOME:-}"
    __burrow_finish "$@" || return $?
    printf '@@burrow %s %s\n' "$1" "$__o"
}
