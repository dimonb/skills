#!/usr/bin/env bash
# shipyard-agent.sh - child-agent abstraction for shipyard. Source only.
#
# The per-KIND knowledge no longer lives here. How a kind is started, how a skill is referenced
# in it, and which kind is running the parent are the shared adapter module's
# (shared/adapters/agent-adapters.sh, vendored beside this file as agent-adapters.sh and kept
# byte-identical by scripts/sync-driver.sh + the repo gate's check 11) — the same arrangement
# shipyard-backend.sh has with the shared driver. What stays here is shipyard's own policy:
# WHICH kinds it admits, the SHIPYARD_AGENT knob, the child's environment propagation and scrub
# list, the worktree it prepares for codex, and the sentence it bootstraps a child with.
# shellcheck source=agent-adapters.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/agent-adapters.sh"

# THE ADMISSION SET IS SHIPYARD'S OWN, and may be narrower than the module's: a child that cannot
# be supervised by this skill must not become launchable just because the shared module learned
# how to start it. Today it equals the module's set. agy was admitted with its per-kind paths
# either given an arm or degraded on purpose; SKILL.md ("Child agent") lists which and how.
#
# Widening it is a shipyard decision, and the admission-critical edits are three, all here: this
# list; the `case` in `shipyard_agent` that reads the SHIPYARD_AGENT knob; and
# `shipyard_agent_env_pass_default`. Neither `case` can be built from the list — they are shell
# syntax, not data — so they are kept in this one file. Both operator-facing refusals below ARE
# derived from the list, so the half a person reads cannot drift even when the cases do.
#
# THE THIRD ONE IS WHY THIS IS COUNTED. `shipyard_agent_env_pass_default` returns 1 for a kind it
# does not know, and `shipyard_env_preamble` then returns 1 having emitted NO exports and NO
# unsets. `shipyard-launch.sh` renders the preamble into a variable and refuses the launch on that
# status, before any launcher is written (t5-agent.sh pins the refusal). It used to be called
# inside the launcher's `{ … } | policy_mailbox_write` group with its status dropped, and the
# launch then SUCCEEDED with a child falling back to the profile-default config dir and inheriting
# the un-scrubbed per-session variables, the parent's IPC socket and token among them (#113).
#
# Other places branch on a kind without being admission, and this is NOT a closed list — treat it
# as where to start looking, not as a checklist to tick off:
#   * `shipyard_agent_needs_worktree` below decides which kinds get a pre-created worktree (every
#     kind but claude, which makes its own with `-w`); a kind missing from it execs into a
#     directory that does not exist.
#   * `ctx_probe` in `shipyard-ctx.sh` reads a child's context window per kind, and `ctx_agent`
#     there DEFAULTS an unrecognised kind to claude. So a new kind's ctx column is computed by
#     hunting for a claude transcript it will never have, and the column and its stall alarm go
#     quietly wrong for that slot.
#   * `shipyard_wait_state` passes the kind to `adp_wait_anchored`, `shipyard-compact.sh` refuses a
#     kind with no `/compact`, `shipyard-tell.sh` names a kind whose turn state cannot be read, and
#     `shipyard_agent_skill_check` names where a kind finds the `shipit` skill.
# Both fail the way the arm above used to: silently. That is the reason to go looking rather than
# to trust a count in a comment — including this one.
shipyard_agent_kinds() { printf '%s\n' claude codex agy; }
# `-F`: a LITERAL match. Without it the pattern is a basic regular expression, and this function
# is the one that keeps a kind shipyard cannot supervise out — `shipyard_agent_admits '.*'`
# returning true is the opposite of what the rest of this change is built on (a kind is matched
# against literals, never interpreted).
shipyard_agent_admits() {
  [ -n "${1:-}" ] && shipyard_agent_kinds | grep -qxF -- "$1"
}

shipyard_agent() {
  case "${SHIPYARD_AGENT:-auto}" in
    codex|claude|agy) printf '%s' "$SHIPYARD_AGENT" ;;
    auto)
      # The module answers "what is running me?"; shipyard then keeps only what it admits, so a
      # parent kind outside the set degrades to `none` (no child) rather than to a launch. The
      # module never answers agy, so an agy child is always an explicit SHIPYARD_AGENT=agy.
      local parent; parent=$(adp_parent_kind)
      if shipyard_agent_admits "$parent"; then printf '%s' "$parent"; else printf 'none'; fi
      ;;
    *) printf 'invalid' ;;
  esac
}

shipyard_agent_check() {
  local agent="${1:-$(shipyard_agent)}"
  if shipyard_agent_admits "$agent"; then
    command -v "$agent" >/dev/null 2>&1 || {
      echo "error: child agent '$agent' is not on PATH" >&2
      return 1
    }
    return 0
  fi
  case "$agent" in
    invalid)
      echo "error: SHIPYARD_AGENT must be $(shipyard_agent_kinds | paste -sd, - | sed 's/,/, /g') or auto (got: ${SHIPYARD_AGENT:-})" >&2
      return 1
      ;;
    *)
      echo "error: no child agent available for the session (need one of: $(shipyard_agent_kinds | paste -sd, - | sed 's/,/, /g'))" >&2
      return 1
      ;;
  esac
}

shipyard_skill_ref() {
  shipyard_agent_admits "$1" || return 1
  adp_skill_ref "$1" shipit
}

shipyard_self_ref() {
  shipyard_agent_admits "$1" || return 1
  adp_skill_ref "$1" shipyard
}

# shipyard_agent_needs_worktree <agent> — 0 when shipyard must create the child's worktree before
# launch. claude creates its own (`-w <name>` under .claude/worktrees/); codex (`-C`) and agy (a
# `cd` line) are pointed at a directory that must already exist.
shipyard_agent_needs_worktree() {
  case "${1:-}" in codex|agy) return 0 ;; *) return 1 ;; esac
}

# shipyard_agent_skill_check <agent> <root> — 0 when the child kind can find the `shipit` skill.
# Only agy is checked: its skill directories are fixed paths (listed by agy's own `/skills` on
# 1.2.13) and none of them is where a claude or codex plugin install puts `shipit`, so a repo without
# one launches a child that starts fine and then has no skill to run. The workspace path is read in
# the main checkout, which the child's worktree is cut from.
shipyard_agent_skill_check() {
  local agent="${1:-}" root="${2:-}" d
  [ "$agent" = agy ] || return 0
  for d in "$root/.agents/skills" "$HOME/.gemini/antigravity-cli/skills" "$HOME/.gemini/skills"; do
    [ -f "$d/shipit/SKILL.md" ] && return 0
  done
  echo "error: an agy child finds skills only in <workspace>/.agents/skills/, ~/.gemini/antigravity-cli/skills/" >&2
  echo "       or ~/.gemini/skills/, and none of them holds shipit/SKILL.md; refusing to launch" >&2
  return 1
}

shipyard_agent_prepare_worktree() {
  local agent="$1" root="$2" worktree="$3" physical
  shipyard_agent_needs_worktree "$agent" || return 0
  if [ -e "$worktree" ]; then
    physical=$(cd "$worktree" 2>/dev/null && pwd -P) || physical="$worktree"
    git -C "$root" worktree list --porcelain | grep -Fqx "worktree $physical" && return 0
    echo "error: child worktree path exists but is not a registered worktree: $worktree" >&2
    return 1
  fi
  git -C "$root" worktree add --detach "$worktree" HEAD >/dev/null || return 1
}

shipyard_agent_env_pass_default() {
  case "$1" in
    codex) printf 'CODEX_HOME' ;;
    claude) printf 'CLAUDE_HOME CLAUDE_CONFIG_DIR' ;;
    # agy 1.2.13 keeps its config under $HOME and reads no config-dir variable that its binary
    # names, so there is nothing to propagate. An arm that prints nothing, not a missing arm: a
    # missing one refuses the launch (#113), and this one still gets the scrub list.
    agy) printf '' ;;
    *) return 1 ;;
  esac
}

shipyard_agent_env_scrub_default() {
  # The ANTIGRAVITY_* four are what agy 1.2.13's tool shell exports per session (captured with
  # `env` inside one): a parent run from such a shell would otherwise hand its own conversation,
  # language-server address and token to the child.
  printf '%s' 'CLAUDECODE CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SESSION_ID CLAUDE_CODE_CHILD_SESSION CLAUDE_PID CLAUDE_CODE_MESSAGING_SOCKET CLAUDE_CODE_MESSAGING_TOKEN CLAUDE_EFFORT CODEX_SESSION_ID CODEX_THREAD_ID ANTIGRAVITY_CONVERSATION_ID ANTIGRAVITY_TRAJECTORY_ID ANTIGRAVITY_CSRF_TOKEN ANTIGRAVITY_LS_ADDRESS SHIPYARD_SLOT'
}

# The exec line for the child's launcher. shipyard sets the knobs; the module spells them.
#
# `full` approval, not `sandboxed`: a shipyard child `-C`s into its own worktree and drives a
# whole change end to end unattended. council takes `sandboxed` for the opposite reason. The two
# values are the one thing this unification must not flatten, so both are asserted in the suites.
#
# The child's reasoning effort is NOT shipyard's to choose. The launcher does not know what the
# change is; ship does, after its discovery step, and it sizes its own effort and its own review
# battery from that. So a child is launched with NO --effort flag — the runtime's default applies
# and ship decides for itself — unless SHIPYARD_EFFORT names a level, which is an operator's
# explicit override and nothing more. It used to default to `max`, which was this launcher
# deciding, for every change, that the child should think at maximum on every step. An unusable
# value is not corrected to a level shipyard picked: it means no flag, and says so on stderr.
# Prints the level, or nothing.
shipyard_child_effort() {
  case "${SHIPYARD_EFFORT:-}" in
    low|medium|high|xhigh|max) printf '%s' "$SHIPYARD_EFFORT" ;;
    '') ;;
    *)
      printf 'shipyard: SHIPYARD_EFFORT=%s is not low|medium|high|xhigh|max; passing no --effort\n' \
        "$SHIPYARD_EFFORT" >&2
      ;;
  esac
}

# What the launch line prints and launch-<slot>.json records about it: the level and that the
# operator set it, or that no flag was passed and the choice is ship's. It branches on the same
# adp_protocol_mode answer shipyard_agent_exec branches on, so it claims `<level> (SHIPYARD_EFFORT)`
# only for a kind whose arm actually carries the flag: a codex child gets no --effort from
# shipyard, and with the override set the line says so rather than recording a level the child was
# never given. The stderr note for an unusable value is emitted where the launcher is rendered
# (shipyard_agent_exec), so it is silenced here rather than printed twice.
shipyard_child_effort_summary() { # <agent>
  local agent="${1:-}" level
  level=$(shipyard_child_effort 2>/dev/null)
  if [ -z "$level" ]; then printf 'runtime default (ship decides)'; return 0; fi
  case "$(adp_protocol_mode "$agent" 2>/dev/null)" in
    system-prompt) printf '%s (SHIPYARD_EFFORT)' "$level" ;;
    *) printf 'runtime default (ship decides; SHIPYARD_EFFORT=%s is not passed to a %s child)' \
         "$level" "$agent" ;;
  esac
}

shipyard_agent_exec() {
  local agent="$1" name="$2" worktree="$3" proto="$4" prompt="$5" mode
  shipyard_agent_admits "$agent" || return 1
  mode=$(adp_protocol_mode "$agent") || return 1
  (
    # UNSET first, for the same reason council does: `adp_cmd` reads the environment, so an
    # exported ADP_* would otherwise reach the child. Measured: `ADP_DIRS=/x` hands a child that
    # already runs with approvals off an extra `--add-dir /x`. Everything this function chooses
    # is assigned below; nothing is inherited.
    unset ADP_DIRS ADP_PROTOCOL ADP_CWD ADP_NAME ADP_EFFORT
    ADP_APPROVAL=full
    ADP_PROMPT="$prompt"
    case "$mode" in
      # The protocol travels as a system prompt where the CLI has one; where it does not, the
      # path has to be named in the bootstrap sentence instead, which is shipyard's wording.
      system-prompt) ADP_PROTOCOL="$proto"; ADP_NAME="$name"; ADP_EFFORT=$(shipyard_child_effort) ;;
      reference)
        ADP_CWD="$worktree"
        ADP_PROMPT="Read and follow the supervisor protocol at $proto. Then invoke $prompt and stay inside that workflow until its stopping condition."
        ;;
      # inline (agy): the protocol's TEXT is fused into the goal by the module, and the worktree is
      # a `cd` the module renders from ADP_CWD — agy has no -C, and without the cd the child would
      # run in the parent's checkout. No effort flag: agy has one, but shipyard passes it to no
      # kind but claude (shipyard_child_effort_summary says so on the launch line).
      inline) ADP_PROTOCOL="$proto"; ADP_CWD="$worktree" ;;
      *) exit 1 ;;
    esac
    adp_cmd "$agent"
  )
}
