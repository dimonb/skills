#!/usr/bin/env bash
# shipyard-report.sh — one markdown status table for a set of ship children.
# Usage: shipyard-report.sh [--only-changed] [<slot> ...]
#        no slot args = every `ship-*` terminal in this repo's container
#
# Terminals come from the backend layer (agterm by default, tmux with SHIPYARD_BACKEND=tmux),
# so this script never touches agtermctl or tmux itself — see shipyard-backend.sh.
#
# --only-changed prints NOTHING while the meaningful state is the same as the last
# printed report, so a child parked in idle-wait for hours stops generating identical
# tables. Meaningful = slot, MR iid, terminal present, MR state, pipeline stage, open
# escalation count, the ctx BAND, the WAIT CLASS, the REAP class, and whether the agent is still
# in its terminal (`noagent=`, and `fna=` for a finished slot — see drv_occupant), and whether its
# screen could be read at all (`unread=`, #155 — past the stall threshold it is its own 🛑 block) (see the stall section
# below — entering or leaving a stated wait is news, and it is news exactly once, which is what
# makes suppressing the stall block for it cost the operator nothing).
# THE REAP CLASSES DO NOT RIDE THE SIGNATURE. A torn-down, held or refused slot bypasses this
# filter outright, like STALLED, so it is printed on every tick the condition lasts — see the
# bypass block near the end of the file for why a per-slot signature is the wrong owner of that
# decision. The class is still in the signature above, which is what makes the tick it CLEARS
# news as well.
# Deliberately NOT meaningful: the timestamp, the
# `last line` column (elapsed time / token counts change every tick), the raw ctx
# figure and a bound's percentage — only their bands — and ▶️/⏸, which flips
# constantly while ship works and re-waits. A terminal report (nothing in flight) is
# always printed, so the end of the run is never swallowed — and so is a tick that could
# NOT TELL whether anything is in flight (the 🛑 NO SIGNAL block below), and a tick whose
# backend disagrees with the fleet's pin, for the same reason: those are the two states
# where silence would be the quietest possible way to say the loudest thing. Exit codes
# are unchanged whether or not anything was printed.
#
# The ctx band has always been in the signature, but it could never move it while the
# column was blind: the old pane-scraping ctx_of returned "—" on current builds, so the
# band was permanently `ok`. Reading it from the transcript makes it a live signal, which
# is why it is named here now — a band crossing is exactly the tick worth breaking
# silence for.
#
# What the signature carries is `sig_band`, not `band`, and the difference is one case: where the
# band is `unknown` AND the display is a `<=` bound, the bound's own band is appended
# (`unknown-warn`, `unknown-crit`). Without that, an un-pinned child sits at plain `unknown` from
# the warn threshold to its ceiling and the signature never moves again — silence exactly where
# the old 🛑 crossing used to print. The bound's PERCENTAGE stays out, deliberately: it would tick
# on every point of growth, which is the noise this contract exists to keep out.
#
# Design notes:
#  * running-vs-idle comes from a snapshot DIFF (two captures $SHIPYARD_MOTION_INTERVAL apart,
#    3s by default). That answers "is this
#    child MOVING", which is what this column is for, and it is a different question from "is a
#    turn in flight" — a turn marker holds steady across a long tool call, and motion says nothing
#    about whether a turn was ever started. `adp_turn_state` in shared/adapters answers the second
#    question and `shipyard-tell.sh` relies on it; the two are complementary, not rivals. (This
#    note used to say the footer was useless because it "always looks busy". That was about
#    spinner glyphs, it was wrong as written, and a maintainer reading it would have concluded the
#    module this file now imports its marker from could not work.);
#  * the whole report is buffered and printed in ONE block so Monitor batches it
#    into a single notification;
#  * a slot's MR iid is read out of ship's own state (`.pipeline-state/*.json` inside the
#    worktree), and when that file says nothing — a child that never wrote one — out of the
#    FORGE, by the slot worktree's branch. Only when neither can answer is there none, and the
#    slot counts as in-flight;
#  * open escalations are appended, so a question raised between fast-monitor
#    ticks still shows up here;
#  * a slot whose PR/MR has read `merged` on $SHIPYARD_AUTODOWN_TICKS consecutive ticks, whose
#    ship stage is terminal and whose terminal is gone (the backend corroborates it), is torn
#    down by calling `shipyard-down.sh` — unchanged, with no flags and never `--force`, so every
#    gate that protects a worktree is the one that runs. A live terminal is never torn down here.
#    An open escalation HOLDS it: a child that stopped to ask is still owed the answer, and
#    removing its worktree makes the answer undeliverable. See the block where SHIPYARD_AUTODOWN
#    is read for every lock and why `closed` is not a trigger. It is the one thing here that REMOVES A SLOT rather than
#    observing it; the script's other side effects are its own mailbox bookkeeping
#    (report-sig / -stall / -tick / -merged / -episodes), the agterm sidebar glyphs it repaints, the pending
#    notices its escalation tail closes, and the Codex parent continuity watcher it re-arms. What it removed, refused or held each get their
#    own block, and all three bypass --only-changed;
#  * a motionless slot is asked WHY before the stall clock is consulted (shipyard_wait_state in
#    shipyard-lib.sh). A child that CANNOT move (a stated capacity wait) and one nobody ASKED to
#    move (finished, or blocked on a human) get their own row and their own block, and are exempt
#    from the clock; only a slot with no known reason is STUCK, and that still raises the loud
#    block. The clock itself is restarted across a gap in supervision, because time this script
#    did not watch is not motionlessness it can report;
#  * exit 0 = nothing in flight (all MRs merged/closed) → stop the loop;
#    exit 1 = work is still open, OR this run could not tell. Those two share an exit code on
#    purpose: the loop's only decision is whether to keep watching, and the answer to "I do not
#    know" is the same as the answer to "yes" — keep watching. Only a CORROBORATED empty answer
#    exits 0 (see the shipyard_signal_class calls below); an unreachable backend, or one that
#    disagrees with the fleet's own container pin, raises 🛑 NO SIGNAL and keeps the monitor alive.
#
# Env:
#   SHIPYARD_BACKEND    agterm (default) | tmux | auto
#   SHIPYARD_WORKSPACE  agterm workspace name (default: the pinned one, see shipyard-backend.sh)
#   SHIPYARD_SESSION    tmux session name    (default: <repo>)
#   SHIPYARD_STALL_SECS motionless seconds before the stall block fires (default: 1800)
#   SHIPYARD_AUTODOWN   1 (default) tears a finished slot down through shipyard-down.sh once
#                       its PR/MR has read `merged` on enough consecutive ticks, ship's stage
#                       is terminal and its terminal is gone (corroborated); 0 leaves teardown entirely
#                       manual. See the block where this is read for every lock
#   SHIPYARD_AUTODOWN_TICKS
#                       consecutive `merged` ticks required (default and minimum: 2)
#   SHIPYARD_CTX_WINDOW context window in tokens, overriding the inference in ctx_window
#   SHIPYARD_FORGE_TIMEOUT
#                       seconds one gh/glab call may take before it is killed (default: 20)
#   CLAUDE_CONFIG_DIR / CLAUDE_HOME
#                       where a child's transcript is looked up (default: $HOME/.claude);
#                       propagated to children by shipyard_env_preamble when set here
#   GITLAB_HOST         glab host (default: derived from the origin remote)
set -o pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=shipyard-lib.sh
. "$DIR/shipyard-lib.sh"
# shellcheck source=shipyard-continuity.sh
. "$DIR/shipyard-continuity.sh"
# The ctx column's logic lives in its own file so that it can be SOURCED — this one cannot be,
# because shipyard_backend_check below exits a process that tries. See shipyard-ctx.sh and its
# tests/ directory.
# shellcheck source=shipyard-ctx.sh
. "$DIR/shipyard-ctx.sh"

ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
shipyard_backend_check || exit 1
CONTAINER=$(shipyard_container)
KIND=$(shipyard_container_kind)
if [ -z "${GITLAB_HOST:-}" ]; then
  GITLAB_HOST=$(git -C "$ROOT" remote get-url origin 2>/dev/null \
    | sed -E 's#(git@|https?://)([^:/]+).*#\2#')
fi
export GITLAB_HOST

ONLY_CHANGED=0
declare -a SLOTS=()
for a in "$@"; do
  case "$a" in
    --only-changed) ONLY_CHANGED=1 ;;
    # Exit 1, never 0: a refused argument must not read as the monitor's stop signal.
    *)              shipyard_slot_check "$a" || exit 1; SLOTS+=("$a") ;;
  esac
done

# --- may an EMPTY answer be read as "all shipped"? ---------------------------------------
# EXIT 0 IS THE MONITOR'S STOP SIGNAL, so it is the loudest claim this script makes: the loop in
# Step 2 breaks on it and supervision ends for good. Everything below exists because that claim
# used to be reachable from an ABSENCE — the script asked which terminals exist, got no usable
# answer, and reported the one shape that ends the watch.
#
# Measured: two children were mid-review with open PRs when the agterm control socket failed a
# single probe. `auto` re-resolved to tmux for that one tick, a tmux session named after the repo
# holds no ship windows, and the tick printed "no live ship terminals ... all changes shipped —
# exiting monitor". Both children were alive; re-running seconds later produced the normal table.
# The report was not wrong about what it saw. It was wrong about what seeing nothing MEANS.
#
# So emptiness must be CORROBORATED before it may end the watch, and corroboration is two facts:
#   * the container answered at all (`shipyard_slots` rc — see its contract note), and
#   * we asked the backend this fleet was actually launched on (the container pin's own name).
# Neither is a new kind of knowledge. `shipyard-down.sh` already refuses to drop the container pin
# unless enumeration PROVED the fleet empty (`shipyard_continuity_cleanup_last_slot` returns 2 for
# "could not prove"), so the report is the second consumer to ask, not the first.
#
# It is not the last, either: the launcher's admission count and dedup ask it too, and refuse the
# launch on an unanswered or misdirected enumeration (see the contract note at `shipyard_slots`).
#
# It is also the same distinction the stall classifier draws one level down. `shipyard_wait_state`
# asks why a SLOT yields no signal and refuses to call "not moving" death; this asks why the FLEET
# yields no signal and refuses to call "not found" completion. One principle, two scopes — and
# deliberately not one function, because the evidence is different in kind: that one reads a
# child's screen, this one reads whether the parent's own transport answered.
ENUM_RC=0
SLOTS_OUT=""
SLOTS_OUT=$(shipyard_slots 2>/dev/null) || ENUM_RC=$?
# Any backend other than this run's that the driver's `container-<backend>` pins record (both pins
# present included, #132). Empty when only this backend is pinned, when nothing was ever launched
# here, or when this run pins nothing — i.e. silent unless it is news.
PINNED_ELSEWHERE=$(shipyard_backend_pinned_elsewhere) || PINNED_ELSEWHERE=""

if [ ${#SLOTS[@]} -eq 0 ]; then
  # Read the list captured above rather than enumerating a second time: two calls could disagree,
  # and the status this run refuses to exit 0 on must belong to the very list it printed.
  while IFS= read -r slot; do
    [ -n "$slot" ] && SLOTS+=("$slot")
  done <<EOF
$SLOTS_OUT
EOF
  # ...AND every finished worktree whose terminal is gone (#355). A finished child now closes its
  # own terminal (shipyard-finish.sh), so a discovery run that listed terminals alone would drop
  # exactly the slot the teardown is waiting for: it vanished from the table, and if it was the
  # last one the run printed "no live ship terminals" and exited 0 with its worktree still on
  # disk — finished work kept by nobody, the failure #355 was filed for. Only a worktree whose
  # ship stage is terminal (`done` or `ready-to-merge`) is added, so a crashed child's worktree
  # is not swept into a supervision run that did not ask about it; such a slot is listed by
  # `shipyard-down.sh --list` and reaped by a run that names it, as before. An added slot is
  # still asked of the backend like any other: it reaches the gone-slot arm only once the backend
  # corroborates that no terminal carries its name.
  for d in "$ROOT/.claude/worktrees/ship-"*; do
    [ -d "$d" ] || continue
    slot=${d##*/ship-}
    shipyard_slot_check "$slot" 2>/dev/null || continue
    case " ${SLOTS[*]-} " in *" $slot "*) continue ;; esac
    case "$(shipyard_stage_of "$d")" in done|ready-to-merge) SLOTS+=("$slot") ;; esac
  done
fi

TAB=$(printf '\t')

# ep_fp <text> — a fingerprint to compare, never printed. Read by the stall clock's `slot_sig` (a
# screen change must move it, or the clock carries `since` across real motion and can raise a false
# 🛑 STALLED) and by the episode table's `fp` (a held or refused block whose text moved prints in full
# again). Each tool is tried only where it answers with a hash, and POSIX `cksum` closes the chain:
# with `md5` and `md5sum` both missing, the old `md5 || md5sum | cut` pipeline exited as `cut` did —
# 0, with an empty hash — so every text fingerprinted to "" and every reader went blind to change.
# Spaces become `-`: `slot_sig` is split on `|` and the episode row on tabs, so a space would be
# harmless, but a hash is one token here.
ep_fp() {
  local h=""
  if command -v md5 >/dev/null 2>&1; then h=$(printf '%s' "$1" | md5 -q 2>/dev/null) || h=""; fi
  if [ -z "$h" ] && command -v md5sum >/dev/null 2>&1; then
    h=$(printf '%s' "$1" | md5sum 2>/dev/null) || h=""
    h=${h%% *}
  fi
  [ -n "$h" ] || h=$(printf '%s' "$1" | cksum 2>/dev/null) || h=""
  printf '%s' "${h// /-}"
}
# "May an absence be believed?" is `shipyard_signal_class` in shipyard-backend.sh — same facts
# (did enumeration answer; does the pin name another backend; does it still list the slot), one
# implementation. Which classes it returns, and to which call shape, is listed at that function;
# `no_signal_block` has an arm per class and a default for one it does not know.
# This file used to carry its own `fleet_signal` saying exactly that; #137 added the shared one and
# named this deletion as owed to this branch, because two answers to one question is the defect the
# shared engine exists to remove.
#
# ALWAYS pass the CAPTURED rc. The function probes for itself when called with no argument, and
# that is the wrong thing here: this script must classify the status of the list it PRINTED, not of
# a second enumeration taken later that could disagree with it. The parameter exists for this.

# The loud refusal, printed wherever an empty answer would otherwise have ended the watch. Modelled
# on the STALLED block deliberately: an operator who has learned that a 🛑 heading means "read this
# one" should not have to learn a second convention for the same severity.
no_signal_block() {  # <class> <why>
  echo "### 🛑 NO SIGNAL — this report cannot tell whether anything is still running"
  echo
  echo "- $2."
  echo "- Finding no ship terminals is therefore not the same as finding that there are none, so"
  echo "  this tick claims nothing about whether the fleet is drained and the monitor keeps running."
  case "$1" in
    unreachable)
      echo "- If the backend is simply down, start it and the next tick reports normally; nothing was lost."
      echo "  agterm: check that the app is running and answering \`agtermctl version\`."
      echo "  tmux:   check \`tmux ls\`."
      # Two causes reach this class and the second one answers `version` perfectly well, so an
      # operator told only to check the socket would find it healthy and have nothing to act on.
      echo "  agterm: if the socket IS answering, the tree it returned did not have the shape this"
      echo "  report requires — inspect \`agtermctl tree --json\`. Every workspace must be well-formed,"
      echo "  and every session in this fleet's own workspace; other workspaces' sessions are not checked." ;;
    container)
      shipyard_container_remedy | sed '1s/^  /- /' ;;
    elsewhere)
      # Both pinned (#132): "pin the other backend" is wrong advice there — that one refuses too.
      if shipyard_both_pinned; then
        shipyard_elsewhere_remedy | sed '1s/^  /- /'
        return 0
      fi
      echo "- \`SHIPYARD_BACKEND=auto\` decides per PROCESS, so one failed socket probe sends a single tick"
      echo "  to the other backend, where this repo's container is empty for entirely correct reasons."
      echo "  Pin it for the run — \`SHIPYARD_BACKEND=$PINNED_ELSEWHERE\` in the monitor's environment —"
      echo "  and the choice stops moving under you."
      echo "- If that fleet really is finished, the pin is stale. \`shipyard-down.sh\` clears only the pin"
      echo "  of the backend IT resolved, so pin \`SHIPYARD_BACKEND=$PINNED_ELSEWHERE\` first and then tear"
      echo "  the slots down; a down run resolved on the other backend leaves this one in place."
      echo "- If \`$PINNED_ELSEWHERE\` cannot answer at all (uninstalled, its app gone for good), nothing can prove"
      echo "  its fleet empty: \`bash $DIR/shipyard-down.sh --unpin $PINNED_ELSEWHERE\` removes the pin only after two failed prechecks."
      echo "  It is an operator verb: a supervising agent asks the human before running it." ;;
    listed)
      # No backend remedy: the enumeration answered, so the socket is not what failed.
      echo "- A transient lookup failure is the likeliest cause, and the next tick usually goes through."
      echo "  If it keeps happening, open that terminal by hand before concluding anything — the backend"
      echo "  says the slot is there. Do NOT tear it down or relaunch it on this report." ;;
    *)
      # A class this block does not know must still get advice, never a heading with no remedy.
      echo "- This report does not recognise the class \`$1\`, so it names no specific remedy. Treat the"
      echo "  fleet as possibly still running: check the backend by hand before tearing anything down." ;;
  esac
}

# Where the last printed report's signature lives (shared .git, never committed).
SIGFILE=""
STALLFILE=""
TICKFILE=""
MERGEDFILE=""
EPISODEFILE=""
MAILBOX_DIR="(mailbox unresolved)"   # named once in the HELD block; the records are basenames
STALL_SECS="${SHIPYARD_STALL_SECS:-1800}"   # 30 min of no movement, idle, nothing asked of you

# How long the motion diff waits between its two captures. THREE SECONDS IS THE PRODUCTION
# ANSWER and is not being changed: it is long enough that a child between two tool calls still
# reads as moving, and short enough that a report of a whole fleet is not itself the pause.
#
# It is a knob because the shipyard suite pays it ~46 times over in one file (t17 runs this
# script once per tick against a FAKE backend whose capture is a fixed file, so the wait
# measures nothing there and cost 118 of the suite's ~825 seconds). A test sets it to
# hundredths; production never does. The separation is the point — making the DEFAULT fast to
# make tests fast would trade a real signal for a cheap number, which is the failure this knob
# exists to avoid rather than to enable.
MOTION_INTERVAL=$(knob_interval "${SHIPYARD_MOTION_INTERVAL:-}" 3) \
  || echo "warning: SHIPYARD_MOTION_INTERVAL is not a usable positive number — using 3" >&2
# How long one forge CLI call may take before forge_bounded kills it (#143). Read here, once per
# run, for the same reason as the ctx check below: every caller runs inside a per-slot $( ), where
# a warning would repeat once per slot. Whole seconds; zero is refused, since it would kill every
# call before it could answer.
FORGE_TIMEOUT=$(knob_uint "${SHIPYARD_FORGE_TIMEOUT:-}" 20) && [ "$FORGE_TIMEOUT" != 0 ] \
  || { FORGE_TIMEOUT=20
       echo "warning: SHIPYARD_FORGE_TIMEOUT is not a usable positive whole number — using 20" >&2; }
# ENSURE, not just resolve: if the directory is missing the stall table cannot be
# written, `since` resets to now on every run, and the watchdog silently never
# fires. A watchdog that fails closed is worse than none — it looks armed.
if mb=$(shipyard_mailbox_ensure 2>/dev/null); then
  SIGFILE="$mb/report-sig"; STALLFILE="$mb/report-stall"; TICKFILE="$mb/report-tick"
  MERGEDFILE="$mb/report-merged"; EPISODEFILE="$mb/report-episodes"
  MAILBOX_DIR="$mb"
fi

# --- a merged slot tears itself down (#181) -------------------------------------------------
# A slot whose PR/MR is merged and whose child has finished is done work, and it used to sit
# there — terminal and worktree both — until somebody remembered `shipyard-down.sh`. This
# calls that script, unchanged, with no flags and NEVER `--force`. That is a binding
# condition and not a style preference: every gate that stands between a teardown and a live
# child's worktree lives in there, so an automatic path that reimplemented any of them would
# be a second, looser teardown that nobody audits.
#
# THE LOCKS. The first two say the work is finished; 2b says nobody is owed an answer; the
# third says nobody is using the terminal; the fourth is the gate that actually protects
# content. They are numbered for reference, not counted — an earlier version of this comment
# said "four locks" in three places and the count went stale the moment 2b was added.
#
#   1. `merged` ON THE FORGE. Not `closed`: a closed PR's content is not in the base branch,
#      so the content gate refuses by construction and this path would only ever print
#      refusals. Left out on purpose — a teardown after a close is a person's call, and the
#      gate's `unmerged` wording is written for a person to read.
#
#   2. SHIP'S STAGE IS TERMINAL (`done` or `ready-to-merge`). MERGED IS NOT "CHILD DONE", and
#      this is the condition that says so: slot_iid reads the LAST state file, so a child
#      that lands one PR and keeps working is invisible behind its own merged number until it
#      writes a new one. The slot graph already encodes the same rule from the other side —
#      `concluded` stays non-terminal while a terminal is live. The cost, stated rather than
#      discovered: a child that writes no state file at all has no stage, so it is never torn
#      down automatically. That is the conservative direction, and the manual path is
#      unchanged for it.
#
#   3. THERE IS NO TERMINAL, and `shipyard_absence_report` CORROBORATES that: the backend
#      answered and does not list the slot. It is the same question shipyard-down.sh asks before
#      it removes anything, so a blip refuses in both places rather than in one. A LIVE TERMINAL
#      IS NEVER TORN DOWN AUTOMATICALLY, whatever its screen shows: that stays the manual path.
#      This arm used to pass on `drv_signal` reading `idle`, meaning a composer glyph on the last
#      non-empty line. No client renders that: on every committed pane capture the last line is
#      the footer, so the arm never passed for a real child, and the only case that exercised it
#      fed a screen no client draws (#156). A real idle read exists, `adp_turn_state`, but
#      adopting it would switch on a teardown path that has never run against a live child, and
#      it reads `idle` for any render it does not recognise. That is its own change, made with
#      the owner's go-ahead, not a side effect of fixing a read.
#
#   4. THE CONTENT GATE, inside shipyard-down.sh. It refuses unless the worktree is clean AND
#      its content is proven to be in the base branch. A genuinely merged slot passes by
#      construction — but it is what stands between a MIS-RESOLVED PR NUMBER and a removed
#      worktree, and that is a live path rather than a theoretical one: slot_iid reads a
#      hand-authored `.pr_number`, and on GitLab a slot-number heuristic that returns an ISSUE
#      number for a `#N`-launched slot (its own comment says so). Either can make mr_state
#      report the state of the WRONG object. (The `MR-<slug>.json` basename arm is NOT a third:
#      `sed` passes a non-matching name through, and slot_iid's numeric exit guard then rejects
#      it — that arm yields no number rather than a wrong one.) When it does, this slot's own branch is not in the base branch and the
#      gate answers `unmerged`.
#
# AND CONSECUTIVE OBSERVATIONS ON TOP OF ALL FOUR. $MERGEDFILE carries a per-slot count of how
# many ticks in a row this slot has read `merged` with the SAME iid; the teardown needs
# $AUTODOWN_TICKS of them. Any tick that reads anything else — including the `?` and
# `no MR yet` that #142 measured a flickering forge producing over a child that had not moved
# — drops the entry, so the count is consecutive and not merely cumulative. That is why the
# file is rewritten UNCONDITIONALLY below, unlike the stall table beside it, which is
# preserved when empty.
#
# NOTHING BECOMES LESS VISIBLE THAN IT IS TODAY. Every slot that got this far and was refused
# is named in the ✋ AWAITING REMOVAL block with the exact command to run, so a worktree that
# the automatic path declined is louder than a worktree nobody looked at.
AUTODOWN="${SHIPYARD_AUTODOWN:-1}"
AUTODOWN_TICKS=$(knob_uint "${SHIPYARD_AUTODOWN_TICKS:-}" 2) \
  || echo "warning: SHIPYARD_AUTODOWN_TICKS is not a usable whole number — using 2" >&2
# knob_uint admits 0, and for a WINDOW that is a legitimate setting. Here it is not: a
# threshold of zero or one makes the trigger a single observation of the forge, which is the
# one shape this mechanism exists to rule out. An operator who typed it gets told, rather
# than silently coerced, because the value they set is not the one that will be used.
if [ "$AUTODOWN_TICKS" -lt 2 ] 2>/dev/null; then
  [ -n "${SHIPYARD_AUTODOWN_TICKS:-}" ] && \
    echo "warning: SHIPYARD_AUTODOWN_TICKS=$SHIPYARD_AUTODOWN_TICKS would tear a slot down on a single forge read — using 2" >&2
  AUTODOWN_TICKS=2
fi
MERGED_ROWS=()   # this tick's consecutive-merged counts, rewritten whole (see above)
REAPED=()        # slots this tick tore down
REAP_REFUSED=()  # slots that got as far as the teardown and were refused, with the reason
REAP_HELD=()     # slots held back by an open escalation — finished, but somebody is owed an answer
REAP_LIVE=()     # slots finished by every lock but the terminal, which is still up (#355)

# autodown_consider <slot> <iid> <state> <stage> <addr> <pending> — the locks above, in cost
# order, then the teardown. Echoes nothing; it reports through globals — MERGED_ROWS, REAPED,
# REAP_REFUSED, REAP_HELD and REAP_LIVE — which is also why it is never called inside a `$( )`: every one of
# them would be appended to in a subshell and lost, and the consecutive count would never advance
# past one. (Named rather than counted: this sentence read "three globals" for exactly as long as
# it took the next round to add a fourth.)
#
# Returns 0 ONLY when the slot was actually torn down, so the caller can stop rendering it as
# a live row. Every other outcome — not eligible, not enough ticks, held, refused — returns 1.
#
# <addr> empty means the slot has no terminal on the backend this run resolved, which is NOT
# the same fact as the child being gone; that difference is exactly what lock 3's
# `shipyard_absence_report` arm is for.
autodown_consider() {
  local slot="$1" iid="$2" state="$3" stage="$4" addr="$5" pending="$6"
  local prev_m prev_iid prev_n seen=1 out down_rc=0
  [ "$AUTODOWN" = 1 ] || return 1
  [ -n "$MERGEDFILE" ] || return 1
  # A slot containing `/` reaches the locks and the removal target DIFFERENTLY: the mailbox glob
  # `$mb/$slot-*.json` is a flat-directory match and misses it, while `slot_stage`, `slot_iid`, the
  # worktree test below and `shipyard-down.sh`'s own `wt_of` all collapse the path and resolve the
  # VICTIM slot's real worktree. Measured on tmux, which accepts `ship-7/` as a window name and
  # lists it verbatim: slot `7/` was not held, and the teardown it would have run targets slot `7`.
  # Every slot reaching here has already passed `shipyard_slot_check` — `shipyard_slots` leaves an
  # invalid name out and the argument parse above refuses one — and the check is asked again here
  # because this is the path that removes a worktree without a person in the loop.
  shipyard_slot_check "$slot" 2>/dev/null || return 1
  # Lock 2 first, because it is a file read and lock 1's value costs a forge call on the
  # no-terminal path. Both are already in hand for a live slot, so the order costs nothing
  # there and saves a query per tick for every gone slot whose child never finished.
  case "$stage" in done|ready-to-merge) ;; *) return 1 ;; esac
  [ "$state" = merged ] || return 1
  [ -n "$iid" ] || return 1

  if [ -f "$MERGEDFILE" ]; then
    # FIELD-EXACT AND STRING-EXACT. `grep -F "$slot<TAB>"` matched this slot's name anywhere in
    # the row — rows are `slot<TAB>iid<TAB>seen`, so the tab follows the IID as well, and slot
    # `7` read slot `50`'s row whenever slot 50's PR number ended in `917`. The victim then
    # re-reads a foreign iid every tick, never accumulates past one, and is silently never torn
    # down. It self-heals once the colliding row leaves the file — except when that slot's own
    # teardown keeps being refused, which is the one case where nothing says so.
    #
    # The value travels through the ENVIRONMENT and both sides are forced to strings, because
    # `awk -v` is neither. `-v` processes escape sequences in the value, so a slot named `\062`
    # read slot `2`'s row; and a bare `$1==s` is a NUMERIC comparison when both sides look like
    # numbers, so `7` matched a row keyed `07`. Both measured. ENVIRON does no escape processing,
    # and `""` on each side forces the string compare the sentence above claims.
    prev_m=$(SLOT="$slot" awk -F'\t' '$1""==ENVIRON["SLOT"]""{print;exit}' "$MERGEDFILE" 2>/dev/null)
    prev_iid=$(printf '%s' "$prev_m" | cut -f2)
    prev_n=$(printf '%s' "$prev_m" | cut -f3)
    # The iid must MATCH, not merely exist. A slot number is reused across fleets and the
    # mailbox outlives a fleet, so a stale count under the same slot must not combine with one
    # fresh observation to tear a new child down on its first tick. The row this guards against
    # is one a SUCCESSFUL reap leaves behind — the append below happens before the teardown —
    # and it survives only across a gap in which no report ran for that slot at a merged and
    # terminal-staged read, because any later tick that reaches the write rewrites the file.
    case "${prev_n:-}" in
      ''|*[!0-9]*) ;;
      *) [ "$prev_iid" = "$iid" ] && seen=$(( prev_n + 1 )) ;;
    esac
  fi
  MERGED_ROWS+=("$slot	$iid	$seen")
  [ "$seen" -ge "$AUTODOWN_TICKS" ] || return 1

  # Lock 3. A live terminal refuses outright; an absent one must be corroborated absent. The
  # diagnostic is captured rather than printed: this whole report is buffered into one block, and
  # `shipyard_absence_report`'s rc-0 wording is written for a caller that did not expect the
  # absence.
  #
  # REFUSED, BUT NAMED (#355). A child closes its own terminal once ship records `done`
  # (shipyard-finish.sh), and that absence is what this path then acts on. A finished slot whose
  # terminal is STILL up — a child launched before that protocol, a close the driver refused over
  # companions, a no-merge repo's child parked at `ready-to-merge` — used to be refused here in
  # silence and sat until somebody noticed. Now it goes into the 🏁 FINISHED block with the exact
  # command, which SKILL.md makes the parent's to run. Nothing here acts on it: closing a live
  # terminal stays the decision of an agent that can look at it.
  #
  # An unsettled record does NOT keep the slot out of the block; it changes the entry to name the
  # hold and withhold the command. Leaving it out was the first version, and the count it keyed
  # on is the fail-closed one: it also counts a record of a kind the escalation block never shows,
  # so one child-written file removed the slot from both blocks with nothing on screen saying so
  # (AGENTS.md: untrusted evidence may annotate a signal, never suppress one). Now the only effect
  # such a file has is visible in the entry itself.
  if [ -n "$addr" ]; then
    REAP_LIVE+=("$slot|$stage|$seen|${pending:-0}")
    return 1
  fi
  shipyard_absence_report "$slot" >/dev/null 2>&1 || return 1

  # AN OPEN ESCALATION IS A HOLD, and it is passed in rather than read out of the caller's own
  # variables, which merely happen to be in scope at both call sites.
  #
  # Every other place in this file that asks whether a slot is idle — the wait classifier, the
  # stall clock, the sidebar badge and the in-flight test — treats a pending escalation as
  # "blocked on a human, do not conclude" — the stall clock exempts such a slot BECAUSE ITS
  # IDLENESS IS EXPECTED, and the in-flight test refuses to call the fleet drained over it. This
  # was very nearly the only one to get it wrong. Lock 3 used to read that same expected idleness
  # through `drv_signal` as "nobody is at the terminal", so a child that stopped to ask a question,
  # and was then merged by the operator, was destroyed BECAUSE it was waiting for them. Lock 3 now
  # passes only a slot whose terminal is gone, and the hold still matters there: the question is
  # still owed an answer, and the worktree is what a relaunch would resume in to take it.
  #
  # Measured, on a rig driving this script: the same tick printed `🧹 TORN DOWN — terminal and
  # worktree removed` and, four lines below it, `Reply: shipyard-answer.sh <id> "<answer>"` for
  # the question it had just orphaned. And the reply does not fail loudly — `shipyard-answer.sh`
  # only falls back to `shipyard-tell.sh` for a notice, so for a pending QUESTION it exits 0 and
  # claims "the child session will pick it up within ~5s" about a session that no longer exists.
  #
  # The state is stable, not a race: `shipyard-ask.sh` leaves `status: pending` when it TIMES
  # OUT, the launcher tells the child in as many words to carry on past a `PENDING:` reply, and
  # nothing but an operator answering ever clears the record — shipit's own plugin has no
  # reference to the mailbox at all, so its stage can reach `ready-to-merge` with a question
  # still open. (A parseable `notice` does not count: it owes nobody an answer — see
  # slot_unsettled.)
  #
  # PLACED LAST, after the count and after lock 3, and the position is load-bearing twice over.
  # It used to sit before the count, which meant a held slot appended no row and the
  # unconditional rewrite dropped its consecutive observations — so answering a question cost two
  # further ticks while the block promised the next one, and the block also fired for slots that
  # were not going to be torn down this tick at all, including a child that was visibly mid-turn.
  # Both measured. Here, HELD means every other condition is already satisfied and the answer is
  # the only thing outstanding, which is exactly what the block tells the operator.
  if [ "${pending:-0}" != 0 ]; then
    # Both counts, so the block can tell the operator which case they are in: `$pending` is the
    # fail-closed one and `$shown` is what the escalation block below will actually display. The
    # two ask different questions — any record not provably closed, versus a readable escalation
    # KIND whose status is `pending` — so they diverge for an unreadable record and would diverge
    # for an off-allow-list kind too, if anything wrote one under this stem today.
    REAP_HELD+=("$slot|$pending|$(slot_pending "$slot")")
    return 1
  fi

  # Lock 4, and the act. NO FLAGS, and never --force: shipyard-down.sh's gates are the gates.
  #
  # THE EXIT STATUS IS NOT THE ANSWER TO "WAS THIS SLOT TORN DOWN", so the worktree is asked
  # instead. shipyard-down.sh folds a FLEET-level result into its per-slot status: its tail
  # runs the last-slot continuity cleanup on every invocation and sets rc 1 when that cleanup
  # cannot verify the fleet is drained, or cannot stop a parent watcher — AFTER this slot's
  # terminal and worktree are already gone. That is not a blip-only path: the watcher case
  # needs no blip at all and arrives precisely on the LAST slot, which is the one this function
  # reaches. Reading the status alone printed `NOTHING was removed` one line under a quoted
  # `removed worktree …`, kept the slot in flight, and rendered its closed terminal as a live
  # row. The status is deliberately NOT changed in shipyard-down.sh: t7-continuity.sh pins that
  # exit-1-with-lifecycle-state-preserved as a contract.
  out=$(bash "$DIR/shipyard-down.sh" "$slot" 2>&1) || down_rc=$?
  if [ "$down_rc" = 0 ] || [ ! -d "$ROOT/.claude/worktrees/ship-$slot" ]; then
    # `!$iid` derived here rather than read out of the caller's $mr_label: this function is
    # reached from two places in the loop and a variable that happens to be in scope at both
    # is not a parameter.
    REAPED+=("$slot|!$iid|$seen|$down_rc")
    return 0
  fi
  REAP_REFUSED+=("$slot|$out")
  return 1
}

STALLED=()   # "<slot>|<mins>|<ctx>|<firing>|<raised-mins-ago>|<nudge>" — every stalled slot, whatever its shape
STALL_PLAIN=()       # STALLED entries rendered under 🛑 STALLED (first firing in full, later ones as one line)
STALL_UNANSWERED=()  # STALLED entries rendered under 🛑 STALL UNANSWERED
STALL_ROWS=()

# --- a stall is an EPISODE, and only its first firing is news (#182) -------------------
# The block used to be emitted as if every firing were the first: twelve lines of remedy, verbatim,
# every tick, with the one changing fact — the minute count — buried in the first line. Measured on
# this repo's own supervisor: an hour of fleet idle after the alarm had already fired, answered
# "progressing, waiting" several times in a row. It was not a missed alarm; it was an alarm read,
# recognised and discounted, because the fourth copy said nothing the first had not.
#
# So an episode — one slot motionless without a break, a supervision gap, or a stated wait (any of
# which ends it) — is counted in extra fields of $STALLFILE: `fired_epoch`, `fired_at` (the same
# instant as shipyard_now prints it, for comparing against directive records), `firings`, and
# `last_fired` (the epoch of the latest firing). The record rides with the stall clock's `since`,
# plus ONE exception, the carry in the slot loop, which exists because a nudge types into the very
# screen whose hash is the signature: whenever `since` is not carried (the screen part of the
# signature moved, or a stored `since` was refused) while the stage and escalation part did
# not move, within one stall threshold of the last firing, and once a directive has been recorded
# since the episode's first firing. That is
# a condition on timing, not proof that the directive CAUSED the change — a child that moves by
# itself inside that window after a nudge keeps its episode too, and its line still truthfully
# names the nudge. The block takes one of three shapes per slot:
#   * FIRST firing: the full remedy, unchanged.
#   * later firings: ONE line leading with the delta — still motionless, now N min, raised M min
#     ago, and whether anything was sent since.
#   * the UNANSWERED escalation: from firing $STALL_ESCALATE_AT, when no directive has been recorded
#     for the slot since the episode's first firing, the slot moves under its own louder heading,
#     and the full remedy is printed ONCE more at that transition — a supervisor that compacted in
#     between may no longer hold the first copy. Later firings stay one line under that heading.
# Neither number is a knob, deliberately. ONE full firing because a second identical copy is exactly
# the repetition being removed. THREE for the escalation because the first firing is the alarm and
# the second is the reminder that it is still true; a third with nothing sent is the measured
# failure itself — the alarm read and discounted — so that is where it must become a different event
# rather than a louder copy. Tuning either upward buys back the incident; tune neither.
#
# WHAT DECIDES WHETHER THE BLOCK APPEARS IS UNCHANGED: `STALLED` non-empty, which bypasses
# --only-changed exactly as before. Everything added here decides only how a line READS. That
# matters because both new inputs are peer-writable — AGENTS.md, "untrusted evidence may annotate
# an operator-facing signal, never suppress one":
#   * $STALLFILE lives in the mailbox every child writes into. Its new fields can move a slot
#     between full and one-line, and hold back or bring forward the UNANSWERED heading. Every number
#     read from it passes stall_num first, because one value bash arithmetic rejects (a leading
#     zero is octal: `08` is an error) aborts the whole slot loop and so drops EVERY slot from the
#     block — that route, which the `since` field had before #182 as well, is what stall_num closes.
#     NOT closed, and predating #182: a child that rewrites its own `since` to a recent epoch resets
#     its own clock and so stays under the threshold, which removes it from the block outright.
#   * directive records (`directive-<slot>-<n>.json`, written by shipyard-tell.sh) live in the same
#     mailbox. A forged one can withhold the UNANSWERED heading, and can keep an episode's count
#     across a screen change (the carry). What this achieves there is SELF-REVELATION, not
#     prevention: the one-line form prints the directive's time and delivery verdict as "nudged at
#     <time> (<delivery>)", so a forged record shows up as a nudge the operator knows they never
#     sent — and a record dated in the future is ignored rather than printed as a plausible time.
#     The slot's line appears on every tick either way.
STALL_ESCALATE_AT=3

# stall_remedy <slot> — the full remedy, printed at a stall's FIRST firing and once more at its
# UNANSWERED transition, never on the firings between (see above).
stall_remedy() {
  # The order is load-bearing and is the whole of Step 5's diagnosis rule, restated at the point of
  # alarm: the cheapest and most reliable evidence first, hand-driving never.
  echo "  1. GIT FIRST: \`git -C $ROOT/.claude/worktrees/ship-$1 log --oneline -5\` and \`git status\`."
  echo "     Git says what the child PRODUCED; the pane says only what it INTENDED, and the commonest"
  echo "     stall silhouette is a child that left its own next instruction unsubmitted in the input box."
  echo "  2. THEN NUDGE IT: \`bash $DIR/shipyard-tell.sh $1 \"<what to do next>\"\`. It types, submits, polls"
  echo "     the child's turn state and reports delivered/queued, or unconfirmed and exit 6. Do not hand-drive."
  echo "  2b. IF IT CAME BACK unconfirmed: peek, and submit what is already in the box — the nudge prints"
  echo "     both commands. Compaction's FIRST act is Escape, which CLEARS the box, so compacting here"
  echo "     throws the directive away. The text survives in the mailbox .txt, the delivery does not."
  echo "  3. ONLY THEN COMPACT: \`bash $DIR/shipyard-compact.sh $1\` (compacts AND resumes) — and only if"
  echo "     ctx is ⚠️/🛑, or the unconfirmed nudge turns out to be a child REFUSING input. An unconfirmed"
  echo "     on a child that was running all window is the healthy case and is NOT a compaction trigger."
  echo "     A ❓ ctx is NOT a compaction trigger and NOT a clearance: it means the figure has no window"
  echo "     this report can defend asserting it against, so resolve that first (see the block below)"
  echo "     and act on the band it turns into. NOTE: on a claude fleet whose model carries no window"
  echo "     marker, and that is un-pinned, ⚠️/🛑 may never appear at all — a child whose window IS the"
  echo "     smallest size this report knows can never settle it, so every reading above the warn"
  echo "     threshold stays a ❓ bound. There, a bound whose raw count is approaching that smallest size"
  echo "     is what stands in for the glyph; pin SHIPYARD_CTX_WINDOW so this condition can fire"
  echo "     properly. A marked model declares its window and never reaches this state."
}

# stall_num <value> — <value> if it is a number bash arithmetic reads as the decimal it looks like,
# else nothing. A leading zero is refused (it is octal to `$(( ))`, and `08` is an error there), and
# so is anything longer than twelve digits (an epoch is ten; a longer one could wrap).
stall_num() {
  case "$1" in 0) printf '0' ;; ''|0*|*[!0-9]*|?????????????*) ;; *) printf '%s' "$1" ;; esac
}

# stall_iso <value> — succeeds when <value> has shipyard_now's shape, `YYYY-MM-DDTHH:MM:SSZ`.
stall_iso() {
  case "$1" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) return 0 ;; esac
  return 1
}

# last_directive_since <slot> <iso> — "<created_at>\t<delivery>" of the newest directive recorded for
# <slot> at or after <iso> and not after now, or nothing. Both timestamps are shipyard_now's UTC
# `YYYY-MM-DDTHH:MM:SSZ`, which orders lexically, so no date arithmetic (and no GNU-vs-BSD `date`) is
# needed. A `--submit-only` tell records nothing and so is not seen here: it reads as "nothing
# sent", the louder side. An <iso> without that shape matches nothing, for the same reason.
last_directive_since() {
  local f c d n s now best="" bestd=""
  [ -d "$MAILBOX_DIR" ] || return 0
  stall_iso "$2" || return 0
  now=$(shipyard_now)
  for f in "$MAILBOX_DIR/directive-$1-"*.json; do
    [ -f "$f" ] || continue
    # The glob alone also matches `directive-<slot>-2-1.json`, which is slot `<slot>-2`'s record —
    # the launcher's own name for a second slot from the same idea. What follows the prefix must be
    # the record's number and nothing else, and the record must name this slot.
    n=${f##*/directive-$1-}; n=${n%.json}
    case "$n" in ''|*[!0-9]*) continue ;; esac
    s=$(jq -r '.slot // empty' "$f" 2>/dev/null) || continue
    [ "$s" = "$1" ] || continue
    c=$(jq -r '.created_at // empty' "$f" 2>/dev/null) || continue
    d=$(jq -r '.delivery // "unknown"' "$f" 2>/dev/null) || d=unknown
    # The record is peer-writable and both values are printed into the block, so each is held to
    # the shape its writer produces: anything else is not a directive this report can date.
    stall_iso "$c" || continue
    case "$d" in ''|*[!a-z_-]*) d=unknown ;; esac
    [[ "$c" < "$2" ]] && continue
    [[ "$c" > "$now" ]] && continue
    if [ -z "$best" ] || [[ "$c" > "$best" ]]; then best="$c"; bestd="$d"; fi
  done
  [ -n "$best" ] && printf '%s\t%s\n' "$best" "$bestd"
  return 0
}
WAITING=()    # motionless for a stated, self-healing reason — nothing to do
ATTENTION=()  # motionless for a known reason that needs a person, but never compaction
NOAGENT=()    # "<slot>|<ctx>" — a live terminal whose agent is gone (drv_occupant `none`, twice)
UNREADABLE=() # "<slot>|<mins>|<target>" — no readable capture, past the stall threshold (#155)
UNSCALED=()   # "<slot>|<display>" — a ctx figure with no window to assert it against; the
              # display distinguishes the two causes, which take different remedies (Step 5)

# --- the supervision gap ---------------------------------------------------------------
# THE STALL CLOCK ONLY MEASURES WHAT THIS SCRIPT WATCHED. `since` is carried across runs in
# $STALLFILE, so the figure it yields is wall-clock time between two INVOCATIONS — not observed
# motionlessness. While the monitor ticks every ~10 min those are the same thing. They stop being
# the same thing the moment nobody is watching, and then the clock reports a number it cannot
# justify: an operator stopped a fleet for four days with both children deliberately left intact
# and idle, and the next run printed "motionless for 5420 min ... A child does not idle this long
# on its own" — ninety hours of which the script observed two instants.
#
# So: if this run is further from the previous one than the stall threshold itself, one tick could
# take a slot from zero to alarmed with no observation in between, which is exactly the untrustworthy
# case. Restart every clock and say so. Derived from $STALL_SECS rather than given a knob of its
# own, so it scales with whatever the threshold is set to and there is no second thing to tune.
#
# This is also the honest answer to an operator-initiated PAUSE, and it needs nothing from the pane:
# the parent's own absence is a parent-side fact, recorded here as it happens rather than re-derived
# afterwards from a child's screen.
#
# A RESIDUAL, NOT CLOSED: $TICKFILE lives in the mailbox every child can write, so writing an old
# epoch into it forges a gap. A gap restarts every stall clock and ends every episode, so a child
# that forges one before every tick keeps every slot's 🛑 STALLED and 🛑 UNREADABLE, its own
# included, from ever firing, and every episode-tracked block (💀 NO AGENT, held, refused) from ever
# reaching its later-tick entry. That cannot be prevented from here: every file this script could
# keep instead is equally writable by a child on the same account. So it is made SELF-REVEALING
# instead: a gap tick bypasses --only-changed (the silence test below requires `GAP = 0`) and prints
# the resumed-after notice, which names a rewritten tick file among the causes it lists — a list of
# examples, not a closed set. A forged gap before every tick therefore prints the full table and
# that notice on every tick. The honest ways to do the same, named here, all leave the tick unstamped
# within the stall threshold: a monitor period longer than the threshold, a run that itself takes
# longer than it (the stamp is this run's start, $RUN_EPOCH), or a stamp that fails on every run,
# whether the write to $TICKFILE fails (it is silent) or the report dies before reaching it. There
# every honest tick looks the same, and a forgery hides behind that fault. A FUTURE epoch
# is refused (`RUN_EPOCH -gt prev_tick`), and an unparseable one claims no gap, so neither can be
# used to fake one.
RUN_EPOCH=$(date +%s)
GAP=0
if [ -n "$TICKFILE" ] && [ -f "$TICKFILE" ]; then
  prev_tick=$(cat "$TICKFILE" 2>/dev/null)
  case "${prev_tick:-}" in
    # A leading zero is refused too: it is octal to `$(( ))` below, where `08` is an error.
    ''|0*|*[!0-9]*) ;;   # unreadable or not an epoch: claim no gap rather than a wrong one
    *) if [ "$RUN_EPOCH" -gt "$prev_tick" ] && [ $(( RUN_EPOCH - prev_tick )) -gt "$STALL_SECS" ]; then
         GAP=$(( RUN_EPOCH - prev_tick ))
       fi ;;
  esac
fi
# The tick is stamped AFTER the loop, beside the stall table it must stay consistent with — see the
# write below. Stamping it here instead looks safer and is not: the clocks are rebased inside the
# loop and written after it, so a run interrupted part-way would CONSUME the gap without restarting
# anything, and the next run would print "motionless for 5420 min" with no gap notice — exactly the
# unjustified figure this mechanism exists to remove, now silent. The cost of stamping late is that
# a report which always dies mid-loop re-announces the gap every tick; that is noisy, honest, and
# true (nothing IS being watched), which is the right way round.

# Which forge origin points at, and the bounded CLI call: both live in shipyard-lib.sh since the
# teardown gate became their second consumer (#356). `forge` keeps its old name and its old
# subject, this repository's `origin`, so no call site below changed.
forge() { shipyard_forge "$(git -C "$ROOT" remote get-url origin 2>/dev/null)"; }

# How many PR/MR candidates slot_iid_forge asks for per branch. More than one because the branch
# name alone does not identify the child (see there); ten covers any plausible reuse of one name.
FORGE_CANDIDATES=10

# Ask the FORGE which PR/MR has this slot's branch as its head. The fallback that needs no
# cooperation from the child, and the reason it exists: every source above is ship's own state
# file, and a child that writes one late — or not at all — leaves this column blank for exactly
# the part of the run where supervision matters. Measured (#124): a slot reading `no MR yet` over
# a PR that had been open for over an hour with two completed review rounds, and a second that
# wrote the file only once its PR already existed. The forge always knows; the child need not.
#
# It also unblocks the SLOT GRAPH, which is not obvious from here. shipyard-slot-graph.sh's first
# node completes on `_syg_pr_known`, so with no iid a slot can never leave `launched` — and its
# comment reasons that the divergence is unreachable "because ship records the PR number when it
# opens the PR", which is exactly the assumption #124 falsified. With the column blind, the
# `completed` glyph could never fire for any state-file-less child either.
#
# COST: at most one forge call per slot per tick, bounded by $FORGE_TIMEOUT, and only for a slot no
# state file could answer for and whose row can use the answer — a live one, or a gone one whose
# stage makes its teardown due (the loop below says which; #143).
# ORDER: last. Every cheaper source wins first — including GitLab's slot-is-the-iid rule, which is
# a heuristic rather than an exact answer (see slot_iid). This is a fallback, never a substitute.
slot_iid_forge() {
  local slot="$1" wt physical br base head v st oid closed list launched first="" hint=""
  wt="$ROOT/.claude/worktrees/ship-$slot"
  [ -d "$wt" ] || return 0
  # A DIRECTORY IS NOT A WORKTREE, and the difference is a wrong answer rather than a blank. Git
  # discovery walks UP, so `rev-parse` inside a stray `.claude/worktrees/ship-*` — an interrupted
  # `worktree add`, a `remove` that failed on a dirty tree, or a bare `.pipeline-state/` — succeeds
  # and returns the SUPERVISOR's own branch. The supervisor is on a feature branch (AGENTS.md
  # forbids working on main), so the base-branch guard below cannot mask it and the slot would
  # render the supervisor's own PR, then take its `merged` as the child concluding. shipyard-down-
  # gate.sh records this same walk-up as measured; this is its registration check, the one
  # shipyard_agent_prepare_worktree already uses.
  physical=$(cd "$wt" 2>/dev/null && pwd -P) || return 0
  git -C "$ROOT" worktree list --porcelain | grep -Fqx "worktree $physical" || return 0
  br=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null)
  # No branch, a detached HEAD (a child that has not branched yet), or the base branch itself:
  # there is no question to ask, and asking one about the base branch invites a wrong answer.
  case "$br" in ''|HEAD) return 0 ;; esac
  # THE BASE BRANCH COMES FROM THE SKILL'S RESOLVER (shipyard_default_ref, shipyard-lib.sh), asked
  # about THIS worktree. rc 1 means it cannot say which branch is the base, and that is "cannot
  # ask", never "nothing to exclude": an unguarded query is exactly the wrong answer the guard
  # exists for (#143). The ref is `<remote>/<branch>`, and a remote's own name may hold a slash, so
  # the branch is matched as a SUFFIX of it. That can match too much (a slot on `main` when the
  # base is `release/main`) and never too little, so its error is a blank column rather than a
  # question about the base branch.
  base=$(shipyard_default_ref "$wt") || return 0
  case "$base" in "$br"|*/"$br") return 0 ;; esac
  head=$(git -C "$wt" rev-parse --verify --quiet HEAD 2>/dev/null) || return 0
  # BOTH arms ask the same question, and the two CLIs spell it differently in ways that are easy to
  # get backwards. Verified against the installed clients rather than reasoned about:
  #   * state — `gh` defaults to OPEN and takes `--state all`; `glab` also defaults to opened, and
  #     `-A/--all` is its opt-in (`glab mr list --help`, 1.90). Merged must be included or a merged
  #     change whose terminal is still up loses its number at the exact moment the graph needs
  #     `merged` to conclude — #124's own symptom, reintroduced.
  #   * count — FORGE_CANDIDATES, not one, because the branch NAME binds the answer to nothing
  #     about this child (below) and the choice among the candidates is made here.
  #   * cwd — both run inside the same subshell `cd "$ROOT"` as mr_state(), so each resolves the
  #     project from the remote rather than from wherever the monitor was started.
  #   * stderr — the redirect wraps the whole pipeline, jq included, so a non-JSON banner cannot
  #     put `parse error:` outside the single buffered block this report promises.
  #   * time — the CLI is bounded by forge_bounded: one that hangs (network, or an unauthenticated
  #     client stalled on a prompt) would otherwise withhold the whole tick's report, which on an
  #     `--only-changed` monitor reads exactly like a quiet tick.
  #
  # Each candidate comes back as one `<number> <STATE> <head sha> <closed epoch>` line, and a FORK's
  # is dropped in the query: `--head` filters on the ref name alone (`gh pr list --help`:
  # "<owner>:<branch>" syntax is not supported), so in a public repo a fork's `feat/alpha` is a
  # candidate on equal footing with the child's own. glab reports the same fact as a source project
  # that is not the target project. The closed epoch is when a merged or closed candidate stopped
  # being open, and 0 for an open one or a time neither jq can parse (see the loop below for what 0
  # means). GitHub stamps `closedAt` on a merge too; GitLab stamps `merged_at` on a merge and
  # `closed_at` on a close only, with milliseconds that `fromdateiso8601` refuses, so they are cut.
  # The GitLab field names were read off a real `glab mr list -F json` (1.90), not reasoned about.
  if [ "$(forge)" = github ]; then
    list=$( (cd "$ROOT" 2>/dev/null && unset GITHUB_TOKEN \
      && forge_bounded gh pr list --head "$br" --state all --limit "$FORGE_CANDIDATES" \
           --json number,state,headRefOid,isCrossRepository,closedAt \
           --jq '.[] | select(.isCrossRepository | not)
                     | "\(.number) \(.state) \(.headRefOid) \((.closedAt // "") | sub("\\.[0-9]+"; "") | try fromdateiso8601 catch 0 | floor)"') 2>/dev/null)
  else
    list=$( (cd "$ROOT" 2>/dev/null \
      && OAUTH_TOKEN= forge_bounded glab mr list --source-branch "$br" --all -P "$FORGE_CANDIDATES" -F json \
      | jq -r '.[] | select(.source_project_id == .target_project_id)
                   | "\(.iid) \(.state | ascii_upcase) \(.sha) \((.merged_at // .closed_at // "") | sub("\\.[0-9]+"; "") | try fromdateiso8601 catch 0 | floor)"') 2>/dev/null)
  fi
  launched=$(slot_launch_epoch "$slot")
  # THE NAME IS NOT THE CHILD, so a candidate must be tied to this worktree's own history. Before
  # #138 an iid could only come from ship's state file; nothing re-established that after it. Two
  # rules, and the stricter one is for the candidate that could paint a live child finished:
  #   * OPEN — its head must be this worktree's HEAD or an ancestor of it (a child may carry
  #     commits it has not pushed yet). An open candidate that matches wins outright.
  #   * MERGED or CLOSED — its head must BE this worktree's HEAD. A slot relaunched on a reused
  #     branch name that was recreated never had it, and one on the kept branch moves past it with
  #     its first commit; an ancestry test alone would still admit the kept branch after that
  #     commit, and the old PR's `merged` would render over a live child. A child whose change
  #     merged leaves HEAD where it pushed it, so its own PR still matches and keeps its number for
  #     the slot graph.
  #   * ...and it must not have stopped being open BEFORE THIS SLOT WAS LAUNCHED (#317). A slot
  #     relaunched on its kept branch has HEAD equal to the old PR's head until its first commit,
  #     so no git evidence tells the two apart; the launch time does. It comes from the launch
  #     record (slot_launch_epoch), and either time unknown — no record, or a stamp neither side
  #     can parse — skips this test rather than failing it, because a blank there would take the
  #     `merged` a finished child's teardown needs. A relaunch AFTER the child's own PR merged is
  #     indistinguishable from that and reads as the annotation below (slot_launch_epoch says so).
  # A HEAD sha this repository does not hold fails the ancestry test like any other outsider.
  #
  # A CANDIDATE THAT FAILS IS NOT DISCARDED: the first one comes back as `~<number>`, an
  # ANNOTATION the caller shows as `!<number>?` and never feeds to mr_state, the slot graph or a
  # teardown (#317). That is the case of a head moved ON THE FORGE — an "update branch" merge, a
  # maintainer's push, a server-side rebase — and never pulled: the child's own PR fails every rule
  # above, and before the annotation its column went blank where the forge knew the number. It is
  # the reused-name and the relaunched cases too, which is why it is only ever an annotation: the
  # operator sees what the forge names for this branch, marked unverified, and nothing decides on it.
  # The state file, when the child writes one, answers first and is untouched by any of this.
  while read -r v st oid closed; do
    case "$v" in ''|*[!0-9]*) continue ;; esac
    case "$oid" in ''|-*) continue ;; esac
    case "$closed" in ''|*[!0-9]*) closed=0 ;; esac
    case "$st" in
      OPEN|OPENED)
        if [ "$oid" = "$head" ] || git -C "$wt" merge-base --is-ancestor "$oid" "$head" 2>/dev/null; then
          printf '%s' "$v"; return 0
        fi ;;
      *) if [ -z "$first" ] && [ "$oid" = "$head" ] \
            && { [ "$closed" = 0 ] || [ "$launched" = 0 ] || [ "$closed" -ge "$launched" ]; }; then
           first="$v"; continue
         fi ;;
    esac
    [ -z "$hint" ] && hint="$v"
  done <<EOV
$list
EOV
  if [ -n "$first" ]; then printf '%s' "$first"
  elif [ -n "$hint" ]; then printf '~%s' "$hint"; fi
}

# slot_launch_epoch <slot> — when shipyard-launch.sh last launched this slot, as epoch seconds from
# its launch record's `started_at`, or 0 when that cannot be said (no record, not a regular
# readable file, or a stamp jq cannot parse). 0 means "unknown", never "the epoch".
#
# The record lives in the mailbox, which EVERY child can write, and nothing ties launch-<slot>.json
# to the slot it names: any child can move, forge or delete any slot's launch time, its own or a
# peer's. What that buys is bounded the same way for either: an earlier time, or no record, gives
# the reading this report had before #317, and a later one turns that slot's own merged PR into an
# annotation — a slot that then stays in flight and keeps no `merged` for its teardown lock, which
# is the loud direction. It cannot make a PR that fails the head rule pass, so the worst it buys a
# relaunched slot is the old `merged` that #317 removed. A legitimate relaunch after the slot's own
# PR merged, a Step 5 recovery included, moves the time later in the same way; a child that wrote
# its PR number into its state file is untouched by either, because that file answers first.
slot_launch_epoch() {
  local mb f e
  mb=$(shipyard_mailbox 2>/dev/null) || { printf 0; return; }
  f="$mb/launch-$1.json"
  shipyard_record_readable "$f" || { printf 0; return; }
  e=$(jq -r '(.started_at // "") | try fromdateiso8601 catch 0 | floor' "$f" 2>/dev/null)
  case "$e" in ''|*[!0-9]*) e=0 ;; esac
  printf '%s' "$e"
}

# The MR/PR number for a slot, or empty when the change has not opened one yet.
#
# A NUMERIC SLOT IS NOT AUTOMATICALLY THE MR NUMBER. On GitHub `/shipyard` is normally started
# from an ISSUE, so the slot is an issue number and the PR does not exist yet and will get a
# DIFFERENT number. Returning the slot there labelled a live issue as a PR, and then the state
# lookup for that non-existent PR came back "?" — which mr_state()/inflight took for "finished",
# so the monitor declared the run over about a minute after it started.
#
# The GitLab arm below is a HEURISTIC, not the exception that proves the rule, and `#N` breaks it:
# shipyard-launch.sh maps both `!42` and `#42` to slot 42, and its own comment says `#N` is the
# issue form on GitLab too — so a `#N`-launched GitLab slot returns an ISSUE number here, exactly
# the GitHub defect above. It is left as it stands because narrowing it to the `!N` spelling is a
# behaviour change t15's GitLab pass would have to pin first (it pins only that a numeric slot is
# its own iid); filed rather than guessed at. Do not read the arm as exact.
#
# ONLY A NUMBER IS AN ANSWER, and that test lives HERE, at the single exit, rather than in the arm
# that happens to have prompted it. Every arm can yield junk: `.pr_number` is hand-authored JSON
# (§2.8 of shipit now has a child write it at DISCOVERY, before any PR exists, so `"TBD"`/`"pending"`
# is a plausible value where the field used to be written by a run that already held the integer);
# `sed` passes non-matching input through, so an `MR-<slug>.json` basename returns the slug; and a
# CLI that is unauthenticated or pointed at the wrong forge can put prose on stdout. Any of those
# renders as `!<junk>`, makes mr_state() answer `?` forever, and — being non-empty — satisfies
# `_syg_pr_known`, advancing the graph for a slot that has no PR. Guarding one arm of four is the
# enumerable shape that comes back; guarding the exit also lets a junk state-file value fall
# THROUGH to the forge, which is the arm most likely to hold the real number.
#
# `slot_iid <slot> local` stops before the forge arm. The loop below asks that first, for every
# slot, and asks the forge only where a row can use the answer: a live slot, and a gone slot whose
# stage says its teardown may be due (#143). A slot already known to be dead costs no round trip.
slot_iid() {
  local slot="$1" mode="${2:-}" sd f v=""
  sd="$ROOT/.claude/worktrees/ship-$slot/.pipeline-state"
  f=$(ls -1 "$sd"/*.json 2>/dev/null | tail -1)
  [ -n "$f" ] && v=$(jq -r '.pr_number // .pr // .iid // .mr_iid // empty' "$f" 2>/dev/null)
  case "$v" in ''|*[!0-9]*) v="" ;; *) printf '%s' "$v"; return ;; esac
  f=$(ls -1 "$sd"/MR-*.json 2>/dev/null | tail -1)
  [ -n "$f" ] && v=$(basename "$f" | sed -E 's/^MR-([0-9]+)\.json$/\1/')
  case "$v" in ''|*[!0-9]*) v="" ;; *) printf '%s' "$v"; return ;; esac
  # Only GitLab may fall back to the slot itself.
  if [[ "$slot" =~ ^[0-9]+$ ]] && [ "$(forge)" = gitlab ]; then printf '%s' "$slot"; return; fi
  [ "$mode" = local ] && return 0
  # The forge arm alone may also answer `~<number>`: an unverified candidate, an annotation and
  # never an iid (slot_iid_forge says why). iid_label is what splits the two for a caller.
  v=$(slot_iid_forge "$slot")
  case "${v#\~}" in ''|*[!0-9]*) return 0 ;; esac
  printf '%s' "$v"
}

# iid_label <slot_iid answer> — sets the globals IID and LABEL from one answer: a number is an iid
# labelled `!N`; an unverified `~N` is NO iid, labelled `!N?`, so nothing that decides — mr_state,
# the slot graph, a teardown lock — ever reads it; empty is neither. Globals rather than stdout
# because both callers need both values from one answer.
iid_label() {
  case "$1" in
    '~'*) IID=""; LABEL="!${1#\~}?" ;;
    '')   IID=""; LABEL="—" ;;
    *)    IID="$1"; LABEL="!$1" ;;
  esac
}

# opened | merged | closed | ? — normalised across both forges.
mr_state() {
  local iid="$1" st
  if [ "$(forge)" = github ]; then
    # In a SUBSHELL cd, so gh resolves the repo from the remote itself. Deriving
    # owner/name with sed here needed a non-greedy quantifier BSD sed does not have,
    # and it failed loudly on every call while still appearing to work.
    # GH_CONFIG_DIR is passed through only when the caller set it; with no default, gh uses
    # its own. A hardcoded default here pointed gh at a config dir that exists on exactly one
    # machine, so everywhere else gh ran unauthenticated, every state came back `?`, `?`
    # counts as in-flight below, and the monitor loop could never terminate.
    st=$( (cd "$ROOT" 2>/dev/null && unset GITHUB_TOKEN \
      && forge_bounded gh pr view "$iid" --json state --jq '.state') 2>/dev/null)
    case "$st" in
      OPEN) printf 'opened' ;; MERGED) printf 'merged' ;; CLOSED) printf 'closed' ;;
      *) printf '?' ;;
    esac
    return
  fi
  st=$(OAUTH_TOKEN= forge_bounded glab mr view "$iid" -F json 2>/dev/null | jq -r '.state // "?"')
  [ -z "$st" ] && st="?"
  printf '%s' "$st"
}

# Pipeline stage out of ship's state file — shipyard_stage_of in shipyard-lib.sh, which
# shipyard-finish.sh asks too (#355).
slot_stage() { shipyard_stage_of "$ROOT/.claude/worktrees/ship-$1"; }

# Pending escalations for a slot (count).
slot_pending() {
  local slot="$1" mb n=0 f
  mb=$(shipyard_mailbox 2>/dev/null) || { printf 0; return; }
  [ -d "$mb" ] || { printf 0; return; }
  shopt -s nullglob
  for f in "$mb/$slot-"*.json; do
    # Only a regular file reaches jq: a FIFO matching the glob blocked it and hung the whole tick
    # (#253). Skipping it is what this column already does with a record it cannot read; the
    # teardown hold (slot_unsettled) counts it instead. The window between this check and jq's
    # open is the read residual #246 deferred.
    # Not only a regular file: a READABLE one, so a record slot_unreadable counts beside this is
    # never counted here as well. jq prints a valid prefix before failing on trailing garbage, and
    # that prefix alone used to read as a pending question (#197).
    shipyard_record_readable "$f" || continue
    # Same allow-list as shipyard-escalations.sh: only a real escalation kind counts, so a
    # `directive` (parent->child) or any future record type can never inflate this.
    [ "$(jq -r 'if (.kind|IN("question","decision","notice")) then (.status // "pending") else "" end' \
         "$f" 2>/dev/null)" = pending ] && n=$((n+1))
  done
  printf '%s' "$n"
}

# slot_unreadable <slot> — how many of this slot's mailbox records cannot be read at all (#197).
#
# The esc column's other half. `slot_pending` counts only what it can parse, and it is right not to
# count an unreadable record as a pending question — nothing can be said about its kind — but before
# this the column then read `—` for a slot whose question was corrupted, which is the child waiting
# on an invisible question the issue is about. So the column shows this count beside the other, as
# its own mark, and the escalation block appended under the table names each such file.
# `shipyard_record_readable` is the classification, so a FIFO is counted without being opened (#253).
slot_unreadable() {
  local slot="$1" mb n=0 f
  mb=$(shipyard_mailbox 2>/dev/null) || { printf 0; return; }
  [ -d "$mb" ] || { printf 0; return; }
  shopt -s nullglob
  for f in "$mb/$slot-"*.json; do
    shipyard_record_readable "$f" || n=$((n+1))
  done
  printf '%s' "$n"
}

# slot_unsettled <slot> — how many mailbox records for this slot are NOT provably closed.
#
# THIS IS A DIFFERENT QUESTION FROM slot_pending, and the difference is the whole point.
# `slot_pending` answers "how many open escalations should the esc column show", so it counts only
# a record it can READ, whose kind is on the escalation allow-list, and whose status is `pending`.
# Every one of those conditions is a way for a record to go uncounted — right for a column, wrong
# for a gate standing in front of `git worktree remove -f -f`.
#
# MEASURED: that filter run on a truncated or non-JSON record prints an empty string, so
# `slot_pending` reads 0. `shipyard-ask.sh` is what writes the record, so a child killed mid-write,
# or any corruption, leaves a question that is open in fact, invisible in the column, and unable to
# hold the teardown. AGENTS.md: untrusted evidence may annotate an operator-facing signal and never
# suppress one. The hold is such a signal, so this fails CLOSED — anything unreadable counts.
#
# WHAT IS PREVENTED here, and what is only NAMED. The rule asks for both, and for the two not to be
# blurred. PREVENTED: an unreadable record, an unknown kind, a missing status, and a mailbox
# directory that exists but cannot be read (see the `-r`/`-x` test — an earlier version of this
# list claimed that case and did not have it). NOT PREVENTED, deliberately or otherwise:
#   * FALSE evidence, as opposed to unreadable evidence. The mailbox is the child's own write
#     channel and nothing binds a record to the slot that wrote it, so a child writing
#     `status: done` on its own still-open record — or on a peer's — releases the hold with no
#     operator-visible trace. `shipyard-ask.sh` writes `done` on its normal path, so this is one
#     line of the child's own tool away. The hold fails closed on evidence it cannot READ, and
#     trusts evidence it can.
#   * a record keyed on a name this report never globs. The filename is `$(shipyard_slot)-N.json`
#     evaluated in the CHILD's cwd, and `SHIPYARD_SLOT` is scrubbed from the launch environment,
#     so a child that asks from outside its worktree writes `<repo-basename>-N.json`, which no
#     slot's glob matches. No hostility required.
#   * `answered` counts as settled, so a reply the operator has given but the child has not yet
#     consumed does not hold the teardown. Widening the lock to a state the operator has already
#     acted on is a separate change, not this one.
#   * a child that writes no record at all is indistinguishable from one with nothing to ask —
#     there is no evidence to fail closed on.
#   * the record cannot be ANSWERED: `shipyard-answer.sh` fails on the same bytes. The escalation
#     view and the esc column now name it as unreadable (#197), so it is visible for a child
#     mid-work too, but the remedy is still a human repairing or removing the file.
#   * the other locks also rest on child-written evidence (the pipeline stage, the PR number, the
#     screen). Those AUTHORISE a teardown rather than suppress a signal, which is the other half of
#     the rule; the content gate inside shipyard-down.sh is what stands behind them.
# That is the set of routes this function was checked against. Nothing here, and nothing in the
# gate, enforces that the set is complete.
# slot_unsettled_files <slot> — the paths slot_unsettled counted, one per line.
#
# Separate from the count rather than folded into it: the count is read in a condition and the
# paths are read in a render block, and a function that returns both through one string would be
# parsed by both callers. It re-walks the glob, which costs one extra pass over a handful of
# files and only for a slot that is actually held.
# BOTH VALUES IT PRINTS ARE WRITTEN BY THE CHILD, and this block is operator-facing text, so
# neither goes out raw. A filename may contain any byte but `/` and NUL, and `.status` is a JSON
# string, so both can carry newlines and control bytes. Measured before this was added: a crafted
# filename injected a whole forged `### 🧹 TORN DOWN` line while the header still said the slot
# was HELD, and a raw `ESC[2J ESC[H` plus CR erased the real block and the table above it. The
# review that found it also rendered a forged `AWAITING REMOVAL` whose "exact command" carried
# `--force` — which `shipyard-down.sh` accepts in any argv position and which overrides every
# gate. That is child-written evidence deciding whether the operator sees a signal, i.e. the rule
# this whole change is built on, in the function added to satisfy it.
#
# `%q` rather than a `tr` filter: it is bash 3.2 built-in, it renders a newline or ESC as
# `$'\n'` / `$'\033'` on ONE line, and what it prints stays paste-able. The basename is used
# because the directory is constant and is printed once in the block's own sentence.
slot_unsettled_files() {
  local slot="$1" mb f st
  mb=$(shipyard_mailbox 2>/dev/null) || return 0
  [ -d "$mb" ] || return 0
  { [ -r "$mb" ] && [ -x "$mb" ]; } || { printf '%q (unreadable mailbox directory)\n' "$mb"; return 0; }
  shopt -s nullglob
  for f in "$mb/$slot-"*.json; do
    # Not a regular file (a FIFO would block jq, #253): listed rather than skipped, matching the
    # count in slot_unsettled, which holds the teardown on it.
    [ -f "$f" ] || { printf '%q (not a regular file — cannot be answered)\n' "${f##*/}"; continue; }
    st=$(jq -r 'if .kind == "notice" then "done" else (.status // "pending") end' "$f" 2>/dev/null) || st=""
    case "$st" in
      done|answered) ;;
      '')            printf '%q (unreadable — cannot be answered)\n' "${f##*/}" ;;
      *)             printf '%q (%q)\n' "${f##*/}" "$st" ;;
    esac
  done
}

slot_unsettled() {
  local slot="$1" mb n=0 f st
  # Cannot ask at all -> 1, never 0. An unanswerable question must not read as "nothing is
  # owed": that is the confident-negative shape #139 is about, one level up.
  #
  # HONEST SCOPE of this first arm: it fires only for a `git rev-parse --git-common-dir` failure
  # that appears MID-RUN. If the mailbox is unresolvable when the run starts, `$MERGEDFILE` is
  # empty too and `autodown_consider` returns before it ever reads this count — measured: no
  # teardown and no hold, because nothing was asked. The arm is kept for the mid-run case and
  # because a fail-closed default is the right shape here, not because it covers what an earlier
  # version of this comment claimed.
  mb=$(shipyard_mailbox 2>/dev/null) || { printf 1; return; }
  [ -d "$mb" ] || { printf 0; return; }
  # THE ONE THAT ACTUALLY FIRES, and the one this function shipped without. A directory that
  # exists but cannot be read passes `-d`, and bash's glob over it then yields NO MATCHES
  # SILENTLY — nullglob removes the word and the count stays 0 while a pending record sits
  # inside, still reachable by name. The count reads 0 at modes 000, 111 and 311 (measured under
  # bash 5 and /bin/bash 3.2), but only ONE of those actually ends in a teardown, and the
  # difference is worth stating because the other two look like evidence and are not: at 000 the
  # counter file cannot be read and at 111 it cannot be written, so in both the consecutive count
  # never reaches its threshold and something other than this guard stops the removal. The
  # exhibiting mode is 311 — writable and traversable, not listable — where `report-merged` keeps
  # working by name and the slot really is torn down with its question open. t17's B18 uses 311
  # for exactly that reason.
  { [ -r "$mb" ] && [ -x "$mb" ]; } || { printf 1; return; }
  shopt -s nullglob
  for f in "$mb/$slot-"*.json; do
    # A FIFO, a directory, anything that is not a regular file: jq opening a FIFO blocked the whole
    # tick (#253), so it is not opened — and it COUNTS, because this gate fails closed on evidence
    # it cannot read and a planted FIFO must not be the way to release the hold. The window between
    # this check and jq's open is the read residual #246 deferred.
    [ -f "$f" ] || { n=$((n+1)); continue; }
    # A NOTICE owes nobody an answer, so it never holds (#355): it is fire-and-forget, it lives in
    # the mailbox and survives the worktree, and the commonest one is now the "finished: closing
    # terminal" notice shipyard-finish.sh writes as the child's last act — which used to put every
    # normal self-close into a ✋ HELD block reading "somebody is owed an answer". Only a notice jq
    # can PARSE is exempt; an unreadable record still counts, whatever kind it claims to be.
    st=$(jq -r 'if .kind == "notice" then "done" else (.status // "pending") end' "$f" 2>/dev/null) || st=""
    case "$st" in
      done|answered) ;;
      *)             n=$((n+1)) ;;
    esac
  done
  printf '%s' "$n"
}

# The turn marker is interpolated rather than written out: shared/adapters is the one place it is
# spelled, so a client renaming it does not leave this column quietly printing a footer line as if
# it were the child's last word.
#
# It gets its OWN fixed-string stage rather than joining the alternation below. The constant exists
# to be edited when a client renames the marker, and a value carrying a regex metacharacter would
# either change this filter's meaning or make the expression invalid — and an invalid one blanks
# the `last line` column for every slot with no error anyone sees. Every other alternative keeps
# its original quoting byte for byte.
#
# The composer glyphs get a fixed-string stage too, for the same reason and from the same module
# (ADP_BOX_GLYPHS): a line carrying one is the input box or a submitted message — the supervisor's
# text, not the child's last word. Built once, since this runs per slot per tick.
STATUS_BOX_ARGS=()
status_box_args() {
  local IFS=' ' g
  for g in $ADP_BOX_GLYPHS; do STATUS_BOX_ARGS+=(-e "$g"); done
}
status_box_args
status_line() {
  grep -vF -- "$ADP_TURN_MARKER" \
    | grep -vF "${STATUS_BOX_ARGS[@]}" \
    | grep -vE '^[[:space:]]*$|──|tokens$|shift\+tab|current: [0-9]|scroll with|tmux detected|Tip:' \
    | grep -iE '✻|✽|·|agents done|Cogitated|Waddling|Whirlpool|ship|propose|spec|apply|archive|merg|approv|pipeline|await|waiting|escalat|ready|pushed|done' \
    | tail -1 | sed -E 's/^[[:space:]]*//; s/[[:space:]]+$//'
}

if [ ${#SLOTS[@]} -eq 0 ]; then
  # The FIRST of the two exits this script has, and the one the incident came through: discovery
  # mode found no terminals. Whether that ends the watch is shipyard_signal_class's call, not the
  # emptiness's own. ENUM_RC is the status of the enumeration this branch is acting on.
  NOSIG=""; NOSIG_RC=0
  NOSIG=$(shipyard_signal_class "$ENUM_RC") || NOSIG_RC=$?
  {
    echo "### ship status — $(date '+%H:%M:%S %Z')"
    echo
    if [ "$NOSIG_RC" = 0 ]; then
      echo "_no live ship terminals in $KIND \`$CONTAINER\` ($(shipyard_backend))_"
    else
      no_signal_block "${NOSIG%%$TAB*}" "${NOSIG#*$TAB}"
    fi
  } | cat
  # A guard clause, so the ordinary empty report still leaves on a bare `exit 0` — t7-continuity.sh
  # anchors on that line to prove this branch returns before shipyard_continuity_start below can
  # re-arm a watcher for a fleet that has just drained.
  if [ "$NOSIG_RC" != 0 ]; then exit 1; fi
  exit 0
fi

# Re-arm only while the report has work to supervise. Doing this before the
# empty report would recreate a watcher immediately after last-slot cleanup.
# It takes the BACKEND, as the launcher's call does — not $KIND, which is a container kind
# (workspace|session) and made this a silent no-op on every tick (#192).
#
# Named slots (the monitor's shape) never reach the empty branch above, so the same rule is
# restated here against the enumeration this run captured: re-arm only while it answered and still
# lists a terminal. That is the inverse of what shipyard_continuity_cleanup_last_slot stops the
# watcher on, so a tick after a by-hand last-slot `shipyard-down.sh` does not start a watcher that
# nothing would stop again. Its "started" line goes to stderr: an --only-changed tick with nothing
# new must print nothing.
if [ "$ENUM_RC" = 0 ] && [ -n "$SLOTS_OUT" ] \
  && ! shipyard_continuity_start "$(shipyard_backend)" >&2; then
  echo "warning: could not ensure the Codex parent continuity guard" >&2
fi

declare -a ROWS
declare -a SIG
inflight=0
total_pend=0
total_unsettled=0   # the wider count the teardown hold uses; see the terminal test
GONE=""      # slots this tick rendered `⛔ no terminal`; consulted by the tail's re-ask

# ONCE, HERE, IN THIS SHELL — never from inside the loop below. The per-slot ctx call is
# $(ctx_probe ...), which nests $(ctx_window ...): a warning raised down there fires once per
# slot and cannot be suppressed from within, because the flag that would suppress it dies with
# its own subshell. That is measured, not feared.
#
# What this buys is one line per TICK instead of one per SLOT. Be honest about what it does not
# buy: this still runs before --only-changed decides whether to print, so a typo'd override puts
# one stderr line on a tick that is documented as silent. Moving the call below that decision
# would restore the silence and cost the validation on exactly the ticks nobody is watching,
# which is the worse trade. t2-window.sh pins this call site, above the loop, for both reasons.
ctx_check_env

# The slot graph's refusal, reported ONCE per run (#338). On a Mac with no bash >= 5 the graph
# refuses for every live slot, and it used to print its two-line refusal once per slot per tick
# while every row read a plain `active`. The loop below keeps the graph's first refusal line and
# the count of slots it refused, and the one line after the loop names both. It goes to stderr,
# like ctx_check_env's line above and for the same reason: it is printed before --only-changed
# decides anything, so a quiet tick still carries it, as the per-slot lines it replaces did.
GRAPH_FAIL=""; GRAPH_FAIL_N=0

for slot in "${SLOTS[@]}"; do
  [ -z "$slot" ] && continue
  addr=$(shipyard_slot_addr "$slot")
  # The state file only, here: the forge arm waits until the row is known to be able to use it —
  # below the no-terminal `continue` for a live slot, and inside the teardown arm for a gone one.
  iid=$(slot_iid "$slot" local)
  mr_label="—"; [ -n "$iid" ] && mr_label="!$iid"
  pend=$(slot_pending "$slot")
  # The esc COLUMN's count and the teardown's HOLD are different questions and are read from
  # different functions on purpose — see slot_unsettled. A record this report cannot parse raises
  # the hold and not the pending count; the column shows it as its own `❓` mark instead (#197),
  # which is not a pending question and not nothing.
  unsettled=$(slot_unsettled "$slot")
  badrec=$(slot_unreadable "$slot")
  esc="—"; [ "$pend" != 0 ] && esc="⚠️ $pend"
  if [ "$badrec" != 0 ]; then
    if [ "$pend" != 0 ]; then esc="$esc ❓ $badrec"; else esc="❓ $badrec"; fi
  fi
  total_pend=$((total_pend+pend))
  total_unsettled=$((total_unsettled+unsettled))

  if [ -z "$addr" ]; then
    # A slot with no terminal but a worktree still on disk is the shape that ACCUMULATES: it
    # is not enumerated in discovery mode, so only a named-slot monitor ever sees it again.
    # Ask the locks about it before writing it off — the answer is the same teardown, and this
    # is the one shape lock 3 can pass: a corroborated absence. The stage is read first
    # and the forge only if it is terminal, so a gone slot whose child never finished costs no
    # query. The row itself is unchanged: this branch reports a missing terminal, and saying
    # more about a slot the backend could not resolve is what #139 is about.
    gone_stage=$(slot_stage "$slot"); [ -z "$gone_stage" ] && gone_stage="—"
    gone_note=""; gone_before=${#REAP_REFUSED[@]}; gone_held=${#REAP_HELD[@]}
    case "$gone_stage" in
      done|ready-to-merge)
        # The one gone-slot row that uses more than the label: lock 1 needs the forge's `merged`.
        if [ -z "$iid" ]; then iid_label "$(slot_iid "$slot")"; iid=$IID; mr_label=$LABEL; fi
        gone_state="no MR yet"
        [ -n "$iid" ] && gone_state=$(mr_state "$iid")
        if autodown_consider "$slot" "$iid" "$gone_state" "$gone_stage" "" "$unsettled"; then
          ROWS+=("| $slot | $mr_label | — | 🧹 torn down | $gone_state / $gone_stage | $esc | — | worktree removed (terminal already gone) |")
          SIG+=("$slot|$mr_label|term=0|$gone_state|$gone_stage|$pend/$badrec|reaped")
          continue
        fi
        # THE REFUSAL MUST REACH THE SIGNATURE ON THIS ARM TOO. It did not, and the live arm's
        # marker hid how much that cost: this branch's SIG line is a fixed literal, so a refused
        # teardown left it byte-identical tick after tick, `--only-changed` — which is what the
        # documented monitor loop passes — suppressed the whole report, and the ✋ AWAITING
        # REMOVAL block never printed while the destructive call was retried every tick.
        # Measured before the fix: three invocations, zero bytes of output. It surfaced only on
        # the tick the whole fleet drained, and never at all on a fleet that keeps being topped
        # up — on precisely the arm this block calls the shape that ACCUMULATES.
        [ "${#REAP_REFUSED[@]}" -gt "$gone_before" ] && gone_note="reap-refused"
        [ "${#REAP_HELD[@]}" -gt "$gone_held" ] && gone_note="reap-held"
        # A merged, finished slot that is neither torn down, refused nor held this tick is waiting
        # for its next consecutive merged read (or for its absence to be corroborated). It counts
        # in flight, or the run would report the fleet drained and stop the very loop whose next
        # tick tears it down — the common case now that a finished child closes its own terminal
        # (#355). Refused and held slots are not counted: those are named in their own blocks and
        # need a person, which is what the exit status already says about them.
        if [ "$AUTODOWN" = 1 ] && [ "$gone_state" = merged ] && [ -z "$gone_note" ]; then
          inflight=$((inflight+1)); gone_note="reap-pending"
        fi ;;
    esac
    ROWS+=("| $slot | $mr_label | — | ⛔ no terminal | — | $esc | — | — |")
    SIG+=("$slot|$mr_label|term=0|—|—|$pend/$badrec|$gone_note")
    # Remember WHICH slots this tick concluded were gone. The tail re-asks the backend before it
    # may stop the loop, and the only honest reading of "still enumerated, but I rendered it gone"
    # is that the lookup failed, not that the child ended.
    GONE="$GONE $slot"
    continue
  fi

  # A LIVE slot the state file could not answer for asks the forge now, and only now — the same
  # principle as the graph subprocess below: a row known to be dead is never charged for it (#143).
  if [ -z "$iid" ]; then
    iid_label "$(slot_iid "$slot")"; iid=$IID; mr_label=$LABEL
  fi

  # IS THE AGENT STILL IN THE TERMINAL? A terminal outliving its agent reads, from the screen, as a
  # healthy idle child — and every remedy the stall block prints is then typed into a shell (#172).
  # This asks the backend which process owns the pane (shared/driver's `drv_occupant`), once before
  # each capture, so the two reads are MOTION_INTERVAL apart and a launch caught between its shell
  # and its `exec` does not read as a death. `none` on BOTH is the only thing acted on; no verdict
  # (exit 1: the backend did not answer, or does not report the field) leaves the slot on today's
  # path, claiming nothing. What this does NOT catch, and cannot: an agent that died leaving another
  # non-shell process in the foreground reads `agent` for as long as that process lives — so a
  # child can keep this signal off by construction, and the stall clock below is what still sees it.
  occ_a=$(shipyard_occupant "$slot" 2>/dev/null) || occ_a=""
  a=$(shipyard_capture "$slot")
  sleep "$MOTION_INTERVAL"
  occ_b=$(shipyard_occupant "$slot" 2>/dev/null) || occ_b=""
  b=$(shipyard_capture "$slot")
  [ "$a" = "$b" ] && run="⏸ idle/wait" || run="▶️ running"
  # AN EMPTY CAPTURE IS NO OBSERVATION (#155). drv_read yields "" for every backend failure as well
  # as for a blank screen, and a live agent's pane is never blank — it draws its own chrome — so two
  # failed reads used to compare equal, render idle, and feed the stall clock below. `unknown` IS NOT
  # `idle`, as adp_turn_state already says for the same capture: either read empty means no motion
  # verdict this tick, and the stall clock neither fires nor rebases on it (see stall detection).
  unread=0
  if [ -z "$a" ] || [ -z "$b" ]; then unread=1; run="❔ unreadable"; fi
  noagent=0
  if [ "$occ_a" = none ] && [ "$occ_b" = none ]; then noagent=1; run="💀 no agent"; fi

  line=$(printf '%s\n' "$b" | status_line)
  [ -z "$line" ] && line="—"
  line=$(printf '%s' "$line" | cut -c1-55)

  stage=$(slot_stage "$slot"); [ -z "$stage" ] && stage="—"

  if [ -n "$iid" ]; then
    state=$(mr_state "$iid")
  else
    state="no MR yet"
  fi

  # The slot's supervision phase and glyph verdict, from the DECLARED graph (shipyard-slot-graph.sh)
  # evaluated by the shared flow guard — the single authority for "which phase is this slot in / is
  # it terminal" (FLOW-03), replacing the scattered forge-state/stage tests that used to decide the
  # verdict and the in-flight count here. A subprocess, because this script must stay bash-3.2-clean
  # (t7) while the guard needs bash >= 5; it is spawned only here, for a LIVE slot, never on the
  # no-terminal path that exits above. The facts it reads are the ones already resolved just above,
  # so it adds no forge call.
  #
  # Its stdout and stderr come back in ONE capture, stderr lines prefixed `E `, so a refusal can be
  # counted here rather than printed per slot (#338) without a temp file. The answer line is
  # "<phase> <verdict>", and no phase starts with `E `. Stderr from a graph that DID answer is
  # passed through to this script's stderr as before.
  graph_out=$( { bash "$DIR/shipyard-slot-graph.sh" slot "$iid" "$state" "$stage" "$addr" 2>&1 1>&3 3>&- \
                 | sed 's/^/E /'; } 3>&1 )
  graph_err=$(printf '%s\n' "$graph_out" | sed -n 's/^E //p')
  phase=""; verdict=""
  read -r phase verdict <<<"$(printf '%s\n' "$graph_out" | grep -v '^E ' | head -n 1)"
  # Fail-safe if the graph could not answer: it fails loudly with EMPTY stdout (a missing bash 5, or
  # an unloadable flow.sh — it never emits a misleading phase), so an empty verdict defaults to
  # `active` (never falsely `completed`) and the empty phase is not `torn-down`, so the slot is still
  # counted in flight below (never dropped). The glyph cannot say more than `active`, so the ROW
  # says it (`completion unreadable` in its state cell) and the run's one stderr line says why.
  graph_unread=0
  if [ -z "$verdict" ]; then
    graph_unread=1; verdict=active; GRAPH_FAIL_N=$((GRAPH_FAIL_N+1))
    [ -n "$GRAPH_FAIL" ] || GRAPH_FAIL=$(printf '%s\n' "$graph_err" | head -n 1)
    [ -n "$GRAPH_FAIL" ] || GRAPH_FAIL="shipyard-slot-graph: no answer and no message"
  elif [ -n "$graph_err" ]; then
    printf '%s\n' "$graph_err" >&2
  fi

  # --- a merged slot tears itself down (#181) --------------------------------
  # Placed HERE, before the in-flight count and before the ctx/stall work: a slot this tick
  # removes is not in flight, and asking a closed terminal how motionless it was is a question
  # about a window that no longer exists. The locks live in autodown_consider.
  #
  # Cleared every iteration, not just assigned: these are plain shell variables in one long
  # loop, so a value left over from the previous slot would otherwise decide this one's row.
  reap_note=""; before_refused=${#REAP_REFUSED[@]}; before_held=${#REAP_HELD[@]}
  # A slot reaching here has a terminal, so lock 3 refuses it. This call keeps the
  # consecutive-merged count current and, for a slot finished by every other lock, names it in the
  # 🏁 FINISHED block (#355). A live slot is never in the HELD block (its question still shows in
  # the escalation block). The success
  # branch is kept so the row and the SIG stay right if lock 3 ever passes a live terminal again
  # (#156 carries that design); until then it cannot run.
  if autodown_consider "$slot" "$iid" "$state" "$stage" "$addr" "$unsettled"; then
    # The row says what happened to a terminal that WAS live when this tick began, so the
    # teardown is never silent, and the SIG carries `term=0` — a teardown is news, and it is
    # the one thing --only-changed must not swallow.
    ROWS+=("| $slot | $mr_label | $addr | 🧹 torn down | $state / $stage | $esc | — | terminal and worktree removed |")
    SIG+=("$slot|$mr_label|term=0|$state|$stage|$pend/$badrec|reaped")
    continue
  fi
  # Refused: the gate said no, or the absence could not be corroborated. The count is kept so
  # the next tick retries — a dirty worktree gets committed, a blip passes — and the reason
  # goes into the SIG so that the tick a refusal CLEARS is news too. The block itself no longer
  # depends on the signature: a refused or held slot bypasses --only-changed outright, so it is
  # printed on every tick the condition lasts (see the bypass block).
  [ "${#REAP_REFUSED[@]}" -gt "$before_refused" ] && reap_note="reap-refused"
  [ "${#REAP_HELD[@]}" -gt "$before_held" ] && reap_note="reap-held"

  # `?` counts as IN FLIGHT, never as finished. The window is alive and the pane is
  # moving; an unresolvable state means the lookup failed, not that the work ended.
  # Treating it as terminal is what stopped a monitor 60 seconds into a fresh run.
  # A LIVE TERMINAL IS IN FLIGHT, whatever the forge says. `merged` means one MR
  # ended, not that the child did. THE EXAMPLE THIS USED TO GIVE — a ship session that
  # lands a spec change and then outlives its first MR — COULD NOT BE ESTABLISHED
  # against the shipit in this repo, and is left out rather than repeated: that skill's
  # own synopsis says "one branch + one PR/MR per change", §7.B opens a single PR/MR
  # for the whole change, §7.F folds the archive into the SAME one, and AGENTS.md's law
  # is "one issue, one branch, one pull request". What the rule actually rests on is
  # narrower and still true: a merged child is not a finished one — it is still
  # posting its record, answering a comment, or writing its state file — and the stage
  # it reports is what says otherwise (autodown_consider's lock 2 reads exactly that).
  # Counting only the MR state here reported "nothing in flight — monitor stopped" over a child
  # that was mid implementation, and took the STALL detector down with it, so the
  # supervisor got two green signals while the session sat with an unsubmitted line
  # in its box. Teardown is the supervisor's act; the absence of a terminal is the
  # honest end signal — but only once CORROBORATED, which is the shipyard_signal_class block
  # above: an absence nobody could verify is not an end signal at all, and reading it
  # as one is #61. (A dead terminal never reaches here — it `continue`s above — so
  # this counts live sessions only, and the monitor still exits once every terminal
  # is gone AND the backend confirmed it.)
  #
  # The graph expresses exactly this rule: a live slot is at launched|in-review|concluded, never the
  # empty `torn-down` phase (an absent terminal `continue`d above), so this counts every live
  # terminal as before — now derived from the graph's phase. An empty/unreadable phase is counted in
  # flight, never dropped, so the guard can inform the loop but can never end it early.
  [ "$phase" = torn-down ] || inflight=$((inflight+1))

  read -r ctx_pct ctx <<<"$(ctx_probe "$slot" "$b")"
  band=$(ctx_band "$ctx_pct")
  # `unknown` gets a glyph of its own and is collected below. It must never read as healthy:
  # it is the one band where the report is holding a number it cannot scale, so an unmarked
  # row would be the silent-blind column this whole file was rewritten to remove.
  # sig_band is what the --only-changed signature carries; it is the band unless the band is
  # `unknown`, in which case it carries the BOUND's band too. See the block right below.
  sig_band="$band"
  case "$band" in
    warn)    ctx="⚠️ $ctx" ;;
    crit)    ctx="🛑 $ctx" ;;
    # The DISPLAY is carried alongside the slot, not just the slot: the block further down tells
    # the two `?` causes apart by whether ctx_probe printed a `<=` bound or a bare count, because
    # their remedies differ. A parallel associative array would be the obvious way and is bash 4+;
    # this script must stay bash-3.2-clean (stock macOS /bin/bash — see the note at the foot of
    # this file), so it uses the same `|`-joined entry shape ATTENTION does. Captured before the
    # glyph is prefixed, so the test is over ctx_probe's own output.
    unknown)
      UNSCALED+=("$slot|$ctx")
      # THE BAND ALONE STOPPED BEING ENOUGH TO BREAK SILENCE, and that is a regression this
      # change introduced rather than inherited. `unknown` used to mean "past every listed
      # window", which is rare; it now also covers every un-pinned child from the warn threshold
      # to its ceiling — and for a child whose window IS the smallest listed size it covers that
      # whole range permanently, because its peak can never settle the window. With only $band in
      # the signature, such a child flips ok -> unknown once at 65% and then produces a
      # byte-identical SIG for ever: the 80% crossing, which used to raise 🛑 and print, becomes
      # no output at all under --only-changed. That is the ceiling alarm going quiet by the back
      # door, for the commonest deployment.
      #
      # So the bound's OWN band joins the signature. `unknown-warn` -> `unknown-crit` is one more
      # silence-breaking tick, at the same 80% crossing the glyph used to mark, and nothing else
      # changes: the row, the glyph and the block are untouched, and a bare-count `?` (no `<=`)
      # keeps plain `unknown` exactly as before. The percentage itself is deliberately NOT in the
      # signature — that would tick on every point of growth, which is the noise the header's
      # contract keeps out.
      case "$ctx" in
        '<='*) bound_pct=${ctx#<=}; bound_pct=${bound_pct%%\%*}
               sig_band="unknown-$(ctx_band "$bound_pct")" ;;
      esac
      ctx="❓ $ctx"
      ;;
  esac

  # --- WHY is it not moving? asked BEFORE the clock is consulted ---------------
  # The watchdog below measures motionlessness and concludes death. Two of the three things that
  # make a healthy child motionless are not death at all: it CANNOT move (a stated capacity wait),
  # or nobody ASKED it to (it is finished, or blocked on a human). Both used to reach the same
  # alarm and the same prescription, whose last step is compaction — discarding live context to
  # cure a condition the child does not have. So classify first; only what has no known reason is
  # STUCK, and that still gets the loud block, unchanged.
  #
  # Only ever asked of a MOTIONLESS child. On a moving one any banner still on screen is history by
  # definition, and reading it would park a child that is working.
  #
  # The knowledge is not local: shipyard_wait_state joins the declared graph's phase, the shared
  # adapters' per-kind banner shapes and the shared policy's disposition. See shipyard-lib.sh.
  # Cleared every iteration, not just assigned: these are plain shell variables in one long loop,
  # so a value left over from the previous slot would otherwise decide this one's row.
  wait_kind=""; wait_class=""; wait_label=""; wait_action=""; wait_line=""
  # A FINISHED slot is finished whether or not its agent is still in the terminal. An agent that
  # exits after the hand-off (an operator's `/exit`, a crash) leaves its pane up until the merge, and
  # telling the operator to "recover" a concluded change is false. So a slot with no agent is asked
  # the same question as an idle one, and `finished` alone — no other class: a capacity banner left
  # on a dead agent's screen is not a wait anybody will resume from — hands it back to the idle path
  # below, where it gets `✅ finished` and the graph's `completed` glyph exactly as before.
  #
  # WHAT DECIDES THIS, AND WHO CAN WRITE IT. `finished` is the child's own stage and PR number
  # (its .pipeline-state) plus the slot graph's phase, which accepts that stage without the forge —
  # so a child can reach this exemption from state it writes, and the likeliest way is innocent: a
  # finished child told to change something, dying mid-rework before it re-records its stage. This
  # does not PREVENT that; it is made SELF-REVEALING instead. The dead-agent fact is not dropped but
  # annotated onto the row and the action (below), carried in the signature as `fna=` so the tick the
  # agent dies breaks --only-changed silence once, and shipyard-tell.sh and shipyard-compact.sh carry
  # no such exemption, so acting on the slot still refuses with exit 8. What this suppresses is the
  # 💀 block, its recovery prescription and its every-tick repetition, and the `blocked` glyph (the
  # graph's `completed` stays) — the same state already exempted this slot from 🛑 STALLED before
  # #172. Because that one print rides the signature and not the bypass, two routes still silence it,
  # and neither is closed: (1) a report over exactly the monitor's slot list, in the same order, run
  # between the death and the monitor's tick, with or without --only-changed — both branches rewrite
  # $SIGFILE with that list's signature, so the monitor's next tick matches it and prints nothing (a
  # run over any other list writes a different signature, which makes the monitor print); (2) anything that can write the shared mailbox, a child included, writing the
  # predicted signature with `fna=1` into it — the forged-file route the bypass block near the end of
  # this file describes for a teardown. What survives both is the row on any printed table and the
  # exit 8 that tell and compact still give.
  finished_noagent=0
  if [ "$noagent" = 1 ] \
     && [ "$(shipyard_wait_state "$b" "$phase" "$stage" "$(ctx_agent "$slot")" 2>/dev/null | cut -f2)" = finished ]; then
    noagent=0; finished_noagent=1; run="⏸ idle/wait"
  fi
  # WHICH ANSWERS AN OPEN QUESTION HOLDS BACK. A slot with an open escalation is already accounted
  # for by the esc column and the escalation block, and it is asking for something, so nothing
  # classifies it: no ⏳ / ✅ / 🙋 block, no class in the signature, no clock rebase. Without that it
  # could be printed under "a stated, self-healing wait ... Do not nudge" while a child is in fact
  # blocked on an unanswered question. Its ROW still takes an attention class's label, because the
  # row is the only place a finished slot's state shows, and `⏸ idle/wait (no agent)` for a
  # concluded change whose agent exited is a misread (#270). The label is not in the signature, and
  # every branch below that `$run` gates also requires `pend = 0`.
  #
  # An UNREADABLE record (#296) holds back the `wait` kind only: the record may be exactly the
  # question the child waits on, so the slot falls through to the stall clock like any unexplained
  # idle one. The ATTENTION classes (`finished`, `needs_human`) still classify, because dropping
  # them loses the ✅ / 🙋 line and arms a false 🛑 STALLED whose remedy includes compaction (tried in
  # #296 and reverted). The stall guard itself does NOT take the unreadable count — that would
  # silence the stall alarm for the very slot this reroutes.
  if [ "$run" = "⏸ idle/wait" ]; then
    wait_line=$(shipyard_wait_state "$b" "$phase" "$stage" "$(ctx_agent "$slot")" 2>/dev/null) || wait_line=""
    if [ -n "$wait_line" ]; then
      wait_kind=$(printf '%s' "$wait_line" | cut -f1)
      wait_class=$(printf '%s' "$wait_line" | cut -f2)
      wait_label=$(printf '%s' "$wait_line" | cut -f3)
      wait_action=$(printf '%s' "$wait_line" | cut -f4)
      run="$wait_label"
      if [ "$pend" != 0 ] || { [ "$wait_kind" = wait ] && [ "$badrec" != 0 ]; }; then
        [ "$wait_kind" = wait ] && run="⏸ idle/wait"
        wait_kind=""; wait_class=""; wait_label=""; wait_action=""
      fi
    fi
  fi
  if [ "$finished_noagent" = 1 ]; then
    run="$run (no agent)"
    [ -n "$wait_action" ] && wait_action="$wait_action Its agent has EXITED: merging needs nothing, but tell and compact refuse it with exit 8 — to change it, recover it first (SKILL.md, Step 5)."
  fi

  # --- stall detection -------------------------------------------------------
  # The silence of --only-changed is indistinguishable from death: a child that has
  # hit its context ceiling, that was compacted and never told to resume, or that left
  # its own next instruction unsubmitted in the input box sits
  # ⏸ idle with esc — and NOTHING changes, so the monitor says nothing. One ran that
  # way for 8.5 hours. So track how long each slot has been motionless and shout
  # when it crosses the threshold, bypassing --only-changed entirely.
  #
  # THE CLOCK'S KEY CARRIES NO FORGE STATE (#142). It is the stall clock's alone — --only-changed
  # reads SIG, which keeps `$state` — and `since` carries only on an exact match. `$state` is two
  # chained network reads that turn a failure into a different string (`?`, or `no MR yet` when the
  # iid lookup fails), so an INTERMITTENT forge rebased the clock of a child that had not moved and
  # the alarm could need eight consecutive good reads to fire. A sustained outage was harmless; a
  # flaky one disarmed it. The clock measures the child: its stage, its open escalations, its screen.
  slot_sig="$stage|$pend|$(ep_fp "$b")"
  now_epoch=$(date +%s)
  since=""; fired_epoch=""; fired_at=""; firings=0; last_fired=""; prev=""
  if [ -n "$STALLFILE" ] && [ -f "$STALLFILE" ]; then
    # The slot is matched as an exact FIELD: a substring match on "<slot><TAB>" also hits the row of
    # a slot whose name ends in this one, which the launcher's `<slot>-N` naming makes ordinary.
    # Concatenating "" forces a STRING comparison: awk compares numeric-looking fields as numbers,
    # so a bare `$1 == s` would let slot `43` match a row for `043`.
    prev=$(awk -F'\t' -v s="$slot" '$1 "" == s "" { print; exit }' "$STALLFILE" 2>/dev/null)
    prev_sig=$(printf '%s' "$prev" | cut -f2)
    # Every number in the row goes through stall_num: the row is peer-writable, and a value bash
    # arithmetic rejects (a leading zero reads as octal, so `08` is an error) aborts the whole slot
    # loop — every slot's alarm, not only this one's. Anything it refuses reads as absent.
    prev_epoch=$(stall_num "$(printf '%s' "$prev" | cut -f3)")
    p_fired_epoch=$(stall_num "$(printf '%s' "$prev" | cut -f4)")
    p_fired_at=$(printf '%s' "$prev" | cut -f5)
    p_firings=$(stall_num "$(printf '%s' "$prev" | cut -f6)")
    p_last=$(stall_num "$(printf '%s' "$prev" | cut -f7)")
    # A row from before #182 has three fields and so carries no firing record, which reads as a
    # first firing — the full block, the louder side. A partial record reads the same way.
    if [ -z "$p_firings" ] || [ -z "$p_fired_epoch" ] || [ -z "$p_last" ] || ! stall_iso "$p_fired_at"; then
      p_firings=0; p_fired_epoch=""; p_fired_at=""; p_last=""
    fi
    carry=0
    if [ "$prev_sig" = "$slot_sig" ] && [ -n "$prev_epoch" ]; then
      since="$prev_epoch"; carry=1
    elif [ "$p_firings" -gt 0 ] && [ "${prev_sig%|*}" = "${slot_sig%|*}" ] \
         && [ $(( now_epoch - p_last )) -le "$STALL_SECS" ] \
         && [ -n "$(last_directive_since "$slot" "$p_fired_at")" ]; then
      # A NUDGE CHANGES THE SCREEN IT IS ANSWERING. shipyard-tell.sh types a visible line into the
      # pane, so a real directive moves the pane hash in `slot_sig`, restarts the clock — and, if
      # the firing record rode with `since` alone, would end the episode it was sent about: the
      # child stays stuck, and half an hour later the operator is told of a brand-new stall with
      # "nothing sent to it", about a slot they nudged. So the record survives a signature change
      # when all three hold: stage and open escalations did not move (only the SCREEN part
      # did — or a stored `since` was refused, which reaches here the same way), a directive was recorded for this slot since the episode's first
      # firing, and the last firing was within one stall threshold — so a child that goes on to
      # work for longer than that sheds the record and its next stall is a new one. The clock
      # itself still restarts (`since` stays unset here): "motionless for N min" counts from the
      # screen's last change, as it always has.
      carry=1
    fi
    if [ "$carry" = 1 ]; then
      fired_epoch="$p_fired_epoch"; fired_at="$p_fired_at"; firings="$p_firings"; last_fired="$p_last"
    fi
  fi
  [ -z "$since" ] && since="$now_epoch"
  # Restart the clock rather than carry a figure nothing observed (see the supervision gap above),
  # and while a stated wait is in effect, so the timer never accumulates minutes that were never
  # idle in the sense the alarm means. Both rebase `since`, so the figure the NEXT tick reports is
  # measured from an instant this script was actually watching — and both end the episode.
  if [ "$GAP" != 0 ] || [ -n "$wait_kind" ]; then
    since="$now_epoch"; fired_epoch=""; fired_at=""; firings=0; last_fired=""
  fi
  motionless=$(( now_epoch - since ))
  stalled_now=0
  if [ "$noagent" = 1 ]; then
    # Not a stall and not a wait: there is no agent to stall or to wait. Its own block, whose
    # remedy is recovery — never the stall block, whose nudge and compaction would go to a shell.
    NOAGENT+=("$slot|$ctx")
  elif [ -n "$wait_kind" ]; then
    # Motionless for a reason it told us. Not a stall, and never a compaction candidate.
    case "$wait_kind" in
      wait) WAITING+=("$slot|$wait_class|$ctx|$wait_action") ;;
      *)    ATTENTION+=("$slot|$wait_class|$ctx|$wait_action") ;;
    esac
  elif [ "$run" = "⏸ idle/wait" ] && [ "$pend" = 0 ] && [ "$motionless" -ge "$STALL_SECS" ]; then
    firings=$(( firings + 1 )); last_fired="$now_epoch"
    [ -z "$fired_epoch" ] && { fired_epoch="$now_epoch"; fired_at=$(shipyard_now); }
    nudge=""
    [ "$firings" -gt 1 ] && [ -n "$fired_at" ] && nudge=$(last_directive_since "$slot" "$fired_at")
    STALLED+=("$slot|$((motionless/60))|$ctx|$firings|$(( (now_epoch - fired_epoch) / 60 ))|$nudge")
    stalled_now=1
  fi
  # Written for every visited slot, stalled or not, as the three-field row was: a slot that does not
  # fire on this tick carries its clock and its firing record forward unchanged.
  #
  # An UNREADABLE tick (#155) writes back the row it read, verbatim: its screen hash is not an
  # observation, so storing it would rebase the next readable tick's clock — the #142 disarm again,
  # through the capture instead of the forge. It cannot fire either: its `run` is not idle — except
  # on the finished-with-no-agent path, which resets `run` to idle, and there `wait_kind` (or the
  # `pend` guard) keeps the firing branch from being taken. Keeping `since` means the minutes spent
  # unreadable count once the screen reads again with the same hash; freezing the clock instead
  # would let a flaky capture disarm the alarm as #142's forge did. A supervision gap still restarts the clock, so a gap tick writes
  # its fresh row as any other tick does — dropping the row instead would leave the stale one in
  # place whenever this is the only slot, since an empty table is not written.
  #
  # AN ABSENCE MAY NOT SILENCE THE ALARM EITHER. Not firing STALLED on an empty read is right — it is
  # not evidence of idleness — but a slot that stayed unreadable would then never alarm at all, and
  # hours of it would show as one ❔ row the --only-changed filter printed once. So the carried
  # `since` keeps running across unreadable ticks and, past $STALL_SECS, raises 🛑 UNREADABLE, which
  # bypasses the filter like STALLED. Its claim is narrower than STALLED's and it says so: the
  # BACKEND READ failed, so nothing is known about the child. A slot unreadable from its first tick
  # has no row to carry, and neither does one whose stored `since` stall_num refused, so each starts
  # its clock now under the key `unread`, which no readable screen's key can equal. The threshold is
  # measured from that carried `since` — the screen's last observed CHANGE — so a slot already
  # motionless past it raises the block on its FIRST unreadable tick; the block's own line says
  # "nothing has seen it move for N min", which is what was measured. NOT closed, the route STALLED
  # already has: a child that rewrites or deletes its own row (a recent or future `since`) keeps its
  # clock under the threshold, which removes it from the block outright. A dead agent is 💀 NO
  # AGENT's to report; a stated wait (only a finished slot with no agent reaches one here) is not a
  # stall of any kind; and a slot with an open escalation is excluded for STALLED's reason — it is
  # already asking for you, in its own block, and its clock ages without firing by design.
  unread_now=0
  if [ "$unread" = 1 ] && [ "$GAP" = 0 ]; then
    if [ -n "$prev" ] && [ -n "$prev_epoch" ]; then
      STALL_ROWS+=("$prev"); u_since="$prev_epoch"
    else
      STALL_ROWS+=("$slot	unread	$now_epoch			0	"); u_since="$now_epoch"
    fi
    if [ "$noagent" = 0 ] && [ -z "$wait_kind" ] && [ "$pend" = 0 ] \
       && [ $(( now_epoch - u_since )) -ge "$STALL_SECS" ]; then
      UNREADABLE+=("$slot|$(( (now_epoch - u_since) / 60 ))|$(shipyard_target "$slot" 2>/dev/null)")
      unread_now=1
    fi
  else
    STALL_ROWS+=("$slot	$slot_sig	$since	$fired_epoch	$fired_at	$firings	$last_fired")
  fi

  # Paint the same verdict on the sidebar glyph (agterm only; a no-op on tmux), so the
  # board is readable without reading the table: blocked = it is waiting on YOU. The
  # completed-vs-active verdict is the declared graph's (via shipyard-slot-graph.sh) — the
  # single authority for a slot's phase (FLOW-03) — while the escalation and stall overlays
  # below still take precedence over it, exactly as before.
  # ONLY `needs_human` overrides the graph's verdict. A `finished` slot must keep the graph's
  # `completed` glyph: FLOW-03 states outright that `_syg_concluded` "reproduces shipyard-report.sh's
  # old completed verdict EXACTLY ... so the glyph does not change", and painting it `blocked` from
  # its first idle tick would break that — the old code only reached `blocked` after 30 motionless
  # minutes, which is not the same claim. A `wait` slot wants nobody, so it falls through too.
  # An unreadable record blinks too (#197): the child may be waiting on it, and only a person can
  # repair it — the same "waiting on YOU" a readable pending question signals.
  if   [ "$pend" != 0 ] || [ "$badrec" != 0 ]; then shipyard_note "$slot" blocked --blink
  elif [ "$wait_class" = needs_human ]; then shipyard_note "$slot" blocked
  elif [ "$stalled_now" = 1 ];        then shipyard_note "$slot" blocked
  elif [ "$unread_now" = 1 ];         then shipyard_note "$slot" blocked
  elif [ "$noagent" = 1 ];            then shipyard_note "$slot" blocked
  else                                    shipyard_note "$slot" "$verdict"
  fi

  # A slot whose phase the graph could not read says so in its state cell (#338): its glyph falls
  # back to `active`, and a bare `active` would read as a slot known not to be finished.
  cell="$state / $stage"
  [ "$graph_unread" = 1 ] && cell="$cell · completion unreadable"
  ROWS+=("| $slot | $mr_label | $addr | $run | $cell | $esc | $ctx | ${line} |")
  # No $run and no $line here on purpose — see the --only-changed note in the header. $wait_class
  # IS meaningful: entering or leaving a stated wait is exactly the tick worth breaking silence
  # for, and it is the news the first time it appears, which is why it is not left to the (now
  # suppressed) stall block to announce. `noagent=` is there for the tick it CLEARS: the 💀 block
  # bypasses the filter while it holds, so only the signature can make its ending news. `fna=` is
  # there for a FINISHED slot whose agent exited: it gets no 💀 block and no bypass, so without it
  # that death would change nothing the filter sees and the monitor would never print it.
  # `graph=` is there so the tick the slot graph starts or stops answering is news (#338).
  SIG+=("$slot|$mr_label|term=1|$state|$stage|$pend/$badrec|$sig_band|$wait_class|$reap_note|noagent=$noagent|fna=$finished_noagent|unread=$unread|graph=$graph_unread")
  :
done

# The graph's refusal, once for the whole run (see GRAPH_FAIL above the loop). One line: the count,
# the graph's own first line, and, for the missing-interpreter refusal, the remedy the plugin
# README's Requirements entry states.
if [ "$GRAPH_FAIL_N" -gt 0 ]; then
  graph_hint=""
  case "$GRAPH_FAIL" in
    *"needs bash >= 5"*) graph_hint=" (install a bash >= 5 beside macOS's /bin/bash, e.g. brew install bash; see the shipyard README, Requirements)" ;;
  esac
  echo "shipyard-report: the slot graph could not answer for $GRAPH_FAIL_N live slot(s) — their completion cannot be read, so they show as active: ${GRAPH_FAIL}${graph_hint}" >&2
fi

# Every report-* file lives in the mailbox every child can write, so each is written by rename
# through policy_mailbox_write and never opened with `>`: a FIFO planted at any of them blocked the
# open, the tick never returned, and the monitor went quiet about the whole fleet (#253). The READS
# of these files are each `[ -f ]`-checked first; a FIFO swapped in between that check and the open
# still hangs the tick — the read residual #246 deferred, which reveals itself as a silent monitor.
[ -n "$STALLFILE" ] && [ "${#STALL_ROWS[@]}" -gt 0 ] \
  && printf '%s\n' "${STALL_ROWS[@]}" | policy_mailbox_write "$STALLFILE" 2>/dev/null
# ON EVERY TICK THAT REACHES HERE, unlike the stall table above, and that difference is the
# whole of "consecutive". (Not literally every tick: the discovery-mode early exit above,
# taken when the backend enumerated no slots at all, returns before this write and so
# preserves the counts. Both merged reads either side of such a tick are still genuine forge
# reads, so the gap is deliberate rather than overlooked.) The stall table is preserved when empty so a clock survives a tick that
# rendered no rows; this one must be TRUNCATED then, or a slot that read `merged`, then `?`,
# then `merged` would carry its first count across the gap and fire on two readings that were
# never consecutive — which is precisely the flickering-forge sequence (#142) the
# consecutive-observation requirement exists to refuse. An empty array writes an empty file, so it still empties it.
#
# The consequence, stated rather than left to be discovered: this run replaces the whole file,
# so an ad-hoc `shipyard-report.sh <one-slot>` run beside a monitor resets the counts of the
# slots it did not visit — the same wholesale replacement the stall table above already does.
# It costs one tick of delay and it errs towards not closing a terminal, which is the side of
# the trade this mechanism should fail on.
if [ -n "$MERGEDFILE" ]; then
  { [ "${#MERGED_ROWS[@]}" -gt 0 ] && printf '%s\n' "${MERGED_ROWS[@]}"; } \
    | policy_mailbox_write "$MERGEDFILE" 2>/dev/null
fi
# Together with the stall table, never before it: a gap may only be consumed by a run that actually
# restarted the clocks (see the supervision-gap block above).
[ -n "$TICKFILE" ] && printf '%s\n' "$RUN_EPOCH" | policy_mailbox_write "$TICKFILE" 2>/dev/null

# --- the other bypassing blocks are EPISODES too (#239) ---------------------------------
# #182 was a block that said the same thing every tick and so taught the operator to skim it. #237
# fixed that for 🛑 STALLED; the same repetition sat in 💀 NO AGENT, ✋ HELD and ✋ AWAITING REMOVAL,
# each of which bypasses --only-changed and printed its full remedy on every tick its condition
# held. Each is now an episode per (block, slot): the FIRST tick prints the full block, and later
# ticks print a short entry — a line that leads with how long it has held, and a line naming the
# remedy (for AWAITING REMOVAL, the exact command).
#
# Per block, because these blocks are not one case:
#   * 💀 NO AGENT — nothing about a dead agent changes between ticks but its age, so the key is the
#     slot alone.
#   * ✋ HELD — keyed on WHAT holds it: a fingerprint of the records slot_unsettled_files names and
#     of the two counts. A different set of records is news, so it prints the full block again.
#   * ✋ AWAITING REMOVAL — keyed on the refusal's own text. A teardown refused for a new reason is
#     news, so it prints the full block again.
#   * 🧹 TORN DOWN — NOT an episode, and no bookkeeping is kept for it, because it already fires
#     once per act. After a reap the worktree and its .pipeline-state are gone, so slot_stage reads
#     empty: on the live arm autodown_consider returns at lock 2, and on the gone-slot arm it is
#     not called at all. REAPED therefore never names that worktree twice; a slot relaunched under
#     the same name is a new worktree and its reap a new act. t17's B23 pins this.
#
# $EPISODEFILE rows are `block<TAB>slot<TAB>first_epoch<TAB>first_at<TAB>ticks<TAB>fp`. The file is
# REWRITTEN WHOLE from this tick's blocks, like $MERGEDFILE and unlike the stall table, so an
# episode ends the first tick its condition does not fire. A supervision gap ($GAP) ends every
# episode, as it does for stalls: an operator returning after a gap gets the full blocks. Two costs
# of the wholesale rewrite, both toward the louder side: a report run by hand over another slot
# list ends the episodes of the slots it did not visit, which then print in full once more; and a
# hand run over the same slots counts as a tick, so it can use up a first firing before the monitor
# prints it (SKILL.md says the same for stalls). The discovery-mode early exit returns before this
# point, so a tick that enumerated nothing preserves the file.
#
# WHAT DECIDES WHETHER A BLOCK APPEARS IS UNCHANGED: the NOAGENT, REAP_HELD, REAP_REFUSED and REAPED
# arrays, exactly as before. The episode record decides only whether a slot's entry reads in full or
# in its short form. AGENTS.md, "untrusted evidence may annotate an operator-facing signal, never
# suppress one": $EPISODEFILE lives in the mailbox every child writes into, so a forged row can turn
# a genuine first firing into the short form, withholding the full remedy (the refusal's text, or
# HELD's list of records and its warning against a hand teardown) for as long as the forgery is kept
# up. It cannot remove the entry, which is printed either way. What this achieves is SELF-
# REVELATION, not prevention, and a weaker kind than the stall block's: the short form prints the
# first-raised time and tick it read, so a forged row shows up as an episode the operator never saw
# start, but only against the operator's memory or scrollback. Nothing on the current screen
# contradicts a row forged to look like the previous tick, whereas a forged directive shows up as a
# nudge the operator knows they never sent. A number that fails stall_num, a first_at without
# shipyard_now's shape, or either one in the future is ignored, which makes that tick a first firing
# again.
EP_ROWS=()
NOAGENT_EP=()   # parallel to NOAGENT:      "<full>|<ticks>|<minutes held>|<first HH:MM>"
HELD_EP=()      # parallel to REAP_HELD
REFUSED_EP=()   # parallel to REAP_REFUSED
LIVE_EP=()      # parallel to REAP_LIVE
EP_NOW_ISO=$(shipyard_now)

# episode <block> <slot> <fp> — sets EP_OUT to "<full>|<ticks>|<minutes>|<HH:MM>" and appends this
# tick's row to EP_ROWS. It prints nothing, and it is never called inside `$( )`, because the append
# would then be lost.
episode() {
  local b="$1" s="$2" fp="$3" prev p_epoch p_at p_ticks p_fp first_epoch="$RUN_EPOCH" first_at="$EP_NOW_ISO"
  local ticks=1 full=1
  if [ -n "$EPISODEFILE" ] && [ -f "$EPISODEFILE" ] && [ "$GAP" = 0 ]; then
    # Field-exact and string-exact, through ENVIRON, for the reasons given at the $MERGEDFILE lookup.
    prev=$(B="$b" S="$s" awk -F'\t' '$1""==ENVIRON["B"]"" && $2""==ENVIRON["S"]"" {print; exit}' \
      "$EPISODEFILE" 2>/dev/null)
    if [ -n "$prev" ]; then
      p_epoch=$(stall_num "$(printf '%s' "$prev" | cut -f3)")
      p_at=$(printf '%s' "$prev" | cut -f4)
      p_ticks=$(stall_num "$(printf '%s' "$prev" | cut -f5)")
      p_fp=$(printf '%s' "$prev" | cut -f6)
      if [ -n "$p_epoch" ] && [ -n "$p_ticks" ] && [ "$p_ticks" -gt 0 ] && stall_iso "$p_at" \
         && [ "$p_epoch" -le "$RUN_EPOCH" ] && ! [[ "$p_at" > "$EP_NOW_ISO" ]]; then
        first_epoch="$p_epoch"; first_at="$p_at"; ticks=$(( p_ticks + 1 ))
        # A changed fingerprint keeps the episode's age and count and prints in full: what the
        # block reports changed, even though the condition did not end.
        [ "$p_fp" = "$fp" ] && full=0
      fi
    fi
  fi
  EP_ROWS+=("$b	$s	$first_epoch	$first_at	$ticks	$fp")
  EP_OUT="$full|$ticks|$(( (RUN_EPOCH - first_epoch) / 60 ))|${first_at:11:5}"
}

for x in ${NOAGENT[@]+"${NOAGENT[@]}"}; do
  episode noagent "${x%%|*}" -; NOAGENT_EP+=("$EP_OUT")
done
for x in ${REAP_HELD[@]+"${REAP_HELD[@]}"}; do
  sl=${x%%|*}
  episode held "$sl" "$(ep_fp "${x#*|}
$(slot_unsettled_files "$sl")")"; HELD_EP+=("$EP_OUT")
done
for x in ${REAP_REFUSED[@]+"${REAP_REFUSED[@]}"}; do
  episode refused "${x%%|*}" "$(ep_fp "${x#*|}")"; REFUSED_EP+=("$EP_OUT")
done
# The fingerprint is the stage and the hold: a slot that moves from `ready-to-merge` to `done`, or
# whose hold clears, prints its full entry again, since the advice differs.
for x in ${REAP_LIVE[@]+"${REAP_LIVE[@]}"}; do
  sl=${x%%|*}; rest=${x#*|}
  # Stage and hold together: a change in either is news (the advice differs).
  episode live "$sl" "$(ep_fp "${rest%%|*}|${rest##*|}")"; LIVE_EP+=("$EP_OUT")
done
if [ -n "$EPISODEFILE" ]; then
  # By rename, like every report-* write (#253, above the stall table's write).
  { [ "${#EP_ROWS[@]}" -gt 0 ] && printf '%s\n' "${EP_ROWS[@]}"; } \
    | policy_mailbox_write "$EPISODEFILE" 2>/dev/null
fi

TERMINAL=0
# `$total_pend` AND `$total_unsettled`, because the two answer the same question from different
# sources and the teardown uses the wider one. `total_pend` comes from `slot_pending`, which
# cannot see a record it fails to parse; a slot held by exactly such a record would otherwise let
# the run declare the fleet drained WHILE holding it — measured: the tick printed "nothing in
# flight (all merged/closed) — monitor stopped" directly above a HELD block promising a next tick
# that would never come, and exited 0. A parseable pending question kept the loop alive on the
# same fixture, so the two counts disagreed precisely where it mattered.
#
# IT IS `$total_unsettled` AND NOT `${#REAP_HELD[@]}`, and that correction is the whole of this
# paragraph's second life. The first version tested the HELD array, which is only populated once
# `autodown_consider` has passed the consecutive-tick gate and lock 3 — so on the FIRST merged
# tick, and whenever `$AUTODOWN` is 0, the array is empty and the run stopped anyway. Measured: a
# gone slot with an unreadable record printed `monitor stopped` on tick 1 with no HELD block at
# all, which was worse than before the hold existed. `$total_unsettled` is summed for every slot
# in the loop above, before any of those gates, so it holds on tick 1 and with the teardown
# disabled.
#
# This can keep a monitor running indefinitely over an unclearable hold, which is why it is not
# the whole fix: the HELD block names the records holding the slot so the operator can clear one.
[ "$inflight" -eq 0 ] && [ "$total_pend" -eq 0 ] && [ "$total_unsettled" -eq 0 ] && TERMINAL=1

# The SECOND exit, and it needs the same corroboration for the same reason. Named slots do not
# reach the discovery branch above, so `shipyard-report.sh --only-changed 22 61` against a backend
# that cannot answer renders every row as `⛔ no terminal`, counts nothing in flight, and lands
# here — an identical false completion by a different route.
#
# What is deliberately NOT treated as an anomaly: named slots that are all gone. The Step 2 loop is
# armed once with a fixed slot list and the supervisor tears children down one at a time, so the
# last teardown leaving zero terminals IS the designed end of a run. "Slots were named, therefore
# finding none is suspicious" would make that termination unreachable and every finished fleet
# would monitor itself forever. Teardown and unreachability are told apart by the backend having
# ANSWERED, which is what shipyard_signal_class asks.
NOSIG=""; NOSIG_RC=0
if [ "$TERMINAL" = 1 ]; then
  # RE-ASK, rather than trust the sample taken before the loop. The row loop is the slow part of a
  # tick — a 3s motion diff per live slot, plus a forge call and a graph subprocess — so a backend
  # that answers the enumeration and dies a second later leaves the pre-loop ENUM_RC stale and
  # reassuring. Measured: a socket that served the first query and failed afterwards enumerated
  # `ship-41`, rendered it `⛔ no terminal` when the addr lookup failed, counted nothing in flight,
  # and exited 0 with "monitor stopped" — #61's exact symptom on a tick that had just seen a live
  # slot. The window this closes is far larger than the one the pre-loop sample covers, and one
  # extra enumeration is charged only on the tick that would otherwise END supervision.
  ENUM_RC=0
  RECHECK=$(shipyard_slots 2>/dev/null) || ENUM_RC=$?
  # The RE-checked rc, passed explicitly: this late test must classify the enumeration it just
  # took, which is the whole point of taking a second one here.
  NOSIG=$(shipyard_signal_class "$ENUM_RC") || NOSIG_RC=$?
  [ "$NOSIG_RC" = 0 ] || TERMINAL=0
  # KEEP THE ANSWER, not just the status. A blip that fails the row loop's lookups and recovers
  # before this point returns rc 0 — corroborated — while listing the very slot the tick has just
  # rendered `⛔ no terminal`. Reproduced: a fake failing only the middle call printed "monitor
  # stopped" and exited 0 over a live child. The contradiction is the evidence, and it costs
  # nothing extra: the list is already in hand.
  #
  # It is matched per slot, NOT by asking whether the list is non-empty. With named slots an
  # unrelated `ship-*` terminal in the same container would satisfy a bare emptiness test and block
  # the designed termination forever — the opposite-direction bug this change keeps having to
  # defend against.
  #
  # The per-slot test is the classifier's `listed` arm (#153), not a second spelling of it here —
  # the hand-matched copy that used to sit here labelled the verdict `unreachable` and sent the
  # operator to check a socket that had just answered. BARE slots on both sides: `$RECHECK` is
  # `shipyard_slots`' output and `$g` a bare slot, and the classifier compares the two for exact
  # equality, so passing `ship-$g` here would match nothing and turn this guard off silently.
  if [ "$TERMINAL" = 1 ] && [ -n "$GONE" ] && [ -n "$RECHECK" ]; then
    for g in $GONE; do
      NOSIG=$(shipyard_signal_class "$ENUM_RC" "$RECHECK" "$g") && continue
      NOSIG_RC=1; TERMINAL=0
      break
    done
  fi
fi

# --only-changed: stay silent unless the meaningful state moved. A terminal report is
# always printed so the end of the run is never swallowed — and so is a tick that could not tell,
# which would otherwise be the quietest possible way to say the loudest thing (the STALLED
# precedent: a block that bypasses the filter, because silence is what made the bug invisible).
# `$PINNED_ELSEWHERE` is in the condition rather than in the signature: a disagreement is news on
# EVERY tick it holds, not once. Left to the signature it would be announced the first time and
# then suppressed for as long as it lasted, which is the one tick shape the report is supposed to
# be loudest about — the header line is the only trace the incident left behind.
# A slot with NO AGENT in its terminal bypasses it too, for STALLED's reason: it is the same
# silhouette — nothing moves and nothing is asked — except that nobody is left to move, so every
# tick it lasts is a tick of lost work that only the operator can end.
# A slot UNREADABLE past the stall threshold bypasses it for the same reason again: it is the
# alarm STALLED would have raised had the screen been readable, and an absence of evidence must
# not be the thing that silences it (#155). It prints in full on every tick it holds, like NO SIGNAL.
# A REAPED, HELD or REFUSED slot bypasses the silence outright, like STALLED above and for the
# same reason: each is a state where a destructive act has just happened, or is being attempted
# and declined every tick, and where the operator owes an action nobody else can take. Leaving
# them to the signature made them news EXACTLY ONCE — and AGENTS.md now forbids letting state the
# supervised party writes decide whether an operator-facing signal appears at all, which a
# per-slot signature partly is ($SIGFILE lives in the shared mailbox every child writes into).
#
# REAPED is here for the strongest version of that argument and was missing from the first
# attempt: it reports an act that has ALREADY closed a terminal and removed a worktree. On the
# natural path a reap always moves the signature, so this changes nothing there; what it removes
# is the forged-file route, where a child writes the predicted post-reap signature and the
# teardown then happens with zero bytes printed.
#
# The cost is a repeated block for as long as the condition lasts; that is the STALLED trade,
# taken knowingly, and neither held nor refused is the normal case. What repeats is no longer
# the whole block: an alarm that repeats verbatim trains the operator to skim it (#182), so
# STALLED prints in full once and then as its delta (see "a stall is an EPISODE" above), and
# NO AGENT, HELD and AWAITING REMOVAL do the same (see "the other bypassing blocks are EPISODES
# too" above). TORN DOWN fires once per act and needs neither. 🛑 NO SIGNAL still prints in full
# on every tick it holds.
#
# NOT closed by any of this: an ad-hoc `shipyard-report.sh --only-changed <slot>` run beside the
# monitor performs the teardown and consumes the only 🧹 block, leaving the monitor to show a
# table the slot has merely vanished from. The same hazard is documented for $MERGEDFILE above.
if [ "$ONLY_CHANGED" = 1 ] && [ "$TERMINAL" = 0 ] && [ "${#STALLED[@]}" -eq 0 ] \
   && [ "${#NOAGENT[@]}" -eq 0 ] && [ "${#UNREADABLE[@]}" -eq 0 ] \
   && [ "${#REAP_HELD[@]}" -eq 0 ] && [ "${#REAP_REFUSED[@]}" -eq 0 ] \
   && [ "${#REAPED[@]}" -eq 0 ] && [ "${#REAP_LIVE[@]}" -eq 0 ] \
   && [ "$NOSIG_RC" = 0 ] && [ -z "$PINNED_ELSEWHERE" ] && [ "$GAP" = 0 ] && [ -n "$SIGFILE" ]; then
  NOW_SIG=$(printf '%s\n' "${SIG[@]}")
  if [ -f "$SIGFILE" ] && [ "$NOW_SIG" = "$(cat "$SIGFILE" 2>/dev/null)" ]; then
    exit 1   # still in flight, just nothing new to say
  fi
  # By rename, like every report-* write (#253, above the stall table's write).
  printf '%s\n' "$NOW_SIG" | policy_mailbox_write "$SIGFILE" 2>/dev/null
elif [ -n "$SIGFILE" ]; then
  printf '%s\n' "${SIG[@]}" | policy_mailbox_write "$SIGFILE" 2>/dev/null
fi

{
  echo "### ship status — $(date '+%H:%M:%S %Z') · $(shipyard_backend) $KIND \`$CONTAINER\`"
  # Say WHICH backend answered whenever it is not the one the fleet was launched on, on every such
  # tick and not only on the ones that refuse to exit. In the incident the header was the sole
  # visible trace that anything had moved — it stopped naming an agterm workspace and started
  # naming a tmux session — and nobody reads a header for a word that is normally constant.
  [ -n "$PINNED_ELSEWHERE" ] && \
    echo "⚠️ resolved \`$(shipyard_backend)\`, but this fleet was launched on \`$PINNED_ELSEWHERE\` — this table may be looking in the wrong place."
  echo
  echo "| slot | MR | term | session | MR state / stage | esc | ctx | last line |"
  echo "|------|----|------|---------|------------------|-----|-----|-----------|"
  for r in "${ROWS[@]}"; do echo "$r"; done
  echo
  # $TERMINAL, not the two counts it was computed from: they are also 0 when the backend could not
  # be asked, and printing "monitor stopped" there is the sentence the operator was left with while
  # two children went on working.
  if [ "$TERMINAL" = 1 ]; then
    echo "_nothing in flight (all merged/closed) — monitor stopped_"
  elif [ "$NOSIG_RC" != 0 ]; then
    echo "_cannot tell what is in flight — see below; the monitor keeps running_"
  else
    echo "_in flight: ${inflight}; open escalations: ${total_pend}_"
  fi
  if [ "$NOSIG_RC" != 0 ]; then
    echo
    no_signal_block "${NOSIG%%$TAB*}" "${NOSIG#*$TAB}"
  fi
  if [ "$GAP" != 0 ]; then
    echo
    echo "_supervision resumed after $((GAP/60)) min with nothing watching — every stall clock was"
    echo "restarted from now, because a figure measured across that gap is one this report cannot"
    echo "justify. If the fleet was paused on purpose, this line is the whole of the news. If it was"
    echo "not, causes include a machine that slept, a stopped monitor or one whose period is longer"
    echo "than the stall threshold, report runs that never stamped their tick (a crash, a failed"
    echo "write, a tick that found no slots), and a rewritten \`report-tick\` in the mailbox — which"
    echo "any child can do._"
  fi
  if [ "${#STALLED[@]}" -gt 0 ]; then
    # Split by shape — see "a stall is an EPISODE" above for the three shapes and the two constants.
    # Every stalled slot lands in exactly one of the two lists, so both headings together name the
    # same slots the single block used to.
    for x in "${STALLED[@]}"; do
      IFS='|' read -r _sl _mins _c n _ago nudge <<EOF
$x
EOF
      if [ "$n" -ge "$STALL_ESCALATE_AT" ] && [ -z "$nudge" ]; then STALL_UNANSWERED+=("$x")
      else STALL_PLAIN+=("$x"); fi
    done
  fi
  if [ "${#STALL_PLAIN[@]}" -gt 0 ]; then
    echo
    echo "### 🛑 STALLED — idle, nothing asked of you, and nothing moving"
    for x in "${STALL_PLAIN[@]}"; do
      IFS='|' read -r sl mins c n ago nudge <<EOF
$x
EOF
      if [ "$n" -gt 1 ]; then
        # The delta leads, because it is the only thing a later firing has to say. What was SENT is
        # the other half of it: "nudged and still not moving" is a different state from "untouched".
        if [ -n "$nudge" ]; then
          nat=${nudge%%$TAB*}; ndel=${nudge#*$TAB}
          sent="nudged at ${nat:11:5} UTC (${ndel}), and motionless again"
        else
          sent="nothing sent to it yet"
        fi
        echo "- \`$sl\` — STILL motionless, now ${mins} min (ctx $c); firing $n, first raised ${ago} min ago; $sent."
        echo "  Remedy unchanged — git first, then \`bash $DIR/shipyard-tell.sh $sl \"…\"\`, compaction only on ⚠️/🛑 ctx."
        echo "  The full steps were printed at its first firing and are SKILL.md Step 5. At firing $STALL_ESCALATE_AT with nothing sent, this becomes 🛑 STALL UNANSWERED."
        continue
      fi
      # NOT "a child does not idle this long on its own" any more. That sentence was this block's
      # stated justification and it was the one assumption that failed: a child idles exactly that
      # long when it cannot move, or when nobody asked it to. Both now leave before here, so what
      # this line may claim is what the classification actually ruled out — and no more, since the
      # reason could still be one the classifier has no shape for.
      echo "- \`$sl\` — motionless for ${mins} min (ctx $c), announcing no reason and at no stage that waits by design."
      stall_remedy "$sl"
    done
  fi
  if [ "${#STALL_UNANSWERED[@]}" -gt 0 ]; then
    echo
    echo "### 🛑 STALL UNANSWERED — raised again and again, and nothing has been sent"
    for x in "${STALL_UNANSWERED[@]}"; do
      IFS='|' read -r sl mins c n ago nudge <<EOF
$x
EOF
      if [ "$n" -gt "$STALL_ESCALATE_AT" ]; then
        echo "- \`$sl\` — STILL unanswered: motionless ${mins} min (ctx $c), firing $n, nothing sent since it was first raised ${ago} min ago."
        echo "  The remedy was re-printed when this heading first named it, and is SKILL.md Step 5."
        continue
      fi
      echo "- \`$sl\` — motionless for ${mins} min (ctx $c), raised $n times over ${ago} min, and NOTHING has been sent to it since the first."
      echo "  That is an alarm read and discounted. Act on it now, or record why not. The remedy again, in case the first copy is gone:"
      stall_remedy "$sl"
    done
  fi
  if [ "${#NOAGENT[@]}" -gt 0 ]; then
    echo
    echo "### 💀 NO AGENT — the terminal is up, the agent launched into it is not"
    i=0
    for x in "${NOAGENT[@]}"; do
      sl=${x%%|*}; c=${x#*|}
      IFS='|' read -r ep_full ep_n ep_min ep_at <<EOF
${NOAGENT_EP[$i]}
EOF
      i=$((i+1))
      # Later ticks of one episode: the delta leads, the remedy is named but not re-printed (#239).
      if [ "$ep_full" = 0 ]; then
        echo "- \`$sl\` — STILL no agent, first raised ${ep_min} min ago (at ${ep_at} UTC), tick $ep_n; ctx $c is its last figure."
        echo "  Remedy unchanged — git first, then recover it on the SAME worktree (SKILL.md, Step 5); tell and compact refuse it with exit 8."
        continue
      fi
      echo "- \`$sl\` — on both reads of this tick the backend reports a shell prompt, or a pane held open"
      echo "  after its command exited, where the agent was launched. ctx $c is its LAST figure: it will not move."
      echo "  Do NOT nudge or compact it — anything typed there goes to a shell, not to an agent, which is"
      echo "  why \`shipyard-tell.sh\` and \`shipyard-compact.sh\` refuse this slot with exit 8."
      echo "  1. GIT FIRST: \`git -C $ROOT/.claude/worktrees/ship-$sl log --oneline -5\` and \`git status\` — what it"
      echo "     produced before it went is usually more than its last notice said."
      echo "  2. THEN RECOVER IT the way a dead child is recovered (SKILL.md, Step 5): a fresh session on the"
      echo "     SAME worktree, with a written handoff. Do not tear the slot down — its work is not finished."
    done
  fi
  if [ "${#UNREADABLE[@]}" -gt 0 ]; then
    echo
    echo "### 🛑 UNREADABLE — the report cannot read the screen, and nothing has seen it move for longer than the stall threshold"
    for x in "${UNREADABLE[@]}"; do
      IFS='|' read -r sl mins tgt <<EOF
$x
EOF
      # QUOTED, because the operator is told to paste it: a tmux target is `<container>:<index>`, and
      # the container comes from a pin in the mailbox every child can write.
      if [ -n "$tgt" ]; then tgt=$(printf '%q' "$tgt"); else tgt="<target>"; fi
      # The same read drv_read performs, whole — on agterm that includes the jq step, without which
      # the command prints JSON and an empty `text` looks like an answer.
      case "$(shipyard_backend)" in
        agterm) cmd="agtermctl session text --target $tgt --json | jq -r '.result.text // \"\"'" ;;
        *)      cmd="tmux capture-pane -p -t $tgt" ;;
      esac
      echo "- \`$sl\` — its captures come back EMPTY, and nothing has seen it move for ${mins} min. What failed"
      echo "  is the BACKEND READ, not the child: this report has no motion verdict, so it cannot tell a working"
      echo "  child from a stuck one, and it will not raise STALLED on a screen it could not see."
      echo "  1. TRY THE READ YOURSELF: \`$cmd\`. If it prints the screen, the next tick"
      echo "     clears this; if it fails too, the terminal or the backend is what needs fixing."
      echo "  2. GIT SAYS WHAT IT PRODUCED meanwhile: \`git -C $ROOT/.claude/worktrees/ship-$sl log --oneline -5\`."
      echo "     Do not nudge it blind — a directive typed into a screen nobody can read cannot be confirmed."
    done
  fi
  # The two blocks the STALLED one used to swallow. Each is a slot that is motionless for a reason
  # it stated, so neither bypasses --only-changed: the class is in the signature, which makes the
  # state the news exactly once — on the tick it appears and on the tick it clears — instead of
  # once every ten minutes for as long as it lasts.
  if [ "${#WAITING[@]}" -gt 0 ]; then
    echo
    echo "### ⏳ WAITING — a stated, self-healing wait, not a stall"
    for x in "${WAITING[@]}"; do
      sl=${x%%|*}; rest=${x#*|}; cl=${rest%%|*}; rest=${rest#*|}; c=${rest%%|*}; act=${rest#*|}
      echo "- \`$sl\` — \`$cl\` (ctx $c). $act"
    done
  fi
  if [ "${#ATTENTION[@]}" -gt 0 ]; then
    echo
    echo "### 🙋 WAITING FOR YOU — a known cause, not a stall (do NOT compact)"
    for x in "${ATTENTION[@]}"; do
      sl=${x%%|*}; rest=${x#*|}; cl=${rest%%|*}; rest=${rest#*|}; c=${rest%%|*}; act=${rest#*|}
      echo "- \`$sl\` — \`$cl\` (ctx $c). $act"
    done
  fi
  # An unscalable ctx figure is NOT a healthy one, and the band alone is easy to miss in a wide
  # table — so it gets its own line. It means the report is holding a token count and no window it
  # can defend ASSERTING it against.
  #
  # THE TWO CAUSES TAKE DIFFERENT ACTS, so this block says which is which rather than printing
  # both remedies at every slot. An earlier draft did print both, on the stated grounds that the
  # operator's act was the same — it is not, and the half that does not apply is actively harmful:
  # for a figure whose window is merely unsettled, the size is already listed, so adding another
  # cannot clear it, and an extra entry BELOW the current smallest moves the boundary the guard
  # measures against. The row already distinguishes them (ctx_probe prints a bare count for one
  # and a `<=` bound for the other), so this block reads the same distinction off the display
  # rather than keeping a second copy of the rule.
  #
  # THE EXPLANATION IS PER CAUSE, THE SLOTS ARE A LIST, and that shape is load-bearing rather than
  # tidiness. `unknown` used to mean "past every listed window" — rare, a slot or two. It now also
  # covers every un-pinned child above the warn threshold, permanently for one whose window is the
  # smallest listed size, so a six-slot fleet under the earlier per-slot form printed six copies of
  # the same six lines on every tick. Output that repeats on the normal case is output the operator
  # learns to skip, which is the failure this whole change is about — so each paragraph is printed
  # once, with its slots named on one line.
  if [ "${#UNSCALED[@]}" -gt 0 ]; then
    bounded=""; pastlist=""
    for x in "${UNSCALED[@]}"; do
      sl=${x%%|*}; disp=${x#*|}
      case "$disp" in
        '<='*) bounded="$bounded \`$sl\` ($disp)" ;;
        *)     pastlist="$pastlist \`$sl\` ($disp)" ;;
      esac
    done
    echo
    echo "### ❓ ctx UNSCALED — a token count with no window to assert it against"
    echo "Do NOT read a missing percentage as healthy: these children may be at their ceiling or nowhere near it."
    if [ -n "$bounded" ]; then
      echo
      echo "**Bounded —$bounded**"
      echo "The figure is a BOUND, not a measurement: it is that fraction of the smallest window this"
      echo "report still considers possible, and less on any larger one it knows. It is NOT a"
      echo "guarantee the child is below it — a real window smaller than any size this report lists"
      echo "under-warns here, so a 150k child carrying 140k prints \`<=70%\` and is at 93%."
      echo "Name the window — \`SHIPYARD_CTX_WINDOW=<tokens>\` — to turn it into a real band, which"
      echo "also closes that gap. Adding a CTX_WINDOWS entry will NOT clear these; the size is"
      echo "already listed."
      echo "A bound that never resolves as the count climbs is itself the answer: that child's window"
      echo "IS the smallest size this report knows, and only the override will say so."
    fi
    if [ -n "$pastlist" ]; then
      echo
      echo "**Past every known window —$pastlist**"
      echo "The count exceeds every window this report knows of, so no percentage and no bound exist."
      echo "Add the size to CTX_WINDOWS in shipyard-ctx.sh if a new model has shipped, or name it"
      echo "with \`SHIPYARD_CTX_WINDOW=<tokens>\`."
    fi
  fi
  # What this tick TORE DOWN, and what it refused to. A destructive act the operator did not
  # ask for must never be inferable only from a row that quietly changed, so the first block
  # is printed whenever it is non-empty. The second exists because of what the automatic path
  # would otherwise COST in visibility: a slot it declines keeps its worktree AND, once its
  # terminal is gone, stops being enumerated — so without this block a refused worktree would
  # be quieter than it is today rather than louder. It carries the exact command.
  if [ "${#REAPED[@]}" -gt 0 ]; then
    echo
    echo "### 🧹 TORN DOWN — merged, finished, and gate clear"
    for x in "${REAPED[@]}"; do
      sl=${x%%|*}; rest=${x#*|}; mr=${rest%%|*}; rest=${rest#*|}; n=${rest%%|*}; drc=${rest#*|}
      echo "- \`$sl\` ($mr) — \`merged\` on $n consecutive ticks, ship's stage terminal, its terminal already gone,"
      echo "  and the content gate proved the branch's content is in the base branch. The worktree is gone."
      echo "  The BRANCH is untouched: \`git branch -D\` it when you are done with it (see SKILL.md on why not \`-d\`)."
      # A teardown that removed the slot and THEN failed its fleet-level bookkeeping is reported
      # as what it is. The slot is gone either way — the worktree test in autodown_consider
      # established that — but the lifecycle state it could not settle is the operator's to look at.
      #
      # Re-running down under THIS backend cannot settle it while another backend is pinned: its
      # cleanup reads that pin as `elsewhere` every time (#132). Down's own status-4 notice, which
      # says which pin it kept, is in the captured output this block drops, so the pins are read
      # again here and the remedy for that pin is printed in place. In place, not by pointing at the
      # NO SIGNAL block: that block prints only once nothing is in flight, so while another slot
      # runs it is not on screen.
      if [ "$drc" != 0 ]; then
        reap_pe=$(shipyard_backend_pinned_elsewhere 2>/dev/null) || reap_pe=""
        if [ -n "$reap_pe" ]; then
          echo "  NOTE: it exited $drc AFTER removing the slot. This mailbox also holds the $reap_pe pin, so re-running"
          echo "  \`shipyard-down.sh\` under $(shipyard_backend) cannot settle the fleet-level cleanup: it reads that pin every time."
          if shipyard_both_pinned; then
            shipyard_elsewhere_remedy | sed 's/^/  /'
          else
            # Not the shared remedy's single-pin branch: its first lines speak to a launch.
            echo "  Once that fleet has ended — \`SHIPYARD_BACKEND=$reap_pe bash $DIR/shipyard-report.sh\` lists no ship-* terminal"
            echo "  and prints no NO SIGNAL block — tear it down under SHIPYARD_BACKEND=$reap_pe, which clears that pin"
            echo "  (\`shipyard-down.sh <slot> ...\`; with no worktree left, any one slot name runs the same check)."
            echo "  A pin that survives that teardown was kept: do not remove it by hand, unless that report was empty and"
            echo "  down's only warning was that it could not stop a continuity watcher."
            echo "  If $reap_pe cannot answer at all (uninstalled, its app gone for good):"
            echo "    bash $DIR/shipyard-down.sh --unpin $reap_pe removes its pin only after two failed prechecks."
            echo "    It is an operator verb: a supervising agent asks the human before running it."
          fi
        else
          echo "  NOTE: it exited $drc AFTER removing the slot — its fleet-level cleanup (container pin, parent watchers) could not be verified. Re-run \`bash $DIR/shipyard-down.sh $sl\` once the backend is healthy to settle it."
        fi
      fi
    done
  fi
  # HELD is its own block, not a variant of the refusal below, because the remedy is the
  # opposite one: a refusal wants the operator to go and look at a worktree, this wants them to
  # answer a question — after which the slot tears itself down on the next tick with nothing
  # else to do. Silence was never an option here: skipping quietly is what made the slot
  # destroyable in the first place.
  if [ "${#REAP_HELD[@]}" -gt 0 ]; then
    echo
    echo "### ✋ HELD — finished and merged, but somebody is owed an answer"
    i=0
    for x in "${REAP_HELD[@]}"; do
      sl=${x%%|*}; rest=${x#*|}; n=${rest%%|*}; shown=${rest#*|}
      IFS='|' read -r ep_full ep_n ep_min ep_at <<EOF
${HELD_EP[$i]}
EOF
      i=$((i+1))
      # The same records still hold it: the short entry (#239). A changed set prints the full block below.
      if [ "$ep_full" = 0 ]; then
        echo "- \`$sl\` — STILL held by the same $n unsettled record(s), first raised ${ep_min} min ago (at ${ep_at} UTC), tick $ep_n. Nothing was removed."
        if [ "$shown" = "$n" ]; then
          echo "  Answer it — the escalation block below carries the command; it then tears itself down on the next tick."
        else
          echo "  $shown of those are readable escalations; repair or remove the rest by hand (#197) — \`ls $MAILBOX_DIR/$sl-*.json\`."
        fi
        continue
      fi
      echo "- \`$sl\` — merged, finished and otherwise ready; its teardown is HELD by $n unsettled record(s) in $MAILBOX_DIR:"
      # NAME THE FILES. Without this the block's only remedy was "answer it", which is false for
      # exactly the records the hold was widened to catch: `shipyard-answer.sh` cannot write an
      # unparseable one (jq fails on the same bytes), and the escalation block below used to skip
      # it outright. That combination was an unclearable hold announced by two instructions that
      # cannot be followed — measured — and naming the path is what makes it clearable. The
      # escalation block now lists such a record as unreadable (#197), but still cannot offer a
      # reply for it, so the remedy here stays the file.
      # `while read`, not `for … in $( )`: the lines carry spaces (the path plus a parenthesised
      # reason), and word-splitting turned each one into a column of fragments.
      slot_unsettled_files "$sl" | while IFS= read -r hf; do echo "    $hf"; done
      if [ "$shown" = "$n" ]; then
        echo "  Answer it — the escalation block below carries the command."
        echo "  It then tears itself down on the next tick."
      else
        # The counts differ, so at least one record is unreadable. Say that, rather than the
        # blanket sentence an earlier version printed even when the two agreed.
        echo "  $shown of those are readable escalations; the rest are not."
        echo "  A record this report cannot parse is listed as unreadable in the escalation block below"
        echo "  and cannot be answered — look at the file named above and repair or remove it (#197)."
      fi
      echo "  Nothing was removed. Tearing it down by hand first destroys the session that asked, and"
      echo "  the reply then reports success to a child that is no longer there."
    done
  fi
  # 🏁 FINISHED (#355): every teardown lock passed except that the terminal is still up. The remedy
  # is the ordinary teardown, and running it is the PARENT's job on the tick it reads this (SKILL.md
  # Step 6), not something left for a human to notice. `done` means the child said it is finished,
  # so the command is given flat; `ready-to-merge` means the forge merged but the child has not yet
  # recorded `done`, so the parent looks at the terminal first — the child may be mid-turn on the
  # merge it has just seen.
  if [ "${#REAP_LIVE[@]}" -gt 0 ]; then
    echo
    echo "### 🏁 FINISHED — merged, terminal still up; close it"
    i=0
    for x in "${REAP_LIVE[@]}"; do
      sl=${x%%|*}; rest=${x#*|}; st=${rest%%|*}; rest=${rest#*|}; n=${rest%%|*}; held=${rest#*|}
      IFS='|' read -r ep_full ep_n ep_min ep_at <<EOF
${LIVE_EP[$i]}
EOF
      i=$((i+1))
      if [ "$held" != 0 ]; then
        # Named, never dropped, and no command: closing it now would strand whatever the record is.
        echo "- \`$sl\` — merged and finished (\`$st\`), terminal still up, but $held unsettled record(s) hold it:"
        slot_unsettled_files "$sl" | while IFS= read -r hf; do echo "    $hf"; done
        echo "  Answer or clear them first (the escalation block shows the ones it can); then it is listed here to close."
        continue
      fi
      if [ "$ep_full" = 0 ]; then
        echo "- \`$sl\` — STILL up (\`$st\`), first raised ${ep_min} min ago (at ${ep_at} UTC), tick $ep_n:"
        [ "$st" = done ] || echo "  look at its terminal first; tear it down only if it is idle:"
        echo "    bash $DIR/shipyard-down.sh $sl"
        continue
      fi
      if [ "$st" = done ]; then
        echo "- \`$sl\` — merged on $n consecutive ticks and ship recorded \`done\`, but its terminal is still up"
        echo "  (the child closes it itself through shipyard-finish.sh; it did not). Tear it down now:"
      else
        echo "- \`$sl\` — merged on $n consecutive ticks, ship's stage is \`$st\`, and its terminal is still up."
        echo "  Look at its terminal first: if it is idle, tear it down now; if it is mid-turn, leave it:"
      fi
      echo "    bash $DIR/shipyard-down.sh $sl"
    done
  fi
  if [ "${#REAP_REFUSED[@]}" -gt 0 ]; then
    echo
    echo "### ✋ AWAITING REMOVAL — finished work whose teardown was refused"
    i=0
    for x in "${REAP_REFUSED[@]}"; do
      sl=${x%%|*}; why=${x#*|}
      IFS='|' read -r ep_full ep_n ep_min ep_at <<EOF
${REFUSED_EP[$i]}
EOF
      i=$((i+1))
      # Refused again for the same reason: the short entry, still carrying the command (#239). A new reason
      # prints the full block below.
      if [ "$ep_full" = 0 ]; then
        echo "- \`$sl\` — STILL refused for the same reason, first raised ${ep_min} min ago (at ${ep_at} UTC), tick $ep_n. NOTHING was removed; to do it yourself:"
        echo "    bash $DIR/shipyard-down.sh $sl"
        continue
      fi
      echo "- \`$sl\` — merged and finished, but the teardown refused:"
      printf '%s\n' "$why" | sed 's/^/    /'
      echo "  NOTHING was removed. This is re-tried every tick; to do it yourself once you have looked:"
      echo "    bash $DIR/shipyard-down.sh $sl"
    done
  fi
  bash "$DIR/shipyard-escalations.sh" 2>/dev/null
} | cat

# An unanswered escalation also keeps the loop alive — never exit on a live question.
[ "$TERMINAL" = 1 ] && exit 0 || exit 1
