---
name: shipyard
description: "shipyard: run the repo's shipit skill in background terminals (agterm sessions when available, tmux windows otherwise) and supervise them. Use when changes should each be driven end to end by a background agent matching the parent runtime (Codex launches Codex; Claude launches Claude; SHIPYARD_AGENT=agy launches Antigravity's agy), with status and escalation monitoring. Requires a shipit skill in the repo; it launches nothing else."
---

# shipyard: run shipit in background terminals, monitor it, answer its escalations

A shipyard is where many ships are built at once. This skill runs the repo's own
**shipit** skill on your work, one change at a time in parallel: every change gets its
own terminal and its own git worktree, a background monitor posts a markdown status table
every 10 minutes and stops itself once everything is merged/closed, and — because
there is no human inside a child terminal — the child escalates every question and
every architectural decision **up to this session**, waits for your answer, and only
then acts on it.

**`shipyard` launches exactly one thing: the shipit skill.** It is not a pipeline of its own and it
knows nothing about the stages - `$shipit` in Codex or `/shipit` in Claude and agy owns all of them and takes a free-text idea, a
`#N` issue, or an MR/PR number as its argument. `shipyard` only starts it, watches it, and
carries its questions to you. The repo must provide that skill; if it does not, `shipyard`
has nothing to run. In Claude Code that dependency is declared in this plugin's manifest
(`"dependencies": ["shipit"]`), so the CLI resolves it; Codex has no equivalent field, so
there the requirement lives in prose only.

Skill arguments (use `$shipyard` in Codex and `/shipyard` in Claude):
* `shipyard 108 104` - continue existing MRs/PRs by number;
* `shipyard "#42"` - start from an existing issue;
* `shipyard "add X to Y"` - a brand-new change from a free-text idea, handed to shipit as-is;
* `shipyard 108 no-merge` - extra shipit flags (`no-merge`, `merge`, `effort <level>`) go through verbatim:
  they are your words to shipit, and shipyard adds none of its own;
* `shipyard` - no arguments: monitor-only over the ship terminals that already exist (Step 0).

Run it from the **main worktree** of a git repo.

## Backends: auto → agterm, else tmux

A child needs a terminal the parent can read from and type into. Two provide that, and
everything in this skill goes through one abstraction (`shipyard-backend.sh`), so a slot
behaves identically on either:

| | agterm (preferred by `auto`) | tmux (fallback) |
|---|---|---|
| container | **your own workspace** | session `<repo>` |
| a child | session `ship-<slot>`, a **companion** of your session | window `ship-<slot>` |
| worktree | `.claude/worktrees/ship-<slot>` | same |
| addressed by | session UUID | `<session>:<index>` |
| sidebar glyph | yes — `active`/`blocked`/`completed` | none |

Select with `SHIPYARD_BACKEND=agterm|tmux|auto`. The default is **`auto`**: agterm whenever an
agterm app is answering its control socket, else tmux. When **neither** is available `shipyard`
stops with an error naming both — it has no third way to reach a child, and a skill that
"starts" work it cannot see or type into is worse than one that refuses. A misspelled
`SHIPYARD_BACKEND` gets its own error rather than the not-installed one.

### Where children land

Children go **beside the work**: each is an agterm **companion** of the session the parent
watcher runs in (`session new --parent`), so the fleet nests under that session in the sidebar,
inside your own workspace, instead of filling a workspace of its own. A child that starts a
sibling never offers its own session as the parent (every session the driver launches carries
`DRV_SPAWNED=1`): the sibling goes under the fleet's pinned parent, beside the child, or top-level
when there is none.

**Closing the watcher's session closes every child under it.** agterm ends a parent's companions
with it (measured: one `session close` reported both closed). Nothing durable goes with them —
worktrees, branches and each child's agent history stay — and a resume of each slot brings it
back, but the terminals and anything unsubmitted in them are gone. Keep that session open while
the fleet runs. The shared driver's close refuses a session that has companions and names them,
so tearing down a child or a seat never takes others with it; `shipyard-down.sh` then refuses that
slot — `--force` does not override it, since the agent is still running — until those are closed.
Anything that closes a parent outside that close — you, an agent calling `agtermctl` directly —
takes its companions with it.

The parent is the watcher's own session (`AGTERM_SESSION_ID`) at the first launch, and it is
**pinned** in `<mailbox>/parent-agterm` beside the container pin, so every later child of the
fleet nests under the same session even when it is launched from somewhere else. The mailbox is
writable by the children, so the session to keep open is whichever one that file names — any live
session in the container can be put there. A pinned parent
counts only while it is a live session in the container; with no usable parent — outside agterm,
or the caller sitting in another workspace — a child is launched top-level in the container
workspace, as before companions existed.

The container is still a workspace name, and resolution order, first hit wins:

1. `SHIPYARD_WORKSPACE` (agterm) / `SHIPYARD_SESSION` (tmux) — an explicit override;
2. the name **pinned** at the first launch, in `<mailbox>/container-<backend>`;
3. freshly derived — the parent's own workspace, or `<repo>` when there is no agterm around
   (a plain shell, cron, another terminal). tmux is always `<repo>`, unchanged, so ship windows
   keep sharing one session with your own.

A fleet launched before companions existed is pinned to a `<workspace>-ai` workspace and keeps it
until its last slot is torn down; the next fleet lands as companions.

**Step 2 is the load-bearing one.** The derived name depends on *where the caller was
sitting*, so re-deriving it later — a report run from another workspace, a script run from
inside a child — would name a different container and honestly report that it holds no
children. That is the worst thing a monitor can do, so the name is written down at the
first launch and every later script reads it. `shipyard-down.sh` erases the pin once the last
child is gone — **the pin of the backend it resolved**, and only that one, since proving one
container empty says nothing about the other, plus the parent pin on agterm — so the next run
picks a fresh workspace and parent; to repoint sooner, delete `<mailbox>/container-<backend>`
(and `<mailbox>/parent-agterm`) or pass `SHIPYARD_WORKSPACE`.

The pin's *name* is also read as evidence by the status report (see Step 2's corroboration), so
deleting one by hand switches off the half of that check which notices the backend moving under
you. That is the trade the escape hatch buys.

A caveat that comes with reading the environment: `AGTERM_*` is inherited by every
descendant, long-lived daemons included. A launch driven from a process that some *other*
session started resolves that session's workspace. The pin means you find out once, at
launch, in the line it prints — not three hours later.

On agterm you also get a state glyph per child in the sidebar. Each report tick paints
it (`blocked` + blink = it is waiting on YOU, `completed` = merged/closed/ready-to-merge,
`active` otherwise) and the child's protocol tells it to keep its own glyph current, so
the board is readable at a glance without the table.

**Do not call `agtermctl` or `tmux` directly from this skill's flow.** Every script
here goes through `shipyard-backend.sh`; reaching around it is how one backend silently stops
being supported.

## Child runtime and identity

`SHIPYARD_AGENT=auto|codex|claude|agy` controls the child runtime. `auto` is the
default: a Codex parent launches Codex and a Claude parent launches Claude. In a plain
shell, auto uses the only installed agent, preferring Claude when both are present for
backward compatibility. Set the variable explicitly when a shell has no parent-agent identity.
`auto` never picks `agy`; an agy child is always `SHIPYARD_AGENT=agy`.

### An `agy` child, and what it does without

`agy` (the Antigravity CLI) is admitted with every per-kind path either given an arm or degraded on
purpose, each from a capture of agy 1.2.13 rather than by analogy with the other two:

* **Launch.** A pre-created worktree (as for Codex) and a `cd` into it, because agy has no
  working-directory flag; `--dangerously-skip-permissions`, its only unattended mode; and the goal
  `/shipit <target>` with the protocol's TEXT fused into the same `-i` argument, because agy has no
  system-prompt flag. No `--effort`, as for Codex.
* **The `shipit` skill must be where agy looks**: `<repo>/.agents/skills/shipit/`,
  `~/.gemini/antigravity-cli/skills/shipit/` or `~/.gemini/skills/shipit/`. The launch refuses when none
  holds a `SKILL.md`. In `-i`, agy's client does not expand `/shipit` itself; the agent resolves it
  by reading that `SKILL.md`, which it did in the captures.
* **Trust prompt — needs you once per child.** agy asks whether to trust every directory it has
  not seen, by exact path, and every child worktree is new. The flag does not answer it and
  shipyard does not either, so the launch line says where to answer it. Until you do, the child
  sits at that prompt.
* **Environment.** Nothing is propagated (agy reads no config-dir variable); the scrub list applies
  as for every kind.
* **ctx column: always `—`.** agy's footer carries no session figure and its transcript is not
  JSON; the per-turn `Thought for …, N tokens` lines it renders are not a session total, so the
  pane fallback is not used either.
* **Stall classifier: no capacity-banner exemption.** `adp_wait_anchored agy` is no — no agy pane
  with a banner has been captured — so a motionless agy child falls through to the stall clock.
  `finished` and `needs you` still apply; they come from shipit's state, not the pane.
* **`shipyard-tell.sh`: never confirms.** agy's footer reads `esc to cancel` mid-turn and in an
  open slash menu alike, and it renders no queued hint, so a send always ends `unconfirmed` (exit
  6) with a line saying why. Look at the pane instead.
* **`shipyard-compact.sh`: refused (exit 9).** agy has no `/compact`.

**A child does not inherit this session's environment.** agterm spawns it from the app
(the GUI environment) and tmux spawns it from a server whose environment was frozen
whenever that server happened to start. Either way, nothing you have set here reaches it
by itself, and the child's login profile then supplies whatever value it likes.

That matters for variables which select the agent's config directory and therefore its
skills, settings and memory: `CODEX_HOME` for Codex, or `CLAUDE_HOME` /
`CLAUDE_CONFIG_DIR` for Claude (agy has none). A parent using a non-default config directory whose
child falls back to the profile default can start with different skills and do the wrong work.

So `shipyard-launch.sh` writes a **launcher script** and re-asserts those variables inside it,
*after* the login profile has run:

* propagated (only when set here): `CODEX_HOME` for Codex, or `CLAUDE_HOME`
  and `CLAUDE_CONFIG_DIR` for Claude, and nothing for agy. `SHIPYARD_ENV_PASS` replaces the
  runtime default rather than adding to it;
* scrubbed always: `CLAUDECODE`, `CLAUDE_CODE_ENTRYPOINT`, `CLAUDE_CODE_SESSION_ID`,
  `CLAUDE_CODE_CHILD_SESSION`, `CLAUDE_PID`, `CLAUDE_CODE_MESSAGING_SOCKET`,
  `CLAUDE_CODE_MESSAGING_TOKEN`, `CLAUDE_EFFORT`, `CODEX_SESSION_ID`,
  `CODEX_THREAD_ID`, `ANTIGRAVITY_CONVERSATION_ID`, `ANTIGRAVITY_TRAJECTORY_ID`,
  `ANTIGRAVITY_CSRF_TOKEN`, `ANTIGRAVITY_LS_ADDRESS`, `SHIPYARD_SLOT` - these are *this* session's
  identity, and handing a child the parent's messaging socket points it at the parent's
  own IPC channel.

Launch prints the selected agent and propagated set and records
it in `<mailbox>/launch-<slot>.json`. **Read that line.** If a child is behaving as if it
has the wrong skills, the answer is usually there — and if a value drifted after launch
(you changed config dirs mid-flight), the fix is to re-launch the slot, not to patch the
running child: the variable was read at startup.

`SHIPYARD_BACKEND=tmux` additionally scrubs `AGTERM_*` before the tmux server is born. A server
started from inside an agterm session captures those and hands them to every process it
ever spawns, so a child's status hook would report against whichever session happened to
start tmux.

**Review depth, battery size and reasoning effort are shipit's decisions, not shipyard's.** The
launcher does not know what a change is; shipit does, once its discovery step has run, and it sizes
its own effort and its own review battery from the substance of the diff. So a Claude child is
launched with **no `--effort` flag** — the runtime's default applies and shipit chooses for itself —
and nothing in this skill sets, defaults or recommends a level. It used to be `--effort max` for
every child, which was the launcher deciding, for every change, that the child should think at
maximum on every step.

`SHIPYARD_EFFORT` (`low`, `medium`, `high`, `xhigh`, `max`) is an operator's explicit override and
nothing more. It is read at launch, printed on the launch line as `effort: <level>
(SHIPYARD_EFFORT)` — `effort: runtime default (ship decides)` when it is unset — and recorded in
`<mailbox>/launch-<slot>.json`. An unusable value is not corrected to a level shipyard picked: it
means no flag, and says so on stderr. A Codex or agy child gets no `--effort` from shipyard at all, so
with the override set the line reads `effort: runtime default (ship decides;
SHIPYARD_EFFORT=<level> is not passed to a codex child)` rather than recording a level the child
was never given. The `shipit` flags you type (`effort <level>` among them) go through verbatim because
they are your words, not shipyard's.

## A slot

A **slot** is the key of a terminal + worktree. For an existing MR/PR/issue it is the
number (`108`, `!108`, `#42`, or a URL — all collapse to the number, and the `#`/`pr`
marker is preserved because a bare number is ambiguous to a GitHub-native `/shipit`). For
a new change from free text it is a slug of that text, cut to 28 chars (Cyrillic
collapses away, so the slug can end up short — that is fine, it is only a name). A
duplicate numeric slot is refused (two Claudes in one worktree collide); a duplicate
text slot gets a `-2` suffix.

## Step 0. `/shipyard` with no arguments — supervise what is already running

`shipit` has no "inbox" (work comes from a human, not from the forge), so the no-argument
mode launches nothing: `bash <SKILL>/shipyard-report.sh` with no arguments finds every
`ship-*` terminal in the container by itself. Then go to Step 2 (same monitor, no slot
list in the command).

**It is not read-only, and this section used to say it was.** Discovery mode reaches the same
per-slot code a named run does, teardown included (Step 6). Discovery mode lists every slot with a
live terminal, **and every worktree whose shipit stage is terminal (`done` or `ready-to-merge`) and
whose terminal is gone** — the shape a finished child leaves now that it closes its own terminal
(#355). Those are torn down exactly as a named run would, and while one waits for its next merged
tick the run counts it in flight, so the loop does not stop before it. A worktree in any other
stage with no terminal — a crashed child's — is not swept in: it needs a named run
(`shipyard-report.sh <slot>`) or `shipyard-down.sh <slot>`, and `shipyard-down.sh --list` shows it. What discovery mode always does is
write, and the paragraph below says what. `SHIPYARD_AUTODOWN=0` removes the teardown.

It does NOT make a run inert, and the first draft of this very paragraph claimed it did. With the
teardown off the report still writes its mailbox bookkeeping files — including **truncating**
`report-merged`, which with the teardown OFF resets *every* slot's consecutive-merged count, and
with it on resets the counts of the slots that run did not visit — repaints each child's sidebar
glyph, closes pending notices through its escalation tail, and re-arms the Codex parent continuity
watcher. Run it ad hoc beside a live monitor and you delay that monitor's teardowns by a tick and
consume any notice raised since its last one.

## Step 1. Launch (with dedup)

For each target in the arguments:

```bash
bash <SKILL>/shipyard-launch.sh <number | "#42" | "idea text"> [shipit flags...]
```

The script checks we are in a git repo and not in `$HOME`, computes the slot, writes the
escalation protocol and the launcher for that child, creates the container if missing,
and prints `SLOT:<slot>` as its last line — **record the slots, the report needs them**
(for free text the slot is not your argument, and a repeat launch may have suffixed it).

Exit codes: `0` started, `3` a terminal for that numeric slot already exists (do not
start a duplicate — look inside with the command the error prints), `1`/`2`
environment/argument error — `2` includes a slot name `shipyard_slot_check` refuses (the
rule and its length limit are stated at that function in `shipyard-backend.sh`: letters,
digits, `-` and `_`, starting with a letter or a digit, and short enough that the worktree
name stays within the agent's limit), `4` the admission gate refused on the concurrency cap,
`5` the admission gate refused on memory pressure, `6` the admission gate could not count the
live slots,
`7` the backend could not say whether the slot is already taken (it did not answer, or this
process resolved a different backend from the one the fleet was launched on). `6` and `7`
are "cannot tell", not "full": fix what the message names and re-run — never
`SHIPYARD_FORCE=1` past a `7`, which that knob does not override.

**One mailbox runs one backend at a time.** A launch that resolves a backend other than the one
the fleet's container pin names is refused (`7`, or `6` from the admission gate), whether it got
there through `SHIPYARD_BACKEND=auto` or by asking for the other backend explicitly: the pins cannot
tell two live fleets from one fleet and a failed probe, and a second pin would leave nothing to
say which of the two is stale. The refusal prints what to do, including the order for clearing a
pin whose fleet has ended: confirm with `shipyard-report.sh` under the pinned backend that it
lists no `ship-*` terminal and prints no `NO SIGNAL` block (`shipyard-down.sh --list` shows
worktrees, not terminals), then tear down under that backend, which clears the pin once it has
proven the fleet empty. A pin that survives the teardown was **kept** — the fleet could not be
verified, or a slot remains — and is never removed by hand. The refusal names two ways past that:
removing it by hand after a teardown whose only warning was a continuity watcher it could not stop,
and `shipyard-down.sh --unpin` when the pinned backend cannot answer at all (below), which an agent
runs only on the human's go-ahead. Never remove a pin while its fleet may be live. A dry run writes
no pin.

**Both backends pinned is refused too** (#132): one of the two is stale and nothing on disk says
which, so the report prints `NO SIGNAL` under either backend and the order above cannot complete.
The refusal then prints its own order instead (`shipyard_elsewhere_remedy`): under the backend you
believe stale, the report must list no `ship-*` terminal, and `shipyard-down.sh` under it clears
**that backend's pin alone** once it has answered with no slot and no launch record on it points at
another container still holding one — the other pin, every watcher and
the container are left, and down says so in a notice (its last-slot cleanup's status 4).

**When the pinned backend cannot answer at all** (#132) — the app uninstalled, the tmux binary gone
— neither order above can run, because both ask that backend first. `shipyard-down.sh --unpin
<agterm|tmux>` is the way out: it removes that backend's pin (on agterm, the parent pin with it)
**only** when the backend fails its
precheck (`shipyard_backend_check`) on two reads `SHIPYARD_MOTION_INTERVAL` apart, and refuses,
pointing back at the order above, when it answers. Its evidence is the running shell's own
environment, never the mailbox. It prints what it removed and a warning: a fleet on a backend this
shell cannot reach is also one shipyard cannot see, so a backend still alive from another shell
(another `PATH` or `AGTERM_SOCKET`) loses its pin to this verb — check by hand first. **Nothing
automatic calls it, and a supervising agent runs it only on the human's go-ahead.**

**The admission gate — refuse a launch this machine cannot take.** Before it creates any
worktree or terminal, `shipyard-launch.sh` runs two cheap checks, because an uncapped fleet
once drove a 16 GB machine into swap until macOS recycled the whole GUI session:

* **Concurrency cap.** It counts the live `ship-*` slots and refuses (exit `4`) when that
  count is at or above `SHIPYARD_MAX_SLOTS`. The default is **2**, sized conservatively for a
  ~16 GB machine — raise it on a bigger box. A count it cannot take — the backend did not
  answer, or answered about a different backend from the fleet's — refuses too (exit `6`),
  whatever the cap: an empty answer there is not an empty fleet.
* **Memory-pressure floor (macOS).** It reads the system-wide free-memory percentage from
  `memory_pressure` and refuses (exit `5`) when it is below `SHIPYARD_MEM_MIN_FREE_PCT`
  (default **10**). Where `memory_pressure` is unavailable (non-macOS, or no reading) this
  gate degrades to a no-op — it never hard-fails a launch on a platform where it cannot run.

Each refusal is actionable: it names which gate blocked, the current value versus the limit,
and the env var to override it. An unusable value for either knob — empty, non-numeric, or
absurdly long — falls back to its default, so a mistyped override hardens the gate rather than
silently disabling it. There is no daemon, queue or state store — just this gate in the
existing launch path.

What it launches:

```bash
# From a Codex parent:
codex --approve-for-me -C .claude/worktrees/ship-<slot> \
  'Read <protocol>; then invoke $shipit <target> [flags]'

# From a Claude parent (no --effort: that is shipit's to choose; `--effort <level>` appears
# only when SHIPYARD_EFFORT names one):
claude -w ship-<slot> -n ship-<slot> --permission-mode auto \
  --remote-control ship-<slot> --append-system-prompt "$(cat <mailbox>/protocol-<slot>.md)" \
  '/shipit <target> [flags]'

# SHIPYARD_AGENT=agy (never auto): no -C flag, so a cd; the protocol text rides in the goal.
cd .claude/worktrees/ship-<slot> || exit 1
agy --dangerously-skip-permissions \
  -i '/shipit <target> [flags]

'"$(cat <mailbox>/protocol-<slot>.md)"
```

**Automatic approval review is deliberate, and it is the child's whole risk posture.** A
background session that stops to ask permission is a background session that sits idle until
someone notices, so Codex uses `--approve-for-me`, Claude uses
`--permission-mode auto` and agy `--dangerously-skip-permissions` (its only unattended mode, and
it approves everything — agy has no reviewer between the agent and the tool). The child works in a worktree of the repo
and pushes to the forge with no human in its terminal. What makes that acceptable is the
pairing — `/shipit` escalates anything risky or irreversible rather than deciding, and the
parent watcher is the human it escalates to. Launching children and then not reading their
escalations removes the only judgement in the loop. Say this out loud to anyone you set this
up for; it is the one property of the skill that is not recoverable after the fact.

`SHIPYARD_DRY=1` prints the slot, the protocol path, the propagated env, the admission-gate
decision and the whole launcher without starting anything — use it when you are unsure what a
child will get. The gate decision is reported but not enforced in a dry run, so you can see
what it would do before a real launch.

**Codex parent continuity starts automatically on the agterm path.** Once the first child is
live, `shipyard-launch.sh` starts one idempotent `shipyard-continuity.sh` watcher for the Codex
parent session, independently of any child-runtime override. A root model-capacity banner gets
a single `resume`, followed eight seconds later by
`/goal resume`; a changed banner, increased banner count, or observed intervening turn re-arms
the sequence. The agterm text response has no terminal cursor or generation, so a byte-identical
scrollback replacement that happens wholly between polls is indistinguishable from the already
handled screen and is conservatively not replayed. Root ordering is
load-bearing: indented tool output cannot trigger it, while Codex service lines and stale
`Working` scrollback after the banner do not falsely prove that the interrupted turn resumed.
The watcher may queue `/goal resume` as steering while the parent turn is active; recent activity
elsewhere in the agterm window does not make it wait for the turn to become idle. It checks that
the live prompt is empty immediately before typing, then re-reads the prompt and user-activity
clock before sending Return as a separate terminal action. Activity delays Return, a mismatch
blocks it without erasing input, and a failed Return is retried only while the exact watcher-owned
text remains.

This is best-effort draft protection, not an atomic guarantee. The current agterm control API
offers separate read, text, and Return requests but no conditional insert or submit. A user
keystroke can therefore land after an empty or exact-prompt check and before its following write;
in that narrow race the inputs can concatenate, and the combined line can be altered or submitted.
An existing draft is still a hard veto, and the late checks minimize the exposed window. This guard
is for a Codex parent in agterm; Claude parents and the tmux backend are deliberate no-ops.

### Codex `/goal` integration

When shipyard runs inside an existing Codex goal, the goal remains the parent session's
authority. Do not create, replace, narrow, complete, or block a goal merely because shipyard
started or one child changed state. Treat every child as work toward the existing objective,
and let the parent perform the goal's own completion or blocked audit after all relevant slots
and external gates have reached authoritative terminal states.

The agterm continuity watcher is the execution bridge for that existing goal. It submits the
draft-safe `/goal resume` steering described above when Codex reports the goal paused. A
`Goal stalled` marker is the visible state of an explicitly blocked goal and is never resumed
automatically, except when the watcher already owns the short post-capacity handoff. Immediately
before the parent calls `update_goal` with `blocked`, stop the status monitor and then run
`shipyard_continuity_stop_all` from the sourced `shipyard-lib.sh`. Both are needed, because every
report tick re-ensures the watcher (below), so a monitor left running restarts it within one
interval. A blocked goal must stay blocked until the user explicitly resumes it, and the monitor
is re-armed only after that.
Codex starts it as the foreground process of a dedicated, unselected agterm session beside the
parent; the session closes when last-slot cleanup stops the watcher. This avoids relying on a
detached tool descendant, which the Codex runtime reaps when the tool call ends. Each
`shipyard-report.sh` status tick idempotently ensures the watcher again, so losing the watcher
process while children remain active does not silently strand the goal. This integration is
Codex-only: Claude parents and every tmux run neither inspect nor steer goal state.

**Watcher owner and lifetime.** The continuity watcher is reaped, never left reparented to
launchd. On the default agterm path it runs as the foreground process of that dedicated agterm
session, so it dies when the session is torn down — by last-slot cleanup, or with agterm itself —
and **that is the production owner-death guarantee**. A second, detached launch mode exists
(`_SHIPYARD_CONTINUITY_LAUNCH_MODE=nohup`); by default it behaves as it always has — detached,
outliving its transient launcher, ended by an explicit `stop` or by the parent session going
authoritatively absent. That detached mode can additionally be bound to a live owner with
`_SHIPYARD_CONTINUITY_OWNER_HOLD=1`: the owner holds the write end of a canary pipe, the watcher
inherits the read end in its own process group and reaps itself the instant that end closes — the
owner's death for any reason, SIGKILL included — detected purely as EOF, with no `$PPID`/`kill -0`
on the parent (both read a reparented process as alive). Only a caller that stays alive for the
watcher's intended life may arm this, and shipyard's own launchers are transient tool calls that
never do — so **no production path holds that write end today**. The canary hardens the detached
mode for a caller that can (a future long-lived supervisor, or the test suite); the agterm path
remains the guarantee that ships.

The primary path for anything needing a human is the escalation mailbox (Step 3);
`shipyard-tell.sh` (Step 4) is the way back when the child did not ask. `--remote-control` is
left on as a manual escape hatch for a human at another client — it has no send-side CLI,
so do not plan on driving it from here.

## Step 2. Monitor every 10 minutes

`<SKILL>/shipyard-report.sh [<slot> ...]` builds the report:
* running-vs-idle from a snapshot DIFF (two captures `SHIPYARD_MOTION_INTERVAL` apart — its
  default is set where `shipyard-report.sh` reads it), not spinner glyphs;
* the MR/PR number of a slot is read from `.pipeline-state/*.json` inside the worktree, and
  when that file cannot answer — a child that has not written one — from the **forge**, by the
  slot worktree's own branch; only when neither can answer does the column say `no MR yet`. The
  one slot that skips the forge is a numeric GitLab one, where the slot already IS the iid;
  a numeric GitHub slot is an issue number, so it goes through both sources like any other.
  The forge's answer counts only when it is tied to the worktree's own history and, for a merged
  or closed one, to a merge or close no earlier than the slot's launch record; one that fails
  reads `!N?` — the number the forge names for that branch, **unverified**, with `no MR yet` as
  its state. Nothing decides on it (not the state, the slot graph or a teardown), so a head moved
  on the forge and never pulled shows its number without it ever painting a live child finished.
  A slot relaunched after its own PR merged — a Step 5 recovery included — reads its old PR that
  way too unless its state file carries the number, and stays in flight rather than finished.
  The stage column gets no such fallback: no forge knows whether a child is at `apply` or
  `impl-review`, so a `—` there means the child has not recorded a stage, and `shipit` §2.8 is
  what makes it do so;
* `MR state / stage` — forge state plus shipit's own pipeline stage;
* `esc` — open escalations for that slot, and the full escalation block is appended
  under the table. `❓ N` beside or instead of the count is N of the slot's mailbox records that
  cannot be read at all — a truncated or non-JSON file. It is not a pending question (nothing can be
  said about its kind), and the escalation block names each such file as `❓ unreadable record`:
  a child may be waiting on it, and no answer can be written into it, so look at the file and repair
  or remove it (#197);
* on agterm, it also repaints each child's sidebar glyph (its completed/active verdict comes
  from the declared slot graph — see below);
* **and it TEARS DOWN a slot that is finished** — merged on consecutive ticks, shipit's stage
  terminal, its terminal already gone (a finished child closes its own), and clear through
  `shipyard-down.sh`'s own content gate. That removes the worktree, so arming this loop arms that.
  A live terminal is never torn down by it: a finished slot whose terminal is still up is named in
  `🏁 FINISHED`, and **running that block's command is your job, on the tick you read it**. An
  open escalation holds it, and anything it declines is named in its own block with the exact
  command. Step 6 has every lock and the reasoning; `SHIPYARD_AUTODOWN=0` turns it off;
* whole report in one block → Monitor batches it into one notification;
* exit 0 = nothing in flight **and** no open escalation → stop the loop; exit 1 = work
  is still open, **or this run could not tell**. Those two share an exit code deliberately: the
  loop's only decision is whether to keep watching, and the answer to "I do not know" is the same
  as the answer to "yes".

Each slot's **supervision phase** — `launched → in-review → concluded → done` — is a declared graph
(`shipyard-slot-graph.sh`) that the shared flow guard (`flow.sh`, vendored from `shared/flow/flow.sh`)
evaluates in its session-less `flow_phase` authority mode, exactly as council reads its room phase
(FLOW-03). That one authority decides the completed/active glyph and whether a live slot still counts
as in flight; the escalation and stall overlays above still take precedence over it. shipyard
MONITORS an autonomous child, so it reads the graph as an authority — it never drives the child
through it.

Arm the status monitor (`Monitor`, `persistent: true`), substituting the slots:

```bash
SCRIPT=<SKILL>/shipyard-report.sh
while true; do
  bash "$SCRIPT" --only-changed <slot> [<slot> ...] && { echo "__all changes shipped — exiting monitor__"; break; }
  sleep 594
done
```

The tick is that `sleep` **plus however long the report takes**, and the report is not instant: it
waits one `SHIPYARD_MOTION_INTERVAL` between its two captures for every live slot. So `594` gives
about ten minutes only at that knob's default with a small fleet. Do not re-derive the figure from
a number written here — if you set the knob, or run many slots, the tick grows by the knob's value
per live slot, and you shorten the `sleep` yourself if the cadence matters.

`--only-changed` is what makes this monitor liveable. `shipit` spends much of its life parked
in `⏸ idle/wait` on a pipeline or a self-review round, so without it the loop emits the
same table every 10 minutes for hours and the real events drown in it. With it the tick
is silent until the MR state, the pipeline stage, the escalation count, the MR number, the
**ctx band** or the terminal's presence actually moves — and the terminal report is always
printed. Drop the flag only when you want a heartbeat for its own sake.

The ctx band belongs in that list now in a way it did not before. It has always been in the
signature, but while the column was scraping the pane it read `—` on current builds and so was
permanently `ok` — a signal that could never fire. Reading it from the transcript makes a band
crossing a real event. What the signature carries is the band, **plus — where the band is
`unknown` and the display is a `<=` bound — the bound's own band**, so a warn→crit crossing
*inside* `unknown` still prints once; without that, an un-pinned child would go silent from the
warn threshold to its ceiling. The raw token figure and the bound's percentage are both
deliberately excluded: they tick up constantly.

**`--only-changed` cannot hide a stall.** Silence and death have the same shape here: a
child that hit its context ceiling, that was compacted and never told to resume, or that
left its own next instruction unsubmitted in the input box sits `⏸ idle/wait` with `esc —`
while NOTHING changes — so a change-triggered monitor says nothing at all. One ran that way
for **8.5 hours**. The report therefore tracks how long each slot has been motionless and
prints a loud `🛑 STALLED` block, bypassing `--only-changed`, once an idle slot with no open
escalation has not moved for 30 minutes (`SHIPYARD_STALL_SECS` to tune). Treat that block as
an alarm, not as a status line — and work the order it prints, which is Step 5's: git,
then a nudge, then compaction.

**A stall is printed in full once, then as its delta.** The same stall — one unbroken motionless
run — fires on every tick, but only its **first** firing prints the full remedy. Later firings
print one line leading with what changed: `STILL motionless, now N min`, how long ago it was
first raised, and whether anything was sent since — `nudged at HH:MM UTC (<delivery>), and
motionless again`, read from the directive records `shipyard-tell.sh` writes, or `nothing sent to
it yet`. A nudge types into the child's screen, which restarts the minute count; the stall's
firing count and first-raised time survive that, so a child you nudged that stays stuck comes back
as the same stall with your nudge on its line, not as a new one. On the **third** firing with
nothing sent, the slot moves under its own heading, `🛑 STALL UNANSWERED`, and the full remedy is
printed once more; after that it stays one line there. The alarm never goes quieter and never
stops bypassing `--only-changed` — it gets *shorter* and, unanswered, *louder*. A `--submit-only`
tell records no directive, so it does not count as something sent. Every report run counts as a
firing, so a report you run by hand beside the monitor brings `🛑 STALL UNANSWERED` one tick
closer. Both counts are fixed on purpose rather than tunable; the report's source says why.

**Some blocks bypass `--only-changed` entirely** rather than riding the per-slot signature:
`🛑 STALLED` (and `🛑 STALL UNANSWERED`, which comes from the same condition), `💀 NO AGENT`,
`🛑 NO SIGNAL`, `🛑 UNREADABLE` (a slot whose screen reads empty now and that nothing has seen move for longer than the stall threshold — so it can fire on the first failed read of a slot already motionless that long), and — added with the automatic teardown — `🧹 TORN DOWN`,
`✋ HELD`, `✋ AWAITING REMOVAL` and `🏁 FINISHED`. `🧹 TORN DOWN` reports an act already taken,
and a signature is the wrong thing to gate that on because the signature file lives in the mailbox
children write into. The other three report a destructive act being attempted and declined on every
tick, or an action only you can take, so they repeat for as long as the condition lasts rather than
being news once. Those are the blocks checked against the bypass condition in `shipyard-report.sh`; nothing
keeps this list and that condition in step, so read the condition if it matters. A block that
repeats verbatim trains the operator to skim it (#182), so what repeats is no longer the whole
block. The stall blocks print in full once and then as their delta (above). So do `💀 NO AGENT`,
`✋ HELD`, `✋ AWAITING REMOVAL` and `🏁 FINISHED`: on the first tick of an episode, the full block; on later ticks,
a short entry per slot. Its first line says how long ago the block was first raised (with the time)
and which tick this is. Its second line names the remedy, and for `✋ AWAITING REMOVAL` and
`🏁 FINISHED` that line is the exact `shipyard-down.sh` command. `✋ HELD` prints in full again when the set of records
holding the slot changes, and `✋ AWAITING REMOVAL` does the same when the refusal's text changes,
because each of those is news; `🏁 FINISHED` does when the slot's stage changes. An episode ends on the first tick its condition does not fire, and
after a supervision gap every episode starts over. `🧹 TORN DOWN` needs none of this: it fires once
per act, because the slot's stage file goes with its worktree, so nothing is left to tear down a
second time. `🛑 NO SIGNAL` and `🛑 UNREADABLE` still print in full on every tick. Episodes are recorded in
`report-episodes` in the mailbox, and that file can only change which form a slot's entry takes.
It never decides whether the entry appears. A forged row can still hold back the full remedy. It
shows up as a first-raised time you never saw, but you can only catch that against your own memory
or your scrollback: nothing on the current screen contradicts it. As with stalls, a report you run
by hand counts as a tick.

**But motionless is not the same as stuck, and the report asks WHY before it consults that
clock.** Two of the three reasons a healthy child stops moving are not failures at all: it
**cannot** move (a stated capacity wait), or nobody **asked** it to (it is finished, or blocked
on a person). Both used to reach the alarm above and its compaction step — discarding live
context to cure a condition the child did not have. Each now gets its own row in the `session`
column and its own block, and is exempt from the stall clock:

| `session` column | what it means | what to do |
|---|---|---|
| `⏳ rate-limited` / `⏳ overloaded` | the client announced a capacity wait, and has said nothing since | nothing — it resumes itself |
| `✅ finished` | the slot graph says the change is concluded **and** shipit's stage agrees | once merged, the child closes its own terminal; if it is still up after the merge, `🏁 FINISHED` names it for you to tear down. Before the merge: review and merge, or tell it what to change — unless the row adds `(no agent)`: then recover it before asking for changes (below) |
| `🙋 needs you` | shipit's stage is `needs-human`: it stopped on blockers it will not fix | read its record on the PR/MR and answer it — unless its `Withheld:` line counts a held entry: that is a disclosure hold, and only the human may release it (Step 3) |

**None of those is ever a compaction trigger**, and each block says so. What is left — idle,
nothing asked of it, announcing no reason, at no stage that waits by design — is genuinely
STUCK, and that still raises the loud block that bypasses `--only-changed`. The point of the
classification is to make that alarm **rarer and right**, never quieter.

**A live terminal is not a live agent.** A terminal can outlive the agent launched into it and be
left at a shell prompt or an exited pane — measured three times in one day — and from the screen that
is a perfect `⏸ idle/wait`: no banner, a ctx figure that simply stops moving, no escalation. The
stall block then prescribes a nudge, and the nudge is typed at a shell prompt. So before it
classifies, the report asks the backend which process owns each pane (`drv_occupant` in
`shared/driver`: agterm's per-session `foreground`, tmux's `pane_dead` and
`pane_current_command`), once before each of its two captures:

| `session` column | what it means | what to do |
|---|---|---|
| `💀 no agent` | on both reads, a shell prompt or a pane held open after its command exited, where the agent was launched | **not** a nudge and **not** compaction — git first, then recover it as a dead child is recovered (Step 5) |

It gets its own `💀 NO AGENT` block, is exempt from the stall clock, and bypasses `--only-changed`
while it holds; `shipyard-tell.sh` and `shipyard-compact.sh` refuse such a slot with exit 8,
typing nothing. One exception in the report: a slot that is **finished** (`✅ finished` above)
stays finished when its agent has exited, and keeps its `completed` glyph — merging it needs no
agent. Its row reads `✅ finished (no agent)` and its action says so, because `tell` and `compact`
have no such exception: they still refuse it with exit 8, so **changing** a finished change whose
agent is gone means recovering it first (Step 5). What makes a slot finished is its own stage and
PR number, which the child writes — so a child that is told to change something and dies before
re-recording its stage also lands here. That is not prevented; it is made visible instead. The
`(no agent)` on the row, carried in the `--only-changed` signature so the monitor prints the tick
the agent dies once (not on every tick, as `💀` does), and the exit 8 the first `tell` gets. What
it gives up is the `💀` block, its repetition and the `blocked` glyph. That one print rides the
signature, so two routes still silence it, and neither is closed: a report over exactly the
monitor's slot list, in the same order (with a one-slot monitor, that includes
`shipyard-report.sh <that slot>`), run before the monitor's tick, with or without `--only-changed`
— both rewrite the signature file, while a run over any other list writes a different signature
and does not consume it — and anything that can write the
mailbox, a child included, writing the predicted signature — the reason given above for keeping
`🧹 TORN DOWN` off the signature. What survives both is the row on any printed table and the exit 8 on `tell` and
`compact`. The reading is one-sided, and each side is wrong in a known way:

* **No verdict claims nothing.** A backend that does not answer, or an agterm build that does not
  report the field, leaves the slot exactly where it was before this check existed — row, stall
  clock and all.
* **`none` can be briefly wrong** for a launch caught between its shell and its `exec`, which is
  why it takes both reads, `SHIPYARD_MOTION_INTERVAL` apart. Measured for a real launcher
  with a zsh login profile: under 0.3s of `none` on agterm and on tmux, then the launcher's own
  shell (agterm reads that as `agent`) or the agent. A login profile slow enough to span both reads
  would still read `none` twice; an exit 8 within seconds of a launch is worth one re-run before
  recovering anything.
* **On tmux, `none` is wrong for an agent run without `exec`.** tmux names the process-group
  leader, so a wrapper shell that stays in front of the agent reads as a shell. shipyard's launcher
  `exec`s the agent, but tmux starts it through its `default-shell -c`, so this also assumes that
  shell hands off to a single command — measured for zsh, bash, macOS `/bin/sh` and dash, not for
  fish, ksh or tcsh (the driver's `drv_occupant` comment has the measurement).
* **`agent` is no proof of life.** An agent that dies leaving another non-shell process in the
  foreground — something it `exec`ed, a hung command — reads `agent` for as long as that process
  lives. A child can therefore keep this block off by construction; what still catches that case
  is the stall clock, which it does not exempt.

**The same question, one level up: an empty answer is not a finished fleet.** `exit 0` ends
supervision for good, so it is the loudest thing this script says — and it used to be reachable
from an *absence*. `SHIPYARD_BACKEND=auto` decides per process by probing the agterm control
socket; one failed probe sent a single tick to tmux, where a session named after the repo holds
no ship windows for entirely correct reasons, and that tick printed `no live ship terminals` and
`__all changes shipped — exiting monitor__`. Two children were mid-review with open PRs. Nothing
was wrong with what the report saw; what was wrong was reading *"I looked somewhere else and
found nothing"* as *"there is nothing"*.

So an empty answer must now be **corroborated** before it may stop the loop, by two facts the
skill already had: the container actually **answered** (`shipyard_slots` reports that separately
from what it said — `shipyard-down.sh` consults it today before dropping the container pin), and
we asked the backend this fleet was **launched on** (the driver's pin file is named
`container-<backend>`, so the pin's own name is that record). When either fails, the report
raises a `🛑 NO SIGNAL` block — bypassing `--only-changed`, like `🛑 STALLED` — and **exits 1**,
so the monitor keeps running and the next tick recovers by itself. The header also flags a
backend disagreement on every such tick, since in the incident it was the only visible trace.

Two limits worth knowing, because neither is obvious from the block's wording. The reachability
half is asked **again** just before the loop would be stopped, not only at the top of the tick —
the row loop is the slow part, and a backend that answered and then died used to leave the early
answer stale and reassuring. The pin half is a *disagreement* check, so a mailbox with no pin (one
that never launched through `shipyard-launch.sh`, or whose pin was deleted) has nothing to
disagree with and rests on reachability alone.

What is deliberately **not** suspicious: named slots that are all gone. The loop is armed once
with a fixed slot list and children are torn down one at a time, so the last teardown leaving
zero terminals is how a healthy run *ends*. Teardown and unreachability are told apart by
whether the backend answered, never by the emptiness itself.

If `auto` keeps moving under you, pin it for the run — `SHIPYARD_BACKEND=agterm` (or `tmux`) in
the monitor's environment — which is what the `NO SIGNAL` block tells the operator to do.

**Two screen-read states, not five.** The report only believes a capacity banner sitting behind
the client's own warning glyph, because that is the one shape a child's output cannot forge — one
client renders its prose behind an assistant glyph, the other behind a service bullet, and both
put a child's own words somewhere the anchor refuses. A transport fault ("went to sleep
mid-response") is deliberately **not** classified: no capture shows which glyph, if any, a client
renders it behind, and such a child falls through to the stall block, whose remedy order opens
with the nudge it needs. The rule for anyone widening this: **widen from a capture, never from
reasoning about what a client probably renders.** That mistake has now cost three defects.

**A banner goes stale the moment the client speaks again.** A child that hit a limit, resumed when
the window reset, worked briefly and then genuinely wedged still has the banner inside the visible
pane — and being motionless *now* does not make an hour-old banner current. So any output the
client renders after a banner clears it, and the slot falls back to the ordinary stall path. The
row prints the evidence line that bought the exemption, so a wait you can see is old is visible
rather than taken on trust.

The class is part of the `--only-changed` signature, so entering or leaving one of these states
breaks silence **exactly once** rather than every ten minutes for as long as it lasts.

**The stall clock also restarts after a gap in supervision.** `since` is carried between runs, so
the figure is wall-clock time between two *invocations* — the same thing as observed motionlessness
only while the monitor is actually ticking. A fleet stopped for four days, with both children
deliberately left intact, came back to `motionless for 5420 min`: ninety hours of which the script
had observed two instants. So if a run is further from the previous one than the stall threshold
itself, every clock is restarted and the report says so in one line. That is also the honest answer
to a deliberate **pause** — and it needs nothing from the pane, because the parent's own absence is
a fact this side already has. Know its boundary: it answers "nobody was watching", not "nobody was
asking". A child left unasked while the monitor is ticking still reaches STALLED at the threshold,
which is correct — from the report's side that is indistinguishable from a wedge, and the cheap
answer is to send it a directive.

Where these shapes live, and why not here: the per-client banner text is in `shared/adapters`
(`adp_wait_class`) with the turn marker, because what a client renders is per-kind knowledge; what
to DO with a class is `shared/policy`'s `policy_dispose` (`park` = self-healing wait,
`escalate|error` = a person's call); the SENTENCE a person is shown about a park is that module's
too (`policy_park_advice`), because council's room alarm has to say the same thing and one rule
worded twice drifts — what stays here is shipyard's own remedy clause, the refusal to compact; and
`shipyard_wait_state` in `shipyard-lib.sh` joins those to
the declared slot graph's phase. Nothing reads a resume TIME off a banner — the policy module's
ESC-03 records why: a capacity banner states when the window **ran out**, not when it resumes.

The banner read is gated per kind: `adp_wait_anchored <kind>` in `shared/adapters` says whether
the banner anchor is evidenced for that agent kind, i.e. whether a pane of that client has been
captured, and `shipyard_wait_state` takes the slot's kind (from its launch record) and asks it
first. `shipyard_agent_kinds` admits `agy`, which has no such capture, so an agy child gets no
capacity-wait exemption and a motionless one reaches the stall clock — louder, never quieter.

Arm the **fast escalation monitor** too — 10 minutes is too slow for a child that is
blocked on a question:

```bash
SCRIPT=<SKILL>/shipyard-escalations.sh
while true; do
  bash "$SCRIPT" --new
  sleep 45
done
```

`--new` prints only escalations not shown yet (and marks them), so this monitor stays
silent while the mailbox is not growing. Description: "ship escalations (fast)".

**Not everything it prints needs you**, and that is worth knowing before you wire an alert to it:
the mailbox is shared, and council writes into it too. A council room whose seat has been
thinking past its stall threshold pushes a `LONG TURN` notice whose own text says there is nothing
to do yet — it exists so that the room's real `STALL` notice stays meaningful, rather than firing
on every healthy long turn. Read what a notice says rather than treating arrival as the signal.

* Both scripts are separate files, so edits land on the next iteration — unlike an
  inline `while` body, which bash caches (editing a running monitor does nothing;
  `TaskStop` and re-arm).
* The status monitor exits by itself when `shipyard-report.sh` returns 0. Stop either one
  manually with `TaskStop`.

**Mirror what the monitors emit as a normal message.** Monitor events arrive as system
`task-notification`s (the "NOT USER INPUT" banner) — the client collapses them and the
user does not see them, so anything not reprinted in an ordinary reply never reached
them. Surface an escalation immediately (see Step 3).

But mirror **changes, not ticks**. `--only-changed` already keeps the monitor quiet, so
in practice every table that arrives is worth reprinting. If you do get an unchanged
table anyway (heartbeat mode, a `⏸`/`▶️` flip, an escalation count settling back to 0),
do not reprint it — a wall of identical tables buries the one line that matters. **A ctx band
crossing is never such a table**: it is the whole reason that column exists, and a row whose
only visible change is `⚠️`, `🛑` or `❓` appearing is exactly the one to surface — **and so is a
`❓` row whose bound has crossed into the warn or crit range** (`<=64%` → `<=81%`). That one wears
the same glyph before and after, so it reads as an unchanged row and is not: on an un-pinned
fleet it *is* the ceiling crossing, and it is the only form that crossing takes. Say
nothing, or fold it into one short sentence when the user asks. `⏸ idle/wait` on `apply`
or `archive` (work in progress, or CI still green-lighting the head) is a normal resting
state of a healthy ship session, not news.

**Know which stages can resolve themselves and which cannot.** `/shipit` is **self-driven**:
it runs every review pass itself, as subagents, so a review stage is WORK, not a wait —
nothing external needs launching, ever.

**Do not trust this paragraph for the state names.** The bundled `/shipit` uses
`need-issue`, `issue-ready`, `spec-review`, `apply`, `impl-review`, `archive`,
`ready-to-merge`, `needs-human`, `done` — with the spec-review and archive stages skipped in
a repo that keeps no spec artifact. But a repo may carry its own `/shipit`, and this file is a
copy of nothing: **read the state enum in the `/shipit` you are actually running.**

`ready-to-merge` resolves itself only where repo policy lets shipit merge; where it does not,
a child parked there is finished and waiting for the human. `needs-human` never resolves
itself anywhere. Both are news; the rest are not.

Two lessons from how this file was wrong before, kept because the failure shape recurs:

* It named a stage that existed in no version of `shipit` and called it a normal resting
  state. Believing in a stage absent from the skill's own state enum is how a real stall
  reads as business as usual. That is why the enum above comes with the instruction to go
  and check it — a copy of an enum is a copy, and copies rot.
* When `shipit` still had a stage that waited on an external reviewer, nothing started that
  reviewer automatically. A child sat in that stage with `esc —` and a green board,
  indistinguishable from healthy waiting, until a human noticed. **If a stage waits on a
  second actor, check that something actually starts that actor.** A wait nobody
  satisfies is invisible from outside. The bundled `/shipit` has no such stage left, by
  design; if you point `shipyard` at a `/shipit` that does, that stage is the first place to
  look when a child goes quiet.

## Step 3. Answer escalations (this is the point of the skill)

A child session has no human. Its questions, its architectural decisions, its blockers
all land in a shared mailbox at `.git/ship-escalations/` (inside the **common** git dir,
so the same path resolves from the main worktree and from every `ship-*` worktree; never
committed).

Every child can write that directory, and a FIFO left at a path a writer opens with `>` blocks the
writer until something reads it. So the report, ask, answer, tell and launch scripts write their
mailbox files by renaming a fresh `mktemp` file over the target (`policy_mailbox_write`, in
shared/policy), and the glob readers among them pass only regular files to `jq` (#253).
`shipyard-continuity.sh` does the same for its records, the start intent and the
`continuity-stopping` marker, and its watcher log is opened once on a fresh temp that is then
renamed into place, so nothing appends to the log by name; the shared driver writes the container
pin (`container-<backend>`) by rename as well (#256). Routes known to stay open, named so a quiet
monitor is read correctly — the list records what was checked, not a guarantee that nothing else
exists: a reader checks `[ -f ]` and then opens, and a FIFO swapped in between the two still hangs
it; and each rename-based writer re-opens its random `mktemp` name once, so a watcher that swaps
that name in the instant between still blocks it. Either shows up as a script that stops
returning, not as a wrong answer.

When an escalation arrives:

1. **Surface it to the user right away** — do not sit on it, the child is blocked.
   Reprint the block as a normal message. For a `question` or `decision` with clear
   options, `AskUserQuestion` is the right tool here (the human IS in this session);
   put the child's recommendation first.
2. Write the answer back:
   ```bash
   bash <SKILL>/shipyard-answer.sh <id> "<the answer / the decision>"
   ```

   **For anything longer than a line, or containing backticks or `$(...)`, pass a file
   instead — `@<path>`, or `@-` for stdin:**

   ```bash
   bash <SKILL>/shipyard-answer.sh <id> @"$BODY"  # BODY=$(mktemp)
   ```

   The payload is a shell ARGUMENT, so your own shell expands it before the script runs:
   in a double-quoted string `` `foo` `` is command substitution and `$(x)` / `$VAR`
   expand. An identifier in backticks is replaced by the output of *running* it — usually
   nothing. The record is then written and looks fine, minus the words that mattered.
   This is not theoretical: it has eaten a term out of a child's escalation ("the two
   overlapped and&nbsp;&nbsp;could not dedupe them") and out of a parent's decision
   ("#N IS THE TRAP.&nbsp;&nbsp;inside a transaction is rejected"). Both read as merely
   clumsy rather than corrupted, which is exactly what makes it expensive to notice.

   `shipyard-tell.sh` takes `@file` / `@-` too, and the child side has `--context-file` /
   `--text-file` on `shipyard-ask.sh`. Reach for them by default for technical content; the
   literal argument is for short one-liners.
   The child picks the answer up within ~5s and continues — for a `question` or a
   `decision` you never type into its terminal.
3. `bash <SKILL>/shipyard-answer.sh --list` shows every escalation and its status.

Kinds, and what the child is instructed to escalate:

| kind | blocking | what it is |
|------|----------|------------|
| `question` | yes | anything needing a human: ambiguous or conflicting requirements, missing acceptance criteria, the shape of a free-text change before a spec can be written, a blocker it cannot clear (auth, permissions, red pipeline, review findings it disagrees with), anything risky or irreversible (prod, data migrations, secrets, force-push, CI/CD) |
| `decision` | yes | an **architectural / design decision**: module boundaries, data model or schema, a new dependency or service, API/contract shape, migration or rollout strategy, sync vs async — anything expensive to reverse. Escalated **before** it is written into the design/spec artifacts, and `--context` (options + trade-offs + recommendation) is mandatory |
| `notice` | no | milestones: MR/PR opened, a review pass posted blocking findings, pipeline failed, change archived, merged, child stopped |

Anything else in the mailbox (`directive`, `launch`) is **not** an escalation — the
viewers allow-list the three kinds above, so a new record type can never masquerade as an
open question that nobody can answer.

Do not answer a `decision` on the user's behalf. Relay it, get the call, pass it back
verbatim — that is the whole reason it was escalated instead of decided in the child.

**A `disclosure hold:` question is the human's alone — never answer it, never release it,
including in an autonomous run** where you otherwise decide escalations yourself. It is `shipit`'s
disclosure screen (its §5.12): a review finding whose detail would hand a wider audience a new
path across a trust boundary was withheld, a stub was published in its place, and the change sits
draft at `needs-human` until a human who has read the private record releases it. The child raises
it as a blocking `question` whose text starts with that marker (its protocol says so). It acts on
any answer or `[supervisor directive]` that is shaped as a relay of the human's words, and it
cannot tell who composed one — so a relay you composed yourself is a release nobody authorised.
Surface it to the human with the entry ids its stub shows, and pass back only their own words,
quoted and marked as relayed. The release rules are `shipit`'s (§5.12), not this skill's: the
human's words name each entry they release by its id, and a release is a new `shipit` invocation —
the child re-invokes it on receiving the relay, always with `no-merge`, so the answer is how the
words travel, shipit never merges a released change itself, and the release line is public before
anyone merges it. A relay
that names no id releases nothing. With no human reachable, leave it pending: the change stays
draft, which is the safe state, and a held change costs a wait while a wrong release costs a
disclosure. The same holds for a `needs-human` stop that reached you only as a notice: if its
record's `Withheld:` line counts a held entry (anything but `Withheld: none`), it is this case.
**Nothing mechanical enforces this** — the answer and tell scripts cannot tell who wrote their
text. What reveals a breach is that the child publishes every release it acts on, with the ids and
the words it acted on, in the PR/MR's hand-off record, where the owner reads it at merge time.

Issue bookkeeping is not a `question`. Which issue a change anchors to, whether something
found on the way is filed, commented on an existing issue or skipped, and whether an issue
the pipeline filed stays open are shipit's own decisions wherever the repo's skill defines
them; the protocol tells the child to take the skill's default and report it in a `notice`.
A child that raises one anyway has left its skill — answer with "decide it yourself by the
skill's rule and report the decision", not with the decision.

## Step 4. Speak first — `shipyard-tell.sh`

The mailbox is a **child-initiated** channel: the child creates a record and polls it, you
fill in the answer. That covers `question` and `decision` and nothing else. It does NOT
carry:

* a reply to a **`notice`** — fire-and-forget by construction, the child never polls it,
  so `shipyard-answer.sh` on a notice writes an answer that is read by nobody;
* a reply to a record already **`done`** — the child consumed its answer and moved on;
* anything **you** want to say that the child never asked about: "also fix the MR
  description", "don't merge yet", "the other session already pushed that".

For those, the channel that reaches a running child is its own terminal — Claude Code
takes a typed message and queues it if it is mid-turn:

```bash
bash <SKILL>/shipyard-tell.sh <slot | escalation-id> "<the directive>"
```

It records the directive in the mailbox (`directive-<slot>-<n>.json` + `.txt`), flattens
it to one line (a literal newline would submit early), sends it, and then **confirms delivery
from the child's TURN STATE, polled** — never from a before/after screen diff. A long directive
is written to the `.txt` and the child is told to read that file. An escalation id is
accepted and resolves to its slot, so you can answer the notice you were just shown with
the id you were shown.

**Exit 3 and exit 7 are both "no terminal", and only one of them is news about the child.**
`shipyard_target` resolves against whatever backend *this process* picked, and
`SHIPYARD_BACKEND=auto` picks per process by probing the agterm control socket — so an absence
has to say which question was actually answered before it may be read as a death:

| exit | what was established | what to do |
|---|---|---|
| **3** | the backend **answered**, does **not** list that slot, and is the one this fleet was launched on — the child is gone | recover the way Step 5 says: a FRESH session on the SAME worktree plus a handoff file. Teardown only after the merge (Step 6) |
| **7** | the slot could not be **resolved**, for one of three reasons the refusal names — the backend did not answer; it is not the one this fleet was launched on; or it **still lists the slot**, so the per-slot lookup is what failed | **nothing about the slot.** Clear the backend question, then re-ask |
| **8** | the slot **resolved** and its terminal is **up**, but on two reads the backend reports a shell prompt or an exited pane where the agent was launched — nothing was typed or recorded | recover the child as for 3; unlike 3 the terminal is still there to look at. The report shows the same slot as `💀 no agent` — or, for a finished change, `✅ finished (no agent)` |

Exit 8 is the one to tell apart from 3: **3 is "no terminal", 8 is "a terminal with nobody in
it".** A backend that cannot say who owns the pane never produces 8 — the directive then goes out
as it always did.

Exit 7 is the same refusal as the report's `🛑 NO SIGNAL` block, one level down: that one
declines to read an empty fleet as a drained one, this one declines to read an unresolvable
slot as a dead child. **Never tear a slot down or relaunch it on an exit 7** — during a socket
blip the child is alive and mid-review in the other backend, and teardown takes its worktree
with it. The refusal names the class it saw and the one command that clears it
(`SHIPYARD_BACKEND=<the pinned backend>`, or starting the backend back up).

`shipyard-down.sh` now refuses on the same answer rather than leaving that to the operator: when
a run closed no terminal, it asks `shipyard_absence_report` before removing anything and refuses
unless `--force` (#139(1), Step 6). `--list` asks the same question: its TERMINAL column reads
`gone` only for a corroborated absence and `?<class>` (`?unreachable`, `?elsewhere`, `?listed`, `?container`)
for one it could not corroborate — never tear a `?` slot down on the listing's say-so.

Three limits, because a guarantee is worth only what it actually covers:

* **A dead agterm socket surfaces as exit 1, not 7.** `shipyard_backend_check` runs first and
  refuses there, with its own message naming the socket and the remedy. On agterm, 7's
  unreachable class is the narrower case of a socket that answers `version` while the tree call
  fails or fails the shape assertion. On tmux the precheck only tests that tmux is installed, so
  an unreachable server does reach 7.
* **The pin half is a *disagreement* check.** A pin deleted by hand (the escape hatch above)
  leaves nothing to disagree with, and that half is silent; exit 3 then rests on the other two.
  Both pins present is a disagreement whichever backend resolved (#132): a mailbox runs one
  backend at a time, so one of them is stale, and the refusal prints the order that clears it.
  The launch records add a `container` class: a slot whose worktree still exists, launched on
  this backend into a container other than the one this run resolved, and still listed there —
  or unanswerable there — refuses too.
* **Exit 3 is a snapshot, like every other backend read.** It is the best answer the two
  available facts support, not a proof the process is dead.

`shipyard-compact.sh` splits the same absence the same way, and for the same reason.

| verdict | what was observed | exit |
|---|---|---|
| `delivered` | the turn marker was absent and then appeared — our submit started a turn | 0 |
| `queued` | the client showed its queued-message hint: it is mid-turn and will take it next | 0 |
| `unconfirmed` | neither, within the wait — **the text may be sitting unsent in the input box** | **6** |

`unconfirmed` is worth an operator's eyes and nothing else is. It does NOT prove the directive
went nowhere — **three different things produce it**, and the warning names which one it saw by
printing the states it actually sampled (`Sampled: idle,running x17`), so you do not have to
guess from this list:

* the text is sitting unsent in the input box — the case worth looking at;
* the child was mid-turn for the whole window and its client never rendered a queued hint — a
  **healthy** child, and the commonest of the three;
* a turn began and ended between two samples, or the screen could not be read at all.

**Look before re-sending** — a second send, with `--again` or after the window below, types another
copy onto the first. The bias is deliberate: re-sending on a false `unconfirmed` is cheap and
visible, believing a false `delivered` is neither. So a repeat is **refused**, not queued (#211): a
directive whose text and reply target (the escalation id, if you sent it by one) are identical to one
recorded for the same slot within `SHIPYARD_TELL_DEDUPE_SECS` (600 by default, `0` turns it off)
exits **9** with nothing typed and nothing recorded, naming the earlier record and its verdict. The
same text to a *different* escalation is not a repeat, and neither is the same text re-sent through
the slot name after going out by escalation id: the child is typed a different line. A child may act
on each copy it reads, and "file this" or "run one round" is not idempotent.
`shipyard-tell.sh --again <slot|escalation-id> "<directive>"` sends it anyway, for the supervisor who
really means to repeat it; `shipyard-compact.sh` always passes `--again`, since its resume follows a
cleared box and a cleared context. The directive records are child-writable, so a record forged with
the exact text of your next directive makes it refuse — loudly, naming a record you know whether you
sent, and `--again` bypasses it. Two tells of one text started at the same moment both go out: the
check is a scan, not a lock. The warning prints the peek command and the command that submits what
is already there:

```bash
bash <SKILL>/shipyard-tell.sh <slot> --submit
```

It types nothing and records nothing: it presses Return on the box as it stands and takes the
same turn-state reading, so it answers with the same three verdicts and exit codes as the table
above. Use it rather than calling `shipyard_submit` from a sourced lib: that call prints nothing
either way, so it cannot tell *slot not resolved* from *Return sent and not taken* from *it
worked*. `SHIPYARD_TELL_CONFIRM_SECS` and `SHIPYARD_TELL_CONFIRM_INTERVAL` set the window and the
sampling rate; both are validated, and the defaults live in `shipyard-tell.sh` rather than being
restated here.

Why not a screen diff: **typing changes the screen whether or not the Return took**, so the diff
was non-empty either way and an unsubmitted directive reported `delivered` — twice in one night,
on two different slots, each time leaving a child that read as a healthy `⏸ idle/wait` with
`esc —`. `shipyard-compact.sh` `exec`s this script for its resume, so that exit 6 is also the
compaction's: the compaction worked and the brief may be unsent.

`shipyard-answer.sh` knows this: on a `notice` or a `done` record it does **not** pretend to
have answered — it hands the text to `shipyard-tell.sh` and says so. `--no-tell` forces the old
write-the-record-only behaviour.

The child's protocol tells it that a `[supervisor directive]` message is the human's
instruction, authoritative over its current plan, and to send a `notice` back when done.

Directives are `kind: directive`, `status: sent` — the report's `esc` column and the fast
monitor both skip them, so telling a child something never looks like an open escalation.
`bash <SKILL>/shipyard-tell.sh --list` shows what you have sent.

### When a merge changes the shipit skill, tell every running child

A child's worktree is branched from the base branch at launch, and a child that loads `shipit` from
its worktree follows that copy for its whole run. A change to the shipit skill that merges afterwards — its
`SKILL.md` or a reference file it reads — never reaches it on its own: the child runs the old rule
to the end, and nothing on its screen or in its state file shows that it is doing so.

So **whenever a merge you see changes the shipit skill, send every running child one directive**
through `shipyard-tell.sh`, and send it **before that child reaches the stage the changed section
governs**. In practice that means as soon as you see the merge, not at the next convenient tick:
the report's stage column says where each child is, and a child already inside that stage gets
the directive at once, so it applies the rule from the next point it can. The directive:

* **names the changed section** by its number and heading, and the PR/MR that changed it;
* **states what the section now requires**, in a sentence or two the child can act on without
  reading the diff — the directive is the whole instruction, since the child's worktree does not
  have the new text to look up;
* is **one directive per child per change**, not a stream: several changes merged together go in
  one directive.

Every running child is the recipient, including one you think will never reach that stage — a
fix round or a re-entry can take it there, and a directive it does not need costs it one line.
A child launched after the merge needs none when it loads `shipit` from its worktree, which already
carries the new text. One that resolves `shipit` from a user-level install instead — an `agy` child
in a repo without its own copy (*An `agy` child*, above) — runs whatever that install holds, so it
gets the directive whenever it was launched.

Measured: a slot launched twelve minutes before a change to shipit's deferral rule merged ran the old
rule to the end and filed two issues, one of which the new rule would have sent mostly to a Known
limits entry instead.

## Step 5. Diagnose a child that looks stalled

**Several different failures wear the same face.** A child at its context ceiling, a child
that was compacted and never told to resume, a child that ended its turn leaving its own
next instruction UNSUBMITTED in the input box, and a healthy child waiting on CI all read
identically from the report: `⏸ idle/wait`, `esc —`, nothing moving. One ceiling stall ran
that way for **8.5 hours** overnight; the unsubmitted-line case turned up **three times in
one run**. So do not diagnose from the silhouette — work the order below.

**First, check that the report has not already told you.** The cases it can name — a capacity
wait, a dead turn, a concluded change, a `needs-human` stop, a terminal with no agent in it — no
longer reach the `🛑 STALLED` block at all; they get `⏳`/`⚠️`/`✅`/`🙋`/`💀` in the `session` column
and a block of their own (Step 2). If the slot is in one of those, the answer is there and **none
of them is a compaction case** — and `💀` is not a nudge case either, since there is nobody to
nudge. The order below is for what is left: idle, nothing asked of it, announcing no reason.
Three measured false alarms are why the split exists — a rate-limited pair, a change parked at
its hand-off with every review round clean, and a four-day operator pause that printed a
5420-minute stall — and all three ended at a compaction step that would have discarded live
working context to cure nothing.

### The order: git, then a nudge, then compaction

**1. GIT FIRST, always — it is the only source that reports what the child DID.**

```bash
git -C .claude/worktrees/ship-<slot> log --oneline -5
git -C .claude/worktrees/ship-<slot> status --short
git -C .claude/worktrees/ship-<slot> log --oneline @{u}..    # committed, not yet pushed
```

The pane shows what the child *intended*; git shows what it *produced*, and the two
disagree exactly when it matters. In one case the pane suggested a line had been submitted
and git proved it had not — the file that line would have created did not exist. A stalled
child has also usually committed and pushed more than its last notice reported, so this
step often shows there is nothing to rescue in the first place.

**2. THEN NUDGE IT — `shipyard-tell.sh`, never the pane by hand.**

```bash
bash <SKILL>/shipyard-tell.sh <slot> "<what it should do next>"
```

It types, submits, and then polls the child's turn state to report `delivered` / `queued` /
`unconfirmed` (Step 4 has the table and the exit codes) — which is precisely what hand-driving
is trying to establish by eye, and it is now a state read rather than a screen diff, so
`unconfirmed` means something. Measured: three hand-driven attempts (typing, sending newlines,
`--select`) all failed and each produced a wrong conclusion; `shipyard-tell.sh` then worked
**first try**. Reach for the raw terminal only after this has failed, and read the three facts
at the end of this section before you do.

**One caveat, and it bites on exactly the case above.** `shipyard-tell.sh` does not clear the
input box — it types over whatever is there, because it is also meant to reach a child that is
mid-turn, where the Escape that would clear the box is *interrupt*. So against a child that
left its own instruction unsubmitted, the directive is APPENDED to that text and the whole line
is submitted together: `[supervisor directive]` is then no longer a prefix, and the child's
protocol confers authority only on a message that leads with it. **The verdict cannot warn you
about this**, and no verdict could: that concatenated line really is submitted and really does
start a turn, so `delivered` is the honest answer to the question the confirmation asks. It is a
different defect from the one the state read closed — the message arrives, garbled — and it is
tracked separately. So look at the input line in step 1 while you are there, and if it has a
leftover draft, expect the child to treat your nudge as ordinary input rather than as the human
speaking.

**2b. ON `unconfirmed`, SUBMIT THE BOX BEFORE YOU EVEN CONSIDER COMPACTING.** The nudge prints a
peek command and `shipyard-tell.sh <slot> --submit`, which submits what is already in the box and
reports its own verdict; work those first. A `--submit` that also reads `unconfirmed`, with the
draft still in the box, is not a reason to compact either — it is the case #195 tracks, and the
draft is safest where it is until you have looked.
`shipyard-compact.sh`'s **first act on the pane is Escape, and Escape CLEARS the box** — so
compacting on an `unconfirmed` nudge discards the very directive the verdict was warning you
about. The text itself survives in `directive-<slot>-<n>.txt`, so nothing is lost permanently,
but the delivery is, silently.

**3. ONLY THEN COMPACT** — `shipyard-compact.sh <slot>`, and only when `ctx` is `⚠️`/`🛑`, or
when an `unconfirmed` nudge turns out to be a child **refusing input** (box empty, keystrokes
going nowhere). An `unconfirmed` on a child that was RUNNING all window is the expected verdict
for a healthy busy child and is **not** a compaction trigger — compacting it would discard live
context, which is the same mistake the `❓` ctx rule below exists to prevent. Compaction is not
the default remedy (below).

**A `❓` ctx is neither a compaction trigger nor a clearance** — but it is not contentless, and
what it carries decides how urgent it is. The same token count is a small fraction of one window
this script might be looking at and past the ceiling of another, so compacting on it blind would
compact a healthy child and skipping it would leave a dying one. **Read the bound and the raw
count together if there is a bound.** Every bound printed is already at or above the warn
threshold — that is the only region this form appears in — so the question is not whether it is
high but whether the *count* is near the smallest window the report knows: `❓ <=97% · 195k` is a
child that may genuinely be at its ceiling, while `❓ <=66% · 132k` is one whose next turns will
either settle the window or not. Resolve the instrument, not the child: name the window with
`SHIPYARD_CTX_WINDOW`
(the fix for a bound), or add the size to `CTX_WINDOWS` (the fix for a bare count past every
listed window). That turns `❓` into a real band, and you act on that. The report prints a block
under the table that groups the flagged slots by cause and states each cause's remedy once,
naming its slots inline.

Two traps that each produced a wrong diagnosis, and neither is visible from the report:

* **`pgrep -f <pattern>` matches YOUR OWN command line.** The pattern you are searching for
  is in the process doing the searching, so it always finds something. That was read as a
  live child twice, and once nearly justified killing a compaction that was in progress.
  Exclude your own pid (`pgrep -f <pattern> | grep -v "^$$\$"`) or do not use it at all —
  step 1 answers the same question without the ambiguity.
* **`shipyard-compact.sh` exit 4 is AMBIGUOUS.** It means the client showed no
  compaction-finished line for THIS `/compact` before the timeout (`adp_compacted` in
  shared/adapters; a finished line from an EARLIER compaction still on the pane is not evidence
  that this one finished), which has one benign cause and one real one — see the exit-4 branch of
  the script, which now spells both out. Background agents keep running after the main turn
  ends, so the session sits at a live prompt, accepts `/compact`, and then compacts slowly
  or not at all while they work; the wait expires and nothing is wrong. Treat exit 4 as a
  question, never as proof of death: check git, then check whether the pane still shows a
  spinner or an agent list, and re-run when it does not.

### The `ctx` column, and where its figure comes from

`ctx` is what separates a child that has stopped accepting turns from one that is merely
waiting. It is read from **the child's own transcript**, not from the pane — the pane is a
rendering, and a child running subagents shows no session figure at all because the
agent-progress list takes that room. That is not a cosmetic gap: the column read `—` for a
whole night while the child behind it sat at 756445 tokens, so a child at 76% of its window
looked exactly like one at 5%, and it goes blind precisely when the child is deepest in a
review battery. Footer forms — a session token total, a `NN% context used` line — are still
read, but only as a fallback for builds that print them.

The column shows **a percentage and the raw token count together**, e.g. `29% · 291k`,
banded `⚠️` from 65% and `🛑` from 80%. Both halves are there on purpose:

* the percentage is what matters, because a token count means nothing without a window —
  400k is 40% of a 1M window and 100% of a 400k one;
* **the window comes from a different place for each agent kind**, and the difference decides
  what the column may claim. A **codex** child's rollout states its window outright — *when one
  resolves*; with no matching rollout, or none that has written a usage event yet, a codex child
  falls back to the pane and is inferred exactly like a claude one. A **claude** child
  **declares** its window when its model carries a marker: the transcript's `attachment` model
  record keeps the `[1m]` suffix that `message.model` drops, and that is read as 1000000. Without a
  marker nothing is declared — an unmarked id is what a default-window session carries and what a
  future large-default model would carry too — and the window is then **inferred** from the peak: a
  request that carried N tokens cannot have run on a window smaller than N, so the window is the
  smallest known size that still fits the largest total that session has ever reached. An **agy**
  child has neither a readable transcript nor a footer figure, so its column is always `—`. A kind
  added later takes the claude path unless someone writes an arm for it. `SHIPYARD_CTX_WINDOW` overrides all of it;
* the raw count is printed **so that you can catch the inference being wrong** — it is what
  catches the case the column cannot detect on its own, a window that is on nobody's list (below),
  and `SHIPYARD_CTX_WINDOW` is what fixes it once you know. It travels with every percentage the
  report derives from an inferred window; the footer-percentage form has no count to print beside
  it (the fourth form, below). If the band and the raw count disagree, believe the raw count.

**A GLYPH IS AN ASSERTION, so the column raises one only against a window the evidence
established.** The inference proves upward and only upward: once a claude child's peak has passed
the smallest listed size, that size is ruled out and the next one up is a deduction. Until it
has, nothing is ruled out — the same token count is a comfortable fraction of one listed window
and an emergency against another — and a percentage would be a choice wearing the clothes of a
measurement. So in that state the column prints **`❓` and a bound**: `❓ <=92% · 185k`.

The bound is the tightest reading the **listed** candidates allow. The window it scales against is
the smallest listed size the peak fits, so the figure is the largest percentage any *listed*
candidate could produce, and the raw count beside it is what tells a child on a larger listed
window apart from one sitting at that size. It appears only where the reading would otherwise warn
or crit; below that every candidate agrees the child is fine, so the ordinary `<pct>% · <tokens>`
reading stands.

**`<=` is a bound over the list, not over the truth** — do not read it as "at most that". A window
*smaller* than the smallest listed size under-warns here exactly as it does everywhere else in
this column: a real 150k child carrying 140k prints `❓ <=70% · 140k` and is actually at 93%.
`SHIPYARD_CTX_WINDOW` is what closes that gap, and the raw count is what makes it visible.

**How it ends depends on which child it is, and one of the two never ends.** For a child on a
window *larger* than the smallest listed size, the peak eventually passes that size, the window
becomes a deduction and the ordinary reading returns. For a child whose window **is** the smallest
listed size, it never does — a request cannot carry more tokens than the window it ran on, so that
child's peak can never pass its own window, and the bound is its permanent reading above the warn
threshold. That is not a malfunction and it is not something to wait out: it is the report saying
it cannot tell those two children apart, and **a bound that keeps climbing without ever resolving
is itself the answer** — that child's window is the smallest size the report knows. Set
`SHIPYARD_CTX_WINDOW` and the column bands it exactly from then on.

**A marked model never reaches this state**: its window is declared from the child's first turn,
so a 1M fleet sees the ordinary reading throughout and needs no configuration act. What is left
here is the fleet whose model carries no marker, or whose window is on nobody's list — and there
`SHIPYARD_CTX_WINDOW` is still the answer, pinned at launch rather than after meeting the bound.

> **And that advice is exactly why this column's defects keep reaching review.** A fleet that sets
> the override never walks the path the override replaces — so the inference, the bound and every
> reading above the warn threshold are dead code *to the person maintaining them*, and live code
> to everyone else. This repo's own planning record carries "monitors carry
> `SHIPYARD_CTX_WINDOW=1000000`" as a standing rule, and the session that shipped the bound had
> set it in both of its own monitors an hour earlier. The first draft of this change was therefore
> reviewed, by its author, entirely against a path the author's fleet does not use, and it removed
> the alarm for the default deployment without anyone feeling it. **When you touch this column,
> unset the override and read the result.** The default path is the one nobody exercises, which is
> the one where the defects live.

**Read the raw figure next to the glyph, every time.** That habit is the whole defence against
a wrong inference, and it catches the mirror defect too: an absolute token threshold is secretly
an assumption about which model is running. Three children in another workspace once sat at
`⚠️` from 428k and were still accepting turns at 461k — impossible on a 200k window, so they
were 1M sessions at 46% and the glyph was a false alarm on all three. The raw count is what said
so, one glance before compacting three healthy children mid-review.

**Do not replace that `❓` with a pinned default window.** It is the column declining to guess,
and a default would be a guess carrying the glyph of a fact — the blindness this column was
rebuilt to remove, in the reassuring direction. A **per-agent-kind** default was proposed for
exactly this stretch and rejected on evidence (#228): codex already reads its real window from
the rollout **when one resolves** — so a declared default there would be *near*-dead, live only on
the pane fall-through, where the figure it scaled would be a pane scrape this column already
distrusts and where a codex window is as model-dependent as a claude one. What carries the
rejection is the other leg: a claude child's window is a
property of the **model**, not of the kind, and nothing pins the model at launch — so a per-kind
figure would be a guess either way. Where the model's own id carries a marker the transcript now
settles it (above), which is evidence about that child rather than a default for its kind. A kind that genuinely knows its own
window on every path should declare it; codex knows its own on one path and not the other. If you
know your window and
want the band exact from the first turn, set `SHIPYARD_CTX_WINDOW` — it wins unconditionally,
including downwards, for a window smaller than any the report knows.

**The case the column cannot detect** is a window on nobody's list. A real 400k session whose
peak has passed the smallest listed size lands on the next listed one and reads as measured,
under-warning all the way to its ceiling — the inference is honest about the candidates it has,
not about the ones it has never heard of. Nothing in the reading gives that away, which is why
the raw count is printed beside the percentage and why `SHIPYARD_CTX_WINDOW` exists.

Two readings mean *the report does not know*, and neither is `0%`. They are deliberately
different marks, because they are different facts and you act differently on them:

* **`—`** — no figure was obtainable at all: no completed turn yet, no transcript, or the child
  resolved a different config directory from the parent (`CLAUDE_CONFIG_DIR` / `CLAUDE_HOME` are
  propagated to a child only when they are set in the parent, so a child's login profile can
  still send it somewhere else). It resolves on the child's next completed turn, if anything is
  going to resolve it.
* **`❓`** — there is no window the report can defend *asserting* the count against, so it raises
  no glyph. Its band is `unknown`, which is neither ok nor crit, and **must not be read as
  healthy**. It comes in two forms, and they take **different remedies**, which is why the row
  shows you which is which:
  * **`❓ <=92% · 185k`** — a bound over the sizes the report knows: the child is that fraction of
    the **smallest listed** window, less on any larger listed one, and **more** if its real window
    is smaller than anything listed. Name it with `SHIPYARD_CTX_WINDOW=<tokens>`, which also closes
    that last gap. Adding a `CTX_WINDOWS` entry will *not* clear this one — the size is already
    listed.
  * **`❓ 1240k`** — a bare count, past every window the report knows of, so no bound exists
    either. Add the size to `CTX_WINDOWS` in `shipyard-ctx.sh` if a new model has shipped.

  The report prints a block under the table grouping the flagged slots by cause, with each cause's
  remedy stated once.

There is a fourth form, rare and easy to mistake for a bug: **a bare percentage with no token
count** (`⚠️ 68%`). That is a figure read straight from the client's own footer, on a build that
still prints one, when no transcript could be found. It stands alone because it needs no inferred
window — the client did the scaling — and no token total is available to print beside it. Nothing
is wrong; there is simply nothing to cross-check it against, so the "believe the raw count" rule
above has no raw count to offer.

`SHIPYARD_CTX_WINDOW` takes the window **in tokens, as a plain integer** (`1000000`, not `1M` or
`1000k` — a shorthand is refused, out loud, on stderr). It wins over the inference in both
directions, so setting it leaves the `unknown` band immediately.

### Compaction is a backstop, not routine

**The client's own autocompact works and fires on its own** — one child here went from 76%
to 27% with no intervention at all. So read `ctx` as information, not as a to-do list.

Be precise about what that does and does not cover, because the states it does not cover are
the ones this step exists for:

* **Autocompact handles** the ordinary case — context growing during normal work. A rising
  `ctx` on a child that is visibly `▶️ running` usually needs nothing from you.
* **It does not rescue a session that has already crossed the line.** Past the ceiling the
  child stops accepting turns silently: you type, the text sits in the input box, nothing
  happens. That is a real state, it reads as `⏸ idle/wait` with `esc —`, and it is what the
  order at the top of this step is for.
* **It does not resume a child either.** A compacted child — by autocompact or by you — comes
  back with an empty context and sits idle until told to continue. Same silhouette again.

So reach for a manual compaction when the figure keeps climbing through `🛑` without one
firing, or when an `unconfirmed` nudge turns out to be a child **refusing input** — not on an
`unconfirmed` by itself, which also fires for a healthy child that was mid-turn all window, and
whose first act would be the Escape that clears the box (step 2b above). And on `❓`, resolve the
window first rather than compacting or ignoring, per the rule in the order above. **On an un-pinned
claude fleet `⚠️`/`🛑` may never appear at all** — a child whose window is the smallest size the
report knows can never settle it, so every reading above the warn threshold is a bound and this
step's own condition can never fire for it. What stands in for the glyph there is a bound whose
raw count is approaching that smallest size; pin `SHIPYARD_CTX_WINDOW` so the step can fire
properly, and treat that reading as the trigger meanwhile. A bound climbing with a count well
below the smallest listed size is the ordinary passage of a larger-window child and resolves
itself. Once you have
decided to, do not put it off:
compaction is itself an API call and needs working room, so run it before the figure reaches
the ceiling rather than at it. The footer hint
`/clear to save NNNk tokens` means the ceiling is close — it does not mean `/clear` is the
answer, and it never is.

**Use `shipyard-compact.sh` — it does BOTH halves.** Compaction is a slash command in the TUI,
so the mailbox cannot carry it (`shipyard-tell.sh` prefixes and flattens its payload into a
`[supervisor directive]` message, which is not the same thing). And on its own it is only
half the job:

> **A compacted child comes back with an empty context and then SITS IDLE.** It does NOT
> resume by itself. Compacting and walking away leaves a child that reports no escalation,
> looks perfectly healthy, and does nothing — the same signature as the ceiling stall you
> just cured.

```bash
bash <SKILL>/shipyard-compact.sh <slot>                        # compact, wait, then resume
bash <SKILL>/shipyard-compact.sh <slot> --resume-file <path>   # with your own resume brief
bash <SKILL>/shipyard-compact.sh <slot> --no-resume            # only if you will drive it yourself
```

**Constraints the child must not lose belong in a standing-orders file**, not in a
directive. A directive is a message: it lives in the child's context and dies with the
next compaction, so a hard rule delivered that way ("do not merge — the human wants to
check it locally first") is silently lifted by the very operation meant to keep the child
working. Write it to `<mailbox>/standing-orders-<slot>.md`, tell the child to re-read that
file after every compaction and before any irreversible action, and `shipyard-compact.sh` will
point every resume brief at it automatically.

Prefer `--resume-file` for a long change: a resume brief that names where the child
actually is (HEAD, pushed state, task count — read from git, not from its own last
summary) stops it re-deriving the whole change from scratch on an empty context.

Exit 6 comes from the RESUME, not the compaction: every arm `exec`s `shipyard-tell.sh`, so its
`unconfirmed` becomes this script's status. The compaction itself succeeded and the resume brief
may be sitting unsent — **do not re-compact**, which would discard the context the first
compaction just rebuilt. Work the nudge's own output instead (Step 5, 2b).

Exit 8 means the terminal is up but no agent is in it (the report's `💀 no agent`). Printed
**before** `compacting ship-<slot>…`, nothing was sent — not even the Escape. Printed **after** it,
the compaction was typed and the agent was gone by the time the `exec`'d resume looked. Either
way there is no session to resume; recover the child (Step 5).

Exit 5 means the child was still mid-turn when the wait ran out: `shipyard-compact.sh` will NOT
drive a terminal during a turn, because the Escape it sends to clear the input box is
INTERRUPT while one is running — it would kill the work in flight. Re-run when idle.

Exit 4 means the client showed no compaction-finished line for this `/compact` before the
timeout; an earlier compaction's line still on screen does not count, so never read it as success
or send the resume brief on the strength of it. **It does not mean the child
is dead**, and reading it that way would once have thrown away a healthy run: background
agents were still working, so the session sat at a live prompt, took the slash command, and
simply had not finished compacting when the wait expired. The script's own exit-4 output
names the benign and the real case and how to tell them apart; work that, in this order —
git first, then whether the pane still shows a spinner or an agent list. Only when it is
genuinely the real case do you recover the way a dead child is recovered: a FRESH session on
the SAME worktree plus a written handoff file. Check `git status` and
`git log origin/<default-branch>..HEAD` there first — a stalled child has usually committed and pushed
more than its last notice reported, so nothing is lost. **`/clear` is never the answer** —
it throws away exactly what you are trying to keep.

Exit 7 means the slot could not be *resolved*, which is not the same as having no child: the
backend did not answer, it is not the one this fleet was launched on, or it still lists the slot
and only the per-slot lookup failed. It is the same split `shipyard-tell.sh` makes (Step 4) — and,
exactly like exit 6, **it has two sources, which need opposite responses.** Tell them apart by
whether `compacting ship-<slot>…` was printed:

* **before it** — the pre-check refused and *nothing happened*. Clear the backend question and
  re-run the whole command; it is safe and it is the right one.
* **after it** — the compaction SUCCEEDED and only the `exec`'d resume failed to resolve (a new
  process, which re-probes the backend on its own). The child is compacted, context-empty and
  **idle**, which is the state this script exists to prevent. Do **not** re-compact. Clear the
  backend question and send the resume by itself: `shipyard-tell.sh <slot> "<the resume brief>"`.

In both cases, change nothing else about the slot.

If you drive the terminal by hand instead, three facts that each cost a wrong diagnosis:

* **`Escape` clears the input box.** Do not erase with backspace — past the start of the
  line it restores a PREVIOUS draft, so a box you believe you emptied comes back
  populated. `C-u` is UNDO here, not clear-line.
* **Submission is `Enter` on some builds and `KPEnter` on others**, and a session AT its
  ceiling refuses both. `shipyard_submit <slot> alt` sends the second form. Try one, look, try
  the other.
* **Confirm by the FOOTER flipping to `esc to interrupt`**, never by the box looking
  empty — a capture can hand back a stale frame. This is the read `shipyard-tell.sh` and
  `shipyard-compact.sh` already make for you, so by the time you are driving the pane by hand you
  are reproducing it by eye. They read it through `adp_turn_state` in `shared/adapters`, which is
  where that marker is spelled for the whole repo — once in the canonical module plus the vendored
  copies its `targets.txt` lists, which the drift check holds identical. The string quoted here is
  for your eyes; test fixtures spell it too, and both are exempt from that count on purpose. The
  count itself is asserted by `shared/adapters/tests/t-turn.sh`, which `make check` runs.

## Step 6. Teardown, after a merge

MERGE (or close) is the only teardown signal. Never tear a slot down early: a child
re-wakes itself and continues after long idle pauses, and the worktree goes with it.

**A finished slot now tears itself down, and the report is what does it.** Once a slot's PR/MR
has read `merged` on two consecutive ticks (`SHIPYARD_AUTODOWN_TICKS`), shipit's own stage is
terminal (`done` or `ready-to-merge`), and its terminal is gone and the backend corroborates
that, the report calls `shipyard-down.sh <slot>` for you. **A slot whose terminal is still up is
never torn down automatically**, whatever its screen shows: no screen read here is one this path
may act on yet (#156).

**So the child closes its own terminal (#355).** The launcher's protocol tells every child that,
once shipit has recorded `done` and its last notice is sent, its final act is
`bash <SKILL>/shipyard-finish.sh`. That script refuses unless shipit's state file in the child's
worktree reads `done` and the terminal it would close is the one it runs in (`AGTERM_SESSION_ID`,
or the tmux pane's window). It writes its closing notice before the close, in the same process,
so the child's last record cannot race the terminal going away, and it closes through the driver,
which refuses a session with companions. It removes nothing else: the worktree, the branch and
the records stay, and the path above then runs with every gate. The agent is the one party that
knows it is finished without reading a screen, which is why the close is its act and not the
report's.

**And a finished slot whose terminal is still up is named, and closing it is YOUR job.** Every
lock above but the terminal passes — merged on consecutive ticks, stage terminal — and the
terminal is up: a child launched before this protocol, one whose close the
driver refused (companions) or that `--permission-mode` denied, a no-merge repo's child parked
at `ready-to-merge`. The report puts it in `🏁 FINISHED` with the exact command, bypassing
`--only-changed`, and **the parent runs that command on the same tick** — it is not left for a
human to notice. At `done` run it as given. At `ready-to-merge` the forge has merged but the
child has not yet recorded `done`, so look at its terminal first: tear it down if it is idle, and
leave it if it is mid-turn, since it may be acting on the merge it has just seen. A slot with an
open escalation is still listed there, but with the records that hold it and no command: answering
them comes first. It is listed rather than left out so that a record the escalation block cannot
show does not quietly keep the slot off the screen.
`SHIPYARD_AUTODOWN=0` turns this block off with the rest of the automatic teardown. shipit also
records `done` for a PR/MR closed without merging, and the child closes its terminal then too; that
slot is never torn down for you (it is not `merged`) and stays a `⛔ no terminal` row for a person.
A parseable `notice` never holds a teardown — it owes nobody an answer — so the child's own
closing notice does not turn its slot into a `✋ HELD` block.

When the report tears a slot down it calls `shipyard-down.sh` **unchanged, with no flags and never `--force`**, so every gate below is the gate
that runs; a slot the gate refuses is named in the report's `✋ AWAITING REMOVAL` block with the
exact command, and nothing is removed. `SHIPYARD_AUTODOWN=0` turns it off and leaves teardown
entirely manual. **An open escalation THAT THIS REPORT CAN SEE holds it**: a child that stopped to ask you something is
still owed the answer, and tearing its slot down removes the worktree a relaunch would resume in —
after which `shipyard-answer.sh` still exits 0 and claims the child will pick the answer up.
Held slots get their own `✋ HELD` block naming the records that hold them; answer the question
and the slot tears itself down on the next tick. A record the report cannot PARSE holds it too and
cannot be answered — the block names the file to look at, and the escalation view lists it as an
unreadable record but can offer no reply for it, so the remedy is the file (#197).

This applies to `/shipyard` with no arguments too, since discovery mode reaches the same code and
lists a finished worktree whose terminal is gone (Step 0).

Why those conditions and not simply `merged`: **merged is not "child done"**. The forge state
says one PR ended, and a child is still posting its record and writing its state file after
that — so the stage is what says the child is finished, and the corroborated absence is what says
nobody is using the terminal. The cost of the stage condition, stated plainly: a child that
writes no `.pipeline-state` file has no stage, so it is never torn down automatically. That
fails towards leaving a worktree alone, and the manual command below is unchanged for it.

```bash
bash <SKILL>/shipyard-down.sh --list        # what exists and whether it is safe
bash <SKILL>/shipyard-down.sh <slot>        # close the terminal, remove the worktree, prune
bash <SKILL>/shipyard-down.sh <slot> --force
bash <SKILL>/shipyard-down.sh --unpin <agterm|tmux>   # only on the human's go-ahead; see Step 1
```

It refuses a slot with uncommitted changes, one whose content it cannot prove is already in
the base branch, or one whose terminal **this run did not close and whose absence it could not
corroborate** — `shipyard_absence_report`, the same question `tell` and `compact` ask, answers
0 only when the backend answered and does not list the slot. That last gate is #139(1): an
unresolvable target used to skip the kill silently and remove the worktree anyway, so one
failed agterm socket probe under `SHIPYARD_BACKEND=auto` took the worktree of a child that was
alive in the other backend. It is asked only when this run closed nothing, so a successful kill
pays no enumeration and cannot be refused by a backend that has not caught up yet. Every
refusal says what to look at; `--force` overrides all of it. The second gate asks
about CONTENT, never ancestry: a squash merge leaves none of the branch's commits an ancestor of
the base branch, so an ancestry test refuses the *successful* path — and it passes a branch with
no upstream configured at all. Containment is proven by tree equality, by a test merge
that adds nothing to the base branch, or — when both fail — by the forge: the worktree's HEAD is
the head commit of a MERGED PR/MR from this branch, not from a fork, whose target is that same base
branch (#356). The last one is what clears the commonest squash-merge refusal, where the base
branch has since edited the same region; any forge failure is no proof, never a pass. One lazy
`git fetch` per invocation is spent first when a stale remote-tracking ref is the likely reason a
proof failed. `SHIPYARD_DOWN_FETCH=0` forbids both network calls.
The base branch is discovered — `origin/HEAD`, else the branch's upstream when that is not the
branch's own remote ref, else `origin/main`/`origin/master` — so a repo based on anything else
tears down normally.

The refusal words are worth telling apart, because they want opposite things from you.
`UNMERGED` means the test merge succeeded and still added content: the branch really does carry
something the base branch does not, and `--force` orphans it. `unproven` means the question
could not be answered — the base branch has since edited the same region, or this git predates
`merge-tree --write-tree` (2.38) — and the forge had no merged PR/MR at this HEAD to settle it
either; there `--force` is the right answer once you have looked.
`NO BASE REF` and `UNKNOWN` mean the gate never ran at all: no base branch to compare against,
or a tree git could not read (a stray directory, an unreadable index). **Weigh a `DIRTY` refusal
higher than any of them** — `git worktree remove` does not delete the branch, so committed work
survives a teardown and is recoverable from its branch; uncommitted, untracked and ignored files
go with the directory and are not.

It removes the worktree with a DOUBLE `-f` (one
for dirty, one for locked — a single `-f` fails on a lock with a message that reads like a
permissions problem), prunes, and forgets the pinned container and parent once no ship session
is left. A legacy `-ai` workspace (a fleet from before companions) is also dropped once it holds
no session at all; your own workspace never is. The change's feature branch can go afterwards — but note
that `git branch -d` asks the ANCESTRY question this gate abandoned, so after a squash merge it
refuses a branch whose content is fully in the base branch (measured). Once teardown has printed
`content is already in <ref>` (or that its HEAD is the head of a PR/MR merged into it), that IS
the containment proof and `git branch -D <branch>` is the
correct follow-up; keep `-d` for a CLOSE, where nothing has been proven contained.
Removing the last slot also asks every token-matched parent continuity watcher to stop itself
and removes its live mailbox records, but only after a successful, structurally valid backend
query proves that no slot remains — on the backend the fleet was launched on: an empty answer from
the other one (the pin names a different backend) proves nothing and preserves everything — except
when both backends are pinned, where it proves this backend's own pin stale and clears that pin
alone, leaving the watchers and the other pin (see *One mailbox runs one backend at a time*). A
small admission generation remains so a start already in flight cannot publish a watcher after
teardown returns. An unreadable backend or unacknowledged
watcher preserves lifecycle state instead of signaling an unverified PID. A later shipyard run
starts a fresh watcher for its own parent session.

## What the table shows

| column | meaning |
|--------|---------|
| slot | terminal/worktree key (number or slug) |
| MR | `!<number>` once the MR/PR exists |
| term | tmux window index, or the agterm session-id prefix |
| session | ▶️ running / ⏸ idle-wait (snapshot diff) / ⛔ no terminal — or, when a motionless slot's reason is known, `⏳ rate-limited`, `⏳ overloaded`, `✅ finished` or `🙋 needs you` (Step 2). `🧹 torn down` means this tick removed the slot's worktree, whose terminal was already gone (Step 6) — it is the report's own act, not something the child did to itself. `❔ unreadable` means a capture came back empty this tick: no motion verdict, and STALLED does not fire on it; the clock keeps its start across it (a supervision gap still restarts it), and a slot that is unreadable and has not been seen to move for longer than the stall threshold (with no open escalation) raises its own 🛑 UNREADABLE block, which names the backend read as what failed and bypasses `--only-changed` |
| MR state / stage | forge state (opened/merged/closed) + shipit's pipeline stage. A trailing `· completion unreadable` means the slot graph could not answer for this slot — on a Mac, usually no bash >= 5 installed beside `/bin/bash` (the README's Requirements) — so the slot's glyph stays `active` whatever the forge says; the run prints one stderr line naming the cause |
| esc | open escalations for this slot |
| ctx | child context usage as `<pct>% · <tokens>`, read from its transcript; `⚠️` ≥65%, `🛑` ≥80%. A bare `<pct>%` is the client's own footer figure, used when no transcript was found. Two non-readings, neither meaning healthy: `—` = nothing measurable yet; `❓` = no window this script can defend asserting the figure against, in two forms with different remedies — `❓ <=92% · 185k` is a bound over the sizes it knows — not a ceiling on the truth — fixed by naming the window with `SHIPYARD_CTX_WINDOW`; `❓ 1240k` is past every window it knows, fixed by a new `CTX_WINDOWS` entry (Step 5) |
| last line | last meaningful line of the screen |

⏸ idle-wait is **normal** for shipit: it waits on CI or on a self-review round and re-wakes
itself. Never read idle as "it died" — the only completion signal is a merged (or closed)
MR. A child blocked on an escalation also looks idle — or reads `✅ finished` / `🙋 needs you`
when its stage says so; either way the `esc` column is what tells you it is waiting on *you*.
A child at its context ceiling looks idle too, with `esc —`, and so
does one that simply left its own next instruction unsubmitted in the input box — the `ctx`
column and the diagnosis order in Step 5 are what separate those three. `/shipit` never waits
for an approval, so a session parked for a long stretch with a green pipeline and no
escalation is worth a look — though the report now names `needs-human` and `ready-to-merge`
itself, in the `session` column and in its own block, rather than leaving you to check the
stage (Step 2).

## There is no companion reviewer session

This skill once had a twin that ran a separate `/review` session against each push, and the
two coordinated only through forge state. **That pairing is retired.** `/shipit` reviews its
own work with subagents, so a `shipyard` run needs nothing beside it, and starting a second
session to review the first does nothing for the pipeline.

The reason to say so out loud: the retired design is the one that produced this skill's
worst failure — a child parked in a stage that waited for a reviewer nobody had started,
looking exactly like a healthy wait. If you ever find yourself launching a second session
to unblock the first, that is the bug, not the fix.

Children of other kinds can still share one container: a slot is keyed by name
(`ship-<slot>`), so unrelated sessions in the same workspace or tmux session do not
collide with it.

## Files

| file | role |
|------|------|
| `shipyard-agent.sh` | agent-runtime adapter over the shared per-kind module: WHICH kinds shipyard admits, its environment propagation and scrub list, the codex and agy worktree, where agy finds `shipit`, and the child's bootstrap sentence |
| `agent-adapters.sh` | vendored copy of the shared per-agent-kind adapters (`shared/adapters/agent-adapters.sh`): how a kind is started, how a skill is referenced in it, which kind is running the parent, plus `adp_turn_state`/`adp_delivery_verdict` — the ONE place a client's turn marker is spelled |
| `shipyard-backend.sh` | the agterm/tmux abstraction — every terminal operation goes through it |
| `shipyard-lib.sh` | mailbox paths, slot resolution, payload input, the child env preamble |
| `shipyard-continuity.sh` | capacity retry and paused-goal continuity for a Codex parent in agterm |
| `shipyard-ctx.sh` | the ctx column: reads a child's transcript, infers its window, bands it |
| `tests/run-all.sh` | the shipyard script suite — run by hand: `bash <SKILL>/tests/run-all.sh` |
| `shipyard-launch.sh` | start a child: slot, protocol, launcher, container |
| `shipyard-admission.sh` | the pre-launch admission gate: concurrency cap + macOS memory-pressure |
| `shipyard-report.sh` | the status table + stall watchdog + sidebar glyphs + the teardown of a finished slot |
| `shipyard-escalations.sh` | the escalation view (`--new` for the fast monitor) |
| `shipyard-ask.sh` | CHILD side: raise a question / decision / notice |
| `shipyard-answer.sh` | PARENT side: answer one |
| `shipyard-tell.sh` | PARENT side: speak first, into the child's terminal |
| `shipyard-compact.sh` | compact a child AND put it back to work |
| `shipyard-down.sh` | teardown after a merge — by hand, and the one the report calls for you |
| `shipyard-finish.sh` | CHILD side: once shipit records `done`, close the child's own terminal (no arguments) |

## Reminders

* Do not tear a terminal/worktree down before the MR is actually merged — shipit re-wakes
  itself and continues after an idle pause (Step 6). The report will do it for you only once the
  merge, shipit's own stage and a corroborated-absent terminal all agree; it never forces, and
  what it declines it names. A slot whose terminal is still up is never torn down for you: a
  finished child closes its own (`shipyard-finish.sh`), and one that did not is named in
  `🏁 FINISHED`, whose `shipyard-down.sh <slot>` you run on that tick.
* A merge that changes the shipit skill does not reach a child already running: send every running
  child one directive naming the changed section and what it now requires, before it reaches the
  stage that section governs (Step 4).
* glab: `OAUTH_TOKEN` must be unset (the scripts do that themselves); the host comes from
  the origin remote.
* The scripts are runnable by hand from a shell too — nothing here needs the skill runtime
  to be useful.
* The mailbox directory (`.git/ship-escalations/`) and the slot prefix (`ship-<slot>`) keep the
  `ship` prefix — the child skill's name before it became `shipit` — and that is deliberate: they
  are the protocol between a parent watcher and a `/shipit` child, so a rename of either skill
  must not touch them. A live run's mailbox is the one place where renaming would orphan work
  already in flight.
