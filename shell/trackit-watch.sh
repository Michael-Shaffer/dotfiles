# trackit-watch.sh — log each interactive bash command for TrackIt's terminal watcher.
#
# Usage:  sourced from .bashrc (not run). Pause/resume with `twatch off|on`.
#
# Writes one JSON line per command to
#   ~/.local/state/trackit-watch/bash-YYYY-MM-DD.jsonl
#   {"ts":..,"src":"bash","kind":"cmd","id":..,"cmd":..,"cwd":..,"exit":0,"dur_ms":12}
# Commands typed with a leading space are skipped (like HISTCONTROL=ignorespace).
# Token-looking strings (sk-…, ghp_…, KEY=…, Bearer …, long hex/base64) become
# [REDACTED] before anything is written. Password prompts are read by the
# program, not the shell, so they never reach this hook.
#
# With ble.sh the command text comes from its PREEXEC hook; without it, from
# `history 1` (which already drops leading-space commands).
# Sourced into the interactive shell, so no `set -euo pipefail` here.

__tw_dir=${TRACKIT_WATCH_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/trackit-watch}
__tw_cmd=
__tw_start=
__tw_hist=
__tw_seq=0

# Microseconds since the epoch into $__tw_us, without forking.
__tw_now_us() { __tw_us=${EPOCHREALTIME//[.,]/}; }

__tw_json() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\t'/\\t}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//[$'\001'-$'\037']/}
  printf '"%s"' "$s"
}

__tw_redact() {
  sed -E \
    -e 's/(sk-|gh[pousr]_|github_pat_|xox[abprs]-|AKIA)[A-Za-z0-9_-]{12,}/[REDACTED]/g' \
    -e 's/([A-Za-z0-9_]*(KEY|TOKEN|SECRET|PASSW|PWD|AUTH|CRED)[A-Za-z0-9_]*[=:])[^[:space:];&|"'\'']+/\1[REDACTED]/Ig' \
    -e 's/(bearer[[:space:]]+)[^[:space:]"'\'']+/\1[REDACTED]/Ig' \
    -e 's#(://[^/:@[:space:]]+:)[^@[:space:]]+@#\1[REDACTED]@#g' \
    -e 's/(--?(password|passwd|pass|token|api-key|apikey|secret)[= ])[^[:space:];&|"'\'']+/\1[REDACTED]/Ig' \
    -e 's/[A-Fa-f0-9]{32,}/[REDACTED]/g' \
    -e 's/[A-Za-z0-9+_=-]{40,}/[REDACTED]/g' \
    <<< "$1"
}

# ble.sh PREEXEC: $1 is the command line about to run.
__tw_preexec() {
  __tw_cmd=$1
  __tw_now_us
  __tw_start=$__tw_us
}

# Called before each prompt with the last command's exit status.
__tw_precmd() {
  local status=${1:-0} cmd=$__tw_cmd start=$__tw_start dur=null
  __tw_cmd= __tw_start=
  if [[ -z ${BLE_VERSION-} ]]; then
    # No ble.sh: take the newest history entry, once per history number.
    local line num
    line=$(HISTTIMEFORMAT= builtin history 1)
    [[ $line =~ ^[[:space:]]*([0-9]+)[*[:space:]]+(.*)$ ]] || return 0
    num=${BASH_REMATCH[1]} cmd=${BASH_REMATCH[2]}
    [[ $num == "$__tw_hist" ]] && return 0
    __tw_hist=$num
    [[ -n ${STARSHIP_START_TIME-} ]] && start=$((STARSHIP_START_TIME * 1000))
  fi
  [[ -z $cmd || $cmd == [[:space:]]* || -e $__tw_dir/paused ]] && return 0
  local ts day frac
  __tw_now_us
  [[ -n $start ]] && dur=$(( (__tw_us - start) / 1000 ))
  ts=${start:-$__tw_us}
  printf -v frac '%06d' $((ts % 1000000))
  ts=$((ts / 1000000)).$frac
  printf -v day '%(%F)T' -1
  __tw_seq=$((__tw_seq + 1))
  [[ -d $__tw_dir ]] || mkdir -p -m 700 "$__tw_dir"
  printf '{"ts":%s,"src":"bash","kind":"cmd","id":"%s-%s","cmd":%s,"cwd":%s,"exit":%s,"dur_ms":%s}\n' \
    "$ts" "$$" "$__tw_seq" "$(__tw_json "$(__tw_redact "$cmd")")" "$(__tw_json "$PWD")" \
    "$status" "$dur" >> "$__tw_dir/bash-$day.jsonl"
}

if [[ ${BLE_VERSION-} ]]; then
  blehook PREEXEC+=__tw_preexec
fi

# Starship calls starship_precmd_user_func (.bashrc's __precmd) every prompt;
# without Starship, hook PROMPT_COMMAND directly.
if ! command -v starship >/dev/null 2>&1; then
  __tw_prompt_command() { __tw_precmd "$?"; }
  PROMPT_COMMAND="__tw_prompt_command${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
fi

# Drop logs older than 14 days, at most once a day, in the background.
if [[ ! -e $__tw_dir/.pruned-$(date +%F) ]] && command -v twatch >/dev/null 2>&1; then
  ( twatch prune && rm -f "$__tw_dir"/.pruned-* && : > "$__tw_dir/.pruned-$(date +%F)" ) >/dev/null 2>&1 &
  disown 2>/dev/null
fi
