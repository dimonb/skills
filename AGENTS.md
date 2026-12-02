# AGENTS.md — law for this repo

Binding on every agent and every human working here. Where this file and a skill disagree,
this file wins.

## What this repo is

A **portable skills/plugin repository**: agent skills packaged so that the same checkout can
be installed as a plugin marketplace by **Claude Code** and by **Codex**. It ships nothing
machine-specific and nothing company-private, and it is intended to become a public GitHub
repository.

Layout, and the one rule that holds it together:

```
.claude-plugin/marketplace.json      Claude Code marketplace manifest
.agents/plugins/marketplace.json     Codex marketplace manifest
plugins/<plugin>/
  .claude-plugin/plugin.json         both manifests, one shared skills tree
  .codex-plugin/plugin.json
  skills/<skill>/SKILL.md            the REAL file — a plugin may hold several skills
.claude/skills/<skill>  -> symlink into plugins/
.agents/skills/<skill>  -> symlink into plugins/
```

**One source of truth per skill.** The packaged copy under `plugins/` is the only real file;
the two project skill directories hold symlinks so that a session opened here gets the
packaged skills without a second copy in git. `make check` enforces this.

**What the gate does and does not see under the two project skill directories.** It enforces the
rule above over **committed** content: a tracked entry there must be a symlink into `plugins/`,
and a packaged skill's own two link paths are asserted staged or not, because those paths are the
repo's. Anything else you keep there untracked — a scratch directory, a local skill of your own,
whatever another tool left behind — is your business: **every check but the two repo-wide scans
ignores it**, so its frontmatter, its name and its scripts are not the gate's concern, and it draws
a note rather than a failure. The two repo-wide scans still read it, deliberately: a leak or a
non-Latin script reds the gate wherever it sits, including in a file you never meant to commit,
unless that file is git-ignored.

That carve-out costs no coverage of anything this repo ships, because everything it ships lives
under `plugins/`, which is checked in full, untracked files included unless git-ignored: every
check that lists its files through git skips an ignored one as git does, the two repo-wide scans
included, since `git grep --untracked` honours `.gitignore` too. Failing on incidental local state
only ever blocked unrelated commits. One consequence worth knowing: `make check-test`
restores with `git checkout --`, so it refuses to run at all while any untracked file sits under
the paths it guards — `make check` is fine, but move your scratch directory before running the
other one. While it runs, its probes are in the tree, and a live probe looks exactly like one a
killed run left behind. So a run holds `check-test.running` in the worktree's git directory
(`git rev-parse --git-path check-test.running`), with its pid, for as long as it has anything in the
tree: read that before reverting anything probe-shaped. The file with a dead pid means the run was
killed, and `bash scripts/check-test.sh --recover` restores what it left — except for a few seconds
near the end of a live run, when the script's own marker probes fake a dead one or remove it. So
before reverting anything probe-shaped, marker or not, confirm no `check-test.sh` process is still
running in the worktree.

## Planning with GSD, and no per-change spec artifact

Two rules that fit together.

**No per-change spec artifact.** A single change is an issue, a branch, and a pull request —
nothing else gates it. There is no per-change spec tool, design doc, or proposal directory a PR
must clear before its diff is reviewed. Design discussion for one change belongs in its issue and
PR description, next to the thing it describes, and the independent adversarial review happens
wholly in the passes over the diff (a scope axis checks the change against what the issue asked).
This is deliberate for a repo of markdown and shell, and the bundled `shipit` skill discovers and
adapts to it.

**GSD for the arc across changes.** A multi-change effort — a refactor spanning many PRs — is
planned with GSD (`open-gsd/gsd-core`), a brownfield planning pipeline, under `.planning/`: a
grounded codebase map, `REQUIREMENTS.md` of capabilities with stable IDs, a phased `ROADMAP.md`,
per-phase `CONTEXT.md` (the decisions taken) and `VERIFICATION.md` (each requirement traced to the
PR that met it), a per-task `SUMMARY.md`, and a live `STATE.md`. It is committed — this repo's own
development record, versioned like the code it plans. There is no OpenSpec here; GSD fills that
role, and applied by hand (no `/gsd-*` CLI) it is the discipline that carries, not the ceremony:
ground the plan on the code before proposing, give every requirement a traceable ID, and name in
writing what you defer.

The two reconcile through one rule: **GSD's plan-phase output here is the GitHub issue.** A task's
atomic plan is its issue body — the same issue that is the per-change design surface above — so GSD
buys a roadmap and requirement-to-PR traceability without reintroducing a per-change spec artifact.
A PR is gated by its issue and its diff review, never by a `.planning/` document.

`.planning/` ships in no plugin and gates no PR, so rule zero's generic-reusability test no more
applies to it than to this file or the README — but, like them, it stays English and free of the
leaks the gate forbids (`make check` reads it, committed or not). Keep it current: a stale roadmap
is worse than none.

Do not introduce a per-change spec-artifact stage — a document a PR must clear before its diff is
reviewed — without changing this section first. Adding to the GSD `.planning/` roadmap is not that.

## Rule zero: everything here is generic

**This repository ships generic skills.** Nothing tied to one machine, one company, one
project, one forge or one person belongs in a tracked file — not as a value, not as a
default, not as an example, not in a comment, and not hashed or split up to hide it.

The test to apply to every line before committing it: *would this still be correct in someone
else's repository, on someone else's machine, in another timezone, on the other forge?* If
not, it is not generic, and it goes.

Two things this rule does **not** forbid, because a published package cannot exist without
them: the **publisher's identity** where a manifest requires it (`author`, `homepage`,
`repository`, the marketplace name, the copyright line), and **this repository's own
coordinates** in its install instructions. Those describe who ships the thing, not the
machine it was built on. Everything else is in scope, including comments and examples.

Machine- or person-specific configuration is an **environment variable, never a default**. A
hardcoded default for a personal tool-config directory is both a leak and a functional bug:
everyone else's run silently points at a directory that does not exist.

The leak gate is subject to this rule too, and that shapes what it can be. It carries only
*structural* patterns — absolute home paths, personal config-directory shapes, e-mail
addresses, token and key shapes, hardcoded timezones — which are wrong in anybody's repo, and
it depends on no untracked file. It deliberately does **not** carry a list of anyone's private
names: guarding a private name belongs to the machine that knows it, as a global hook or a
secret-scanner config, not to one repository's gate. Writing such a list into the gate would
also publish it, which is the failure it was meant to prevent.

So the gate catches the *shapes*, and rule zero — absolutely, by judgement, on every line —
catches the names.

## The two skills, and how they relate

**`shipit`** drives one change end to end: issue, branch, implementation, its own review
battery, hand-off. It works on GitHub or GitLab and discovers the repo it is pointed at
rather than assuming one.

**`shipyard`** runs a fleet of `shipit` sessions — one background terminal and one git worktree
per change — and carries their escalations back to the human. It launches the matching child
runtime and its `shipit` invocation: Codex launches Codex with `$shipit`, while Claude Code launches
Claude Code with `/shipit`. It launches nothing else, so it is useless without `shipit`. In Claude
Code that dependency is declared in its manifest (`"dependencies": ["shipit"]`, which the CLI
resolves); **Codex has no equivalent field**, so there it holds only because the docs say so.
No gate check reads that `dependencies` value against the marketplace either, so a rename that
misses it stays green until a real `claude plugin install shipyard@…` fails: it is kept by
judgement.

The **escalation mailbox** lives in the shared git directory, at `.git/ship-escalations/`, so
the same path resolves from the main worktree and from every child worktree, and it is never
committed. That directory and the `ship-<slot>` terminal and worktree prefix kept their names
through the `sh` → `shipyard` rename and the `ship` → `shipit` rename **on purpose**: they are
the protocol between a watcher and a `/shipit` child, not either skill's own surface, and
renaming either would orphan the mailbox of a run already in flight. The same holds for the
`ship-review` marker that opens every comment `shipit` posts on a PR/MR: renaming it would make
every record an earlier run posted read as a person's comment, which holds the change.

## The shared engine, and how thin the skills stay

`shipyard` and `council` sit on a **shared engine**: one canonical module per concern under
`shared/<mod>/`, vendored into both plugins and held byte-identical by the gate (`shared/driver`
the terminal backend, `shared/adapters` per-agent-kind launch and client knowledge,
`shared/policy` escalation disposition, `shared/flow` the step graph, among others). The vendoring
exists because a Codex plugin cannot depend on another plugin, so a symlink cannot cross that
boundary; `scripts/sync-driver.sh` writes the copies and the drift check reds if any diverges.

**The rule: what BOTH skills need goes into the shared engine, so each skill stays as thin as it
can be.** A skill should hold its own operator surface and its own policy, and as little else as
possible. Two implementations of one question is the defect the engine exists to remove — that is
what DRV-01/02 were for, and it is the standing test for any new code that answers a question the
other skill also asks.

Three failure modes this has actually produced, kept because each cost a decision:

* **"Only one skill needs it" is a claim about the other skill, so go and check it.** A turn-state
  read was placed in `shipyard`'s own lib on the stated grounds that both consumers were
  shipyard's. They were not — `council say` had the same gap, unlooked-for. Grep the other skill
  before asserting it does not care.
* **The right shared module is the one that owns the KIND of knowledge, not the nearest one.** A
  client's footer string belongs with per-agent-kind knowledge, not in the module that abstracts
  agterm-vs-tmux; the terminal backend does not know what a client renders.
* **Sharing must not be bought with plumbing.** Do not thread a parameter through every caller to
  earn a shared home when it changes nothing today. Prefer the thinner surface and document the
  seam where the constant lives, so the parameter arrives on the day it means something. "Shared"
  and "lightweight" are the same instruction, not a trade.

A module reached by only one skill is not wrong — `shipit`'s own machinery is nobody else's — but
it stops being defensible the moment the other skill grows the same need.

## Reading a child's screen: anchor on chrome, never on anything it can type

Both skills decide things by reading a terminal an agent is driving — is a turn running, has a
message been queued, is this child waiting rather than wedged. That read has one failure mode, and
it has now appeared three times in three separate changes, each time in the direction that hurts:

> **Any predicate that reads a child's screen is forgeable by a child whose work IS that
> predicate.**

The screen holds four things the reader must keep apart: the client's own **chrome** (footers,
service lines, composer placeholders), the **transcript** of what the agent said, **tool output**,
and the **composer** — which, after the supervisor types into it, holds the supervisor's own text.
Only the first is evidence. The other three are things a child can put on screen by doing its job,
and a child working on shipyard or council does exactly that: it writes the marker into a file, it
quotes the phrase in its own prose, it displays the plugin's source.

So the rule is: **anchor on a shape the child's own output cannot produce** — a known glyph in
column one, the last non-empty line, a placeholder that by construction renders only in an empty
box — and never on a substring that could appear anywhere. Two corollaries, both learned the hard
way:

* **Derive the anchor from a captured pane, and commit the capture.** Reasoning about what a client
  renders has been wrong every time it was checked: the two agent kinds put the same hint in
  different places, and a line that looked like a client banner turned out to be one kind's chrome
  for something else entirely. A fixture built from the same expression it guards proves nothing —
  that one shipped, briefly, and was caught by its own author.
* **Too tight is not the safe direction either.** An anchor that misses a real running turn makes
  the commonest healthy path raise the alarm, and an alarm that fires on the normal case is one the
  operator learns to ignore — which costs more than the bug it was added for.

When no anchorable shape exists, the honest answer is to drop the arm. An exemption you cannot
evidence is worth less than not having it, and a classifier that is right about two states beats
one that guesses at five.

## Your own configuration hides the path everybody else runs

A supervisor's instrument has a default path and an override. The moment you set the override in
your own fleet — because you know your setup and the exact reading is nicer — **the default path
stops being exercised by the only person maintaining it.** It is then live code for every user and
dead code for its author, which is the worst of both: it ships, it is reasoned about, and it is
never once observed.

Measured here. The `ctx` column infers a child's context window, and this repo's planning record
carries "monitors carry `SHIPYARD_CTX_WINDOW=1000000`" as a standing rule. A change to that
inference was written, self-reviewed and escalated by a session that had set that same override in
both of its own monitors an hour earlier. The change removed the ceiling alarm outright for the
default deployment — every fleet that has *not* set the override — and nobody felt it, because
nobody involved was running that path. Five independent review axes found it; the author's own
verification, run on the author's own configuration, had come back clean.

So: **when you change a thing that has an override, unset the override and read the result.** And
when you write the advice "just set X" into the docs, notice that you have described the reason the
code under X will rot. The gate cannot see any of this, and neither can a test suite that inherits
your environment — which is why this repo's ctx suite unsets `SHIPYARD_CTX_WINDOW` in its helpers
and why that line is load-bearing rather than tidiness.

## Untrusted evidence may annotate an operator-facing signal, never suppress one

Both skills let an operator's alarm, glyph, exit code or push be shaped by state that an agent
under supervision can write — a roster field, a container pin, a pane, a timestamp. That is fine
for *informing* the operator and never for *deciding whether they are told at all*.

> **For each thing a supervisor reads, ask what decides whether it APPEARS.** A peer-writable value
> that changes how a line reads is acceptable. One that decides whether the line exists is the
> supervised party holding the switch on the supervision.

Three instances, all measured, all caught by review rather than by the author:

* a stall classifier read off the pane granted a WAITING *exemption*, and the exemption was enabled
  by peer-writable room state — so a seat could silence the supervisor's alarm **about itself**;
* the fix unsuppressed the **alarm** and left the **push** — the same event's other output — gated
  on that same state for another round. Hence *per output*, not per feature: the first draft of this
  rule said "alarm", was applied to the alarm, and missed the push;
* a later change added a "terminals still up" alarm that one in-room write removes outright — the
  very incident the alarm existed to report.

**The room is not a trust boundary** (see council's SKILL.md), so this is not a hypothetical about
a hostile participant: an ordinary agent writes room state as part of doing its job.

Where suppression cannot be prevented outright — because every input is state the supervised party
can reach — make it **self-revealing** instead: arrange that the only way to silence the signal is
to write something the supervisor sees anyway. Weaker than preventing it, and much stronger than
pretending it is prevented. Say at the code which of the two you achieved, and name the routes that
still bypass it; a guard whose limits are undocumented gets trusted past them.

The gate cannot see any of this.

## How work happens here

One change is one issue, one branch, one pull request:

```
issue -> branch -> PR -> the review battery over the diff -> ready-to-merge -> a human merges
```

The review battery is `shipit`'s own: read-only subagents on parallel axes, every blocking
finding put to a skeptic that tries to refute it, and a bounded number of fix rounds. Nothing
external clears a stage, and no stage waits on an actor nobody starts. What ends a change is a
**human merging it** — a clean self-review is a better first pair of eyes, never a second one.

Design discussion for a change belongs in its issue and PR description; the multi-change arc
is tracked in GSD's `.planning/` roadmap. There is no per-change spec artifact (above).

### Small changes go without ceremony

That path is for changes that alter **behaviour**. A change whose whole content a reader can check
at a glance does not need an issue, a branch or a pull request: commit it straight to `main`.

The qualification is a **test, not a size**, because "small" is a judgement an author makes about
their own work, and this repo has measured how that goes — the defects that cost the most here were
one-line diffs their authors were confident about. All three must hold:

* **it changes no behaviour any user or agent could observe** — a comment, a stale count, a typo, a
  prose correction, or a CI step that changes how the gate is *run* and not what it *asserts*;
* **`make check` is green** — that is not waived by anything on this page;
* **one `git revert` undoes it completely**, with nothing else to unwind.

Fail one and it takes the full path. "It is only a few lines" is not one of the three, and neither
is "I am confident": a change that touches what a script *does* is behaviour even when the diff is
shorter than this paragraph. When it is genuinely unclear which side a change falls on, that
uncertainty is itself the answer — open the issue.

The docs-only exception in the Rules below is the same instinct written as a path rule, and stays
as it is; this section is what it generalises to. Neither removes the owner's freedom to say
"commit it directly" about any particular change — that is a decision about one change, and it
does not move the line for the next one.

## How to add a skill

A plugin may hold **several** skills, so a new skill usually joins an existing plugin rather
than creating one. Either way:

1. `plugins/<plugin>/skills/<skill>/SKILL.md` — frontmatter `name` must equal the directory
   name. Scripts and `references/` live beside it.
2. For a **new** plugin only: `plugins/<plugin>/.claude-plugin/plugin.json` and
   `.codex-plugin/plugin.json`, both named after the directory; the Codex one needs
   `"skills": "./skills/"`. Add a `README.md` — it travels with the plugin when installed.
3. Both dogfooding symlinks: `.claude/skills/<skill>` and `.agents/skills/<skill>`, each
   pointing at `../../plugins/<plugin>/skills/<skill>`.
4. For a **new** plugin only: register it in **both** marketplace manifests —
   `.claude-plugin/marketplace.json` and `.agents/plugins/marketplace.json`. The gate fails if
   the two disagree or if either disagrees with `plugins/` on disk.
5. `make check`.

## A knob that makes a test fast can change what the test measures

Both suites now shrink production intervals through knobs so a faked backend does not pay a wait it
has no use for. That is the right shape, and it has one failure mode which is not "the default got
changed" — the gate asserts each default now — but the **value chosen for the tests**:

> **A per-process interval is not a per-process cost.** Pick the smallest value that works on one
> test and you have picked it for however many processes the suite runs at once, each paying
> whatever its loop body costs per iteration.

Measured, in the change that introduced the knobs. The council keeper's loop body forks TWICE per
iteration — a command substitution and a `sleep` — and a parallel run of that suite has about
**38 keepers alive at once**, counted with `ps` during one. At the issue's suggested "hundredths of
a second" that is roughly **1500 polling forks a second** against 15 at the production period. The
keepers saturated the run queue of the box they were being timed on, and the visible symptom was
not slowness: it was canary-reap cases failing because a keeper could not be scheduled to notice
its own owner's death inside a **sixty-second** ceiling. A/B on one box, parallel suite: 2 of 2
runs red at 0.05, 2 of 2 green at the production 5. Shipped at a tenth of production rather than
the hundredth first tried — nine tenths of the win at a tenth of the churn.

So when you add or shrink a timing knob for the tests' benefit: **multiply by the concurrency and
by the loop body's cost before choosing**, and check `ps` during a full parallel run rather than
one file's stopwatch. And be slow to read a test that fails after such a change as a test that was
always fragile — some of them are, and some of them are reacting to load the change itself created.
Telling those apart needs the A/B, not an argument.

The gate cannot see any of this.

## A helper that signals a list of pids bounds the list

A test cleanup built "the child's children" with a parent-pid `pgrep` and no pattern, which on macOS
ignores the parent filter and prints every pid on the machine (680 where it was measured); the
helper passed the list to `kill -9` and killed every process the user owned, on every resume of the
slot that carried it. So **a helper that signals a LIST of pids refuses pid 1 and refuses a list
longer than the handful it could plausibly own** — the list is exactly what a wrong lookup inflates,
and a guard that only rejects empty, `0` and non-numeric entries passes every one of them. Look
children up with `ps -A -o pid= -o ppid=` filtered by awk on the parent column, which behaves the
same on both platforms. `make check` (check 14) reds the no-pattern `pgrep`/`pkill -P` shape in the
shell files it scans; a list built any other way it cannot see, so the bound is carried by judgement.

## How to verify a change for real

```bash
make check        # the static gate + every fast suite (~9s); run before every commit
make test         # every suite's fast subset — the Makefile carries the measured figure
make check-test   # proves the gate's assertions actually fail when violated (needs a clean tree)
```

`make check` stays fast because it does not run the shipyard or council suites — those are too
slow for a per-commit gate. What it DOES enforce for **every** suite, statically, are the
**three ways a suite can silently stop running** — separate failure classes, separate checks:

* **Registration** — a test file that stops being listed in its `run-all.sh` reds `make check`
  (`scripts/check.sh` check 10).
* **Invocation** — a suite whose `run-all.sh` is named by no `Makefile` recipe reds too
  (check 12). Either target counts, so the fast/slow split stands.
* **Declaration** — a suite on disk that is missing from `check.sh`'s `$GATED_SUITES` reds as well
  (check 12 again), because check 10 only visits what that list names. Without this one, a suite
  could be Makefile-wired and never registration-checked.

The three are one list cross-checked both ways: `$GATED_SUITES` is a hand-maintained declaration,
and check 12 asserts every runner on disk appears in it while check 10 walks it against disk.
Deriving the list from disk instead would make disk the authority, so a suite deleted or renamed
wholesale would silently leave the list — the same coverage loss these checks exist to catch.

**Adding a suite therefore means two edits, and the gate reds until both are done**: add it to
`$GATED_SUITES` and invoke its runner from a `Makefile` recipe. That is deliberate. All three
classes are live history rather than theory: `shared/policy/tests` was missing from the list AND
from both targets from the day it landed, so it ran in no automated invocation at all — green when
run by hand, gated by nothing, for as long as it existed (#111).

`make check` also runs the suites its `check:` recipe lists — today every suite under `shared/`,
all fast and pure — so a regression in any of them reds a commit. What keeps a suite in that recipe
rather than only in `test:` is one `scripts/check-test.sh` probe per suite (the 30* family), added
by hand with the suite; nothing checks that a new shared suite got one. CI always runs the static gate directly (`bash scripts/check.sh`), not `make check`,
which would execute the shared suites even for prose-only changes. `scripts/ci_paths.py`
selects runtime suites from the full PR merge-base diff or push before/after range:
shared changes run all runtime suites, operational shipit/shipyard/council content includes
markdown protocols and adapter integration callers, and unknown paths/history plus CI or
gate infrastructure changes run full coverage. Generic README and api-design prose and
manifests need static validation without unrelated runtime suites. The classifier's Python
regressions run locally in `make check` (with a mutation probe proving invocation) and in
CI when gate/test infrastructure changes.

The stable `make check + test` and macOS floor job names remain. The latter runs its
existing bash 3.2 files when operational/shared coverage is selected and completes without
test steps otherwise. The separate concurrent `check-test.yml` runs on every PR and main push
without outer paths filters (asserted by check 13), avoiding GitHub's 300-file limit, while its classifier step selects the full mutation
suite for gate/Makefile/workflow/test-infrastructure or unknown changes. Plugin content
and shared changes do not re-prove the gate's implementation. The policy is tested, but
new cross-plugin runtime dependencies still need an explicit classifier update; static
validation does not infer arbitrary shell or markdown dependencies.

Then install it the way a user would, from this clone, in whichever agents the change affects
(exact commands are in the README):

```bash
claude plugin marketplace add .  &&  claude plugin install <plugin>@dimonb-skills
codex  plugin marketplace add .  &&  codex  plugin add     <plugin>@dimonb-skills
```

**Tear both down afterwards** — remove the plugin and then the marketplace in each CLI. A
local marketplace left registered points at a working-tree path: it shadows the published
version, and it breaks outright once the branch or worktree goes away.

A claim that something installs, or that a command exists, is only worth making after running
it. Say in the change which parts you verified by running and which you reasoned about.

## Rules

* **Never commit or push to `main`** except docs-only changes (`README.md`, `AGENTS.md`,
  anything under `docs/`, and the GSD planning record under `.planning/`). Everything else lands
  through a pull request on a branch named `feat/`, `fix/`, `docs/`, `chore/`, `refactor/` or
  `test/`.
* **`make check` must pass before every commit.** Extend it as the repo grows: a rule this
  file states and the gate cannot check is a rule that quietly stops holding.
* **One logical change per commit**, Conventional Commits.
* **Every issue and pull request carries labels** — one kind (`bug`, `enhancement`,
  `documentation`, `security`) and one `area:`. Reuse an existing label; report anything you
  create. Each `area:` label's description on the forge lists the paths it covers — pick the
  area by that list, and update it when a path moves. The gate cannot see the forge's labels,
  so that list is kept by judgement alone.
* **Do not self-merge without the user's go-ahead.** A clean self-review is a better first
  pair of eyes, not a second one.
* **No attribution footers of any kind** in commits, pull requests, issues, comments or
  changelog entries. No "generated with", no co-author trailer, no reaction footer. Author
  all outward-facing text fresh, in a neutral voice.
* **English everywhere** — issues, pull requests, comments, code, docs. Multiline bodies go
  through a file, never an escaped newline inside a quoted argument. `make check` enforces the
  *script*: a non-Latin character fails the gate, in an untracked file as much as a tracked one
  (the leak check has the same reach, and for the same reason). Latin-script prose that is
  not English it cannot see, so that half is judgement — and a whole plugin once shipped its
  protocol and its decision records in another language before anything said so.
* **Rule zero, restated as a commit rule:** no absolute home paths, no personal e-mail
  addresses, no internal hostnames, no private project names or slugs, no internal issue or
  merge-request numbers, no tokens or credentials of any kind. `make check` enforces the
  structural cases; judgement covers the rest. **Every example is a placeholder** — an
  anecdote's lesson is generic, its identifiers are not, so keep the lesson and invent the
  identifiers.
* **Rule zero also governs commit messages, PR and issue bodies, and comments** — not just
  tracked files. A commit message cannot be scrubbed later without rewriting history, so a
  private name used to *explain* removing a private name undoes the removal permanently. Name
  the shape of the thing, never the thing.
* **If the gate cannot check a rule, say so where the rule is stated.** A rule this file
  states and the gate cannot see is carried by judgement alone; pretending otherwise is how a
  green gate gets read as coverage. Adding a check is better than adding a caveat — and a new
  check needs a probe in `check-test.sh`, or it may be vacuous and nothing will ever say so.
* **A skill's documented behaviour must match the skill.** These files are read by agents as
  instructions, so a stale copy of a command, a flag, or a state name is not a documentation
  bug — it is a defect that makes an agent do the wrong thing confidently. Prefer pointing at
  the authoritative place over copying from it.
* **Never write an absolute — "only", "the one place", "from nowhere else" — without grepping
  the tree for it first.** This has now been the same defect three times in two days, and always
  with the same authorship: the change that *adds* the second path is the one that writes the
  sentence claiming there is none. While you are making something the primary source it feels
  like the sole one, and the sentence records the feeling rather than the tree. The cost is not
  cosmetic — a later agent reads the absolute as an invariant and "fixes" whatever contradicts
  it. All three instances were caught by a reviewer; the gate cannot see any of them. So: state
  the scope instead of the absolute — which consumer reads which value from where, and what the
  fallback is — so a reader who adds a third source is corrected by the sentence rather than
  misled by it. If an absolute is genuinely true and load-bearing, name the guard that keeps it
  true, or say plainly that nothing does.
* **The same applies to an absolute over a SOLUTION SPACE, and that shape is worse.** "No anchor
  works", "there is no way to do X", "every approach has this flaw" is a claim about a class of
  options, not about the tree, so grepping gives no purchase on it — you check it by enumerating
  the cases and testing each. And the damage lands differently: a tree-claim misleads a later
  reader, while this one misleads **you, now**, into deleting something that works. Its moment is
  the **revert justification**, written just after a fix has failed, when a class-wide claim does
  not feel like an untested universal — it feels like the lesson. That is exactly when it is least
  examined, by its author and by its reviewer. So **name the cases you actually checked, and the
  one you did not**: "wrong on both paths I tested" is worth writing, "wrong in every room shape"
  is not, because it forecloses the case that turns out to be different — and the difference is
  usually a mode, a flag or a default that makes one branch trivially correct. If the class really
  is closed, say what closes it. **Both halves of this rule govern reasoning artifacts, not only
  tracked prose** — code comments, commit messages, PR and issue bodies, review findings. The
  sentence arguing to remove something is the one most worth checking and the one least likely to
  be. Measured: a revert justified by such a claim reinstated the very freeze its change existed to
  fix, in two of three shipped scenarios, and shipped a test pinning the loss as correct. The
  counterexample was one case branch away, and the sentence had been read and agreed with by both
  the author and the supervisor before a reviewer caught it. The gate cannot see any of this either.

## When a rule here is wrong for the case in front of you

Every rule above was written after something cost. That is the reason to follow them and it is also
the reason this section exists: a rule written from the cases somebody already hit cannot have
anticipated every case, and an agent that follows a rule into a stupid outcome has served the
letter of this file and nothing else. So **a rule here may be deviated from** — under a procedure,
not under a feeling.

**First, the thing that is not a deviation at all.** If a human is reachable, ask. The owner saying
"commit it directly" about one change is an instruction, not an exception, and it moves nothing for
the next change. This section is for the unattended case — a `shipit` child with nobody in its
terminal, a scheduled run, a session that would otherwise stall waiting for an answer nobody is
coming to give. Where escalating is possible, escalating beats deviating, every time.

**The bar, and it is a test rather than a judgement.** All four:

* **Name the rule and name the concrete cost of following it here.** Not "this seems unnecessary",
  not "it is only a small change" — what specifically goes wrong, in this case, if the rule is
  obeyed. A cost you cannot state in a sentence is a cost you have not established.
* **Check that you are not standing in the case the rule was written for.** Each rule above carries
  its incident; read it. The most expensive defects measured in this repo were one-line diffs whose
  authors were confident, and confidence is precisely the feeling these rules exist to overrule.
* **Say so in the artifact, where a reader of that artifact will see it** — the commit message, the
  PR body, the review record. Not only in a session transcript that ends. A deviation nobody can
  find later is indistinguishable from not having known the rule.
* **File the rule's defect.** If a rule was wrong here it will be wrong again: it needs a bound, an
  exception, or a rewrite. Put that where the rule is stated, with this case as the evidence. A
  deviation that leaves the rule untouched is one the next agent has to rediscover.

**What may never be deviated from**, because the failure is irreversible or reaches outside this
repo, and no in-the-moment judgement can undo it:

* **Rule zero.** A leak that is committed cannot be un-published, and a commit message cannot be
  scrubbed without rewriting history. There is no case where publishing a private identifier is the
  reasonable call.
* **The attribution rules.** They are the owner's standing instruction, not this repo's to waive.
* **`make check` green before a commit**, and **English everywhere**. Both are cheap to obey and
  both have already been silently broken once by somebody sure it did not matter.
* **Anything that merges, pushes, closes or deletes on somebody else's behalf** without the
  go-ahead that act requires.

**And the trap, which is this section itself.** It is the most dangerous paragraph in this file,
because it is the one an agent reaches for exactly when a rule is inconvenient — and inconvenience
is what a load-bearing rule feels like from the inside. A rule that is tedious, slow, ceremonial or
annoying is not thereby wrong; that is the rule working, and the cost is the point. If the reason
to deviate is that following it would take longer, the bar above is not met and the answer is no.
The cases this section is for are the ones where obeying the rule produces a **worse outcome by the
rule's own purpose** — not a slower one.
