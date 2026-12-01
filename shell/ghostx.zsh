# Ghostx restore integration for zsh.
#
# Every restored Ghostty surface starts a fresh shell. The first shell in a
# Ghostty process claims a one-shot lock and restores all mapped surfaces after
# Ghostty finishes rebuilding its native window state.

if [[ -o interactive && -z "${SSH_CONNECTION:-}" && "${TERM_PROGRAM:l}" == "ghostty" ]]; then
  _ghostx_runtime="${XDG_DATA_HOME:-$HOME/.local/share}/ghostx/runtime"
  if [[ -x "$_ghostx_runtime/libexec/restore-codex-sessions" ]]; then
    "$_ghostx_runtime/libexec/restore-codex-sessions" >/dev/null 2>&1 &!
  fi
  unset _ghostx_runtime
fi

if [[ -o interactive && -z "${SSH_CONNECTION:-}" && "${TERM_PROGRAM:l}" == rex &&
      -z "${_ghostx_rex_loaded:-}" ]] && (( ! $+functions[codex] && ! $+aliases[codex] )); then
  _ghostx_rex_loaded=1
  _ghostx_rex_state="${XDG_DATA_HOME:-$HOME/.local/share}/ghostx/runtime/libexec/rex-codex-state"
  _ghostx_rex_title="${XDG_DATA_HOME:-$HOME/.local/share}/ghostx/runtime/shell/rex-title.lua"

  # Returning to the shell (including Ctrl+C) ends this exact invocation.
  # A Rex server crash takes the shell with it, leaving the invocation active.
  _ghostx_rex_run() {
    local -x GHOSTX_REX_TOKEN=$1
    shift
    local listener_pid='' rex_bin="${commands[rex]:-}" rc
    if [[ -n $rex_bin && -r $_ghostx_rex_title && -n ${REX_SERVER:-} &&
          -n ${REX_SESSION:-} && -n ${REX_BLOCK:-} ]]; then
      GHOSTX_REX_STATE_HELPER=$_ghostx_rex_state \
        "$rex_bin" --autostart=false -S "$REX_SERVER" do \
        -s "$REX_SESSION" -b "$REX_BLOCK" "$_ghostx_rex_title" \
        </dev/null >/dev/null 2>&1 &!
      listener_pid=$!
    fi
    command codex -c 'tui.terminal_title=["thread-id"]' "$@"
    rc=$?
    if [[ -n $listener_pid ]]; then
      kill "$listener_pid" 2>/dev/null || true
      wait "$listener_pid" 2>/dev/null || true
    fi
    "$_ghostx_rex_state" finish "$GHOSTX_REX_TOKEN" 2>/dev/null
    return $rc
  }
  function codex {
    local -a args=("$@")
    local mode=interactive id='' embedded=0 token
    # Track only invocations whose semantics can be reconstructed. Pass other
    # modes (including custom profiles/permissions and remote) through intact.
    if (( ${args[(I)--no-daemon]} )); then
      embedded=1
      args=("${(@)args:#--no-daemon}")
    fi
    case "${args[1]:-}" in
      agents) (( ${#args} == 1 )) && mode=agents || mode='' ;;
      resume)
        if (( ${#args} == 2 )) && [[ ${args[2]} =~ '^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$' ]]; then
          mode=resume
          id=${args[2]}
        elif (( ${#args} != 1 )); then
          mode=''
        fi ;;
      fork)
        # A fork receives a new Codex ID after it starts. Recover its agent
        # center on a Rex restart and let the title observer remember the
        # newly selected root once Codex has reported it.
        if (( ${#args} == 1 )) ||
           (( ${#args} == 2 && ${args[2]} =~ '^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$' )); then
          mode=agents
        else
          mode=''
        fi ;;
      '') (( ${#args} == 0 )) || mode='' ;;
      *) mode='' ;;
    esac
    if [[ -n $mode && -t 0 && -t 1 && -x $_ghostx_rex_state ]]; then
      token=$("$_ghostx_rex_state" start $$ "$mode" "$id" "$embedded" 2>/dev/null)
    fi
    if [[ -n $token ]]; then
      _ghostx_rex_run "$token" "$@"
    else
      command codex "$@"
    fi
  }

  _ghostx_rex_restore_precmd() {
    add-zsh-hook -d precmd _ghostx_rex_restore_precmd
    [[ -x $_ghostx_rex_state && -t 0 && -t 1 ]] || return 0
    (( $+commands[codex] )) || return 0
    local reply token runtime target
    reply=$("$_ghostx_rex_state" claim $$ 2>/dev/null)
    [[ -n $reply ]] || return 0
    IFS=$'\t' read -r token runtime target <<< "$reply"
    local -a args=(-c check_for_update_on_startup=false)
    [[ $runtime == embedded ]] && args+=(--no-daemon)
    if [[ $target == agents ]]; then
      args+=(agents)
    elif [[ $target =~ '^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$' ]]; then
      args+=(resume "$target")
    else
      return 0
    fi
    _ghostx_rex_run "$token" "${args[@]}"
  }
  autoload -Uz add-zsh-hook
  add-zsh-hook precmd _ghostx_rex_restore_precmd
fi
