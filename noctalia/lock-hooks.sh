#!/usr/bin/env bash

#  ╻  ┏━┓┏━╸╻┏   ╻ ╻┏━┓┏━┓╻┏ ┏━┓
#  ┃  ┃ ┃┃  ┣┻┓  ┣━┫┃ ┃┃ ┃┣┻┓┗━┓
#  ┗━╸┗━┛┗━╸╹ ╹  ╹ ╹┗━┛┗━┛╹ ╹┗━┛
# Screen lock/unlock hooks - pauses media, clears credentials after timeout,
# powers off monitors, and records each decision in
# ${XDG_STATE_HOME:-$HOME/.local/state}/lock-hooks.log.

set -euo pipefail

pid_file="${XDG_RUNTIME_DIR}/lock-hooks-pids"

state_dir="${XDG_STATE_HOME:-}"
if [[ -z "${state_dir}" && -n "${HOME:-}" ]]; then
  state_dir="${HOME}/.local/state"
fi
log_file="${state_dir:+${state_dir}/lock-hooks.log}"

log() {
  [[ -n "${log_file}" ]] || return 0

  mkdir -p "${state_dir}" 2> /dev/null || :
  printf '%s %s\n' "$(date --iso-8601=seconds)" "$*" 2> /dev/null >> "${log_file}" || :
}

# exec keeps the timer's process as the client, so unlock still stops a flush
# that has started.
flush_passphrase_cache() {
  log "flush: gpg-connect-agent reloadagent"
  exec gpg-connect-agent reloadagent /bye
}

cancel_timers() {
  local cancelled=0

  if [[ -f "${pid_file}" ]]; then
    while read -r pid; do
      if kill "${pid}" 2> /dev/null; then
        cancelled=$((cancelled + 1))
      fi
    done < "${pid_file}"
    rm "${pid_file}"
  fi

  echo "${cancelled}"
}

lock() {
  local cancelled
  cancelled="$(cancel_timers)"

  noctalia msg media pause &

  : > "${pid_file}"

  local agent_conf_target
  agent_conf_target="$(readlink "${HOME:-}/.gnupg/gpg-agent.conf" 2> /dev/null || :)"
  if [[ -z "${agent_conf_target}" ]]; then
    agent_conf_target="not-a-symlink"
  fi

  local treats_as_extended="yes"
  local flush_scheduled="no"

  if [[ "${agent_conf_target}" != *extended* ]]; then
    treats_as_extended="no"
    flush_scheduled="yes"

    (sleep 1m && sudo -K) &
    echo $! >> "${pid_file}"

    (sleep 15m && flush_passphrase_cache) &
    echo $! >> "${pid_file}"
  fi

  (sleep 5m && niri msg action power-off-monitors) &
  echo $! >> "${pid_file}"

  log "lock agent-conf=${agent_conf_target} extended=${treats_as_extended} flush-scheduled=${flush_scheduled} cancelled=${cancelled}"
}

unlock() {
  local cancelled
  cancelled="$(cancel_timers)"

  log "unlock cancelled=${cancelled}"
}

case "${1:-}" in
  lock) lock ;;
  unlock) unlock ;;
esac
