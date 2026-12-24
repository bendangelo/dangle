# Skip Agents and Usage Exhaustion Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let dangle skip selected agents, and stop retrying / stop the night when an agent is out of usage by quarantining that agent for the run while continuing plans that use other agents.

**Architecture:** Add resolved-agent matching helpers next to `resolve_agent`, then filter plans before claiming in `cmd_run` using `--skip`/`SKIP_AGENTS` plus a run-local unavailable-agent list. `not_run_reason` gains a `usage <error>` class for quota/credit/weekly-limit errors; the plan loop records the base agent as unavailable, does not retry it, and continues. README/help document both.

**Tech Stack:** POSIX `sh` single script `bin/dangle`; end-to-end shell tests in `test/run.sh`; shellcheck (`bin/check`).

**Spec:** `docs/superpowers/specs/2026-12-24-skip-agents-and-usage-design.md`

## Global Constraints

- POSIX `sh` only; no bashisms (CI runs shellcheck `-s sh -S warning -e SC3043` on Linux).
- Tests are end-to-end checks added to `test/run.sh`; `test/run.sh` must pass both normally and with `DANGLE_TIMEOUT_BIN=none`.
- Keep existing behavior and test wording: transient provider errors (`429`, `529`, overloaded, rate limit) still retry after `RETRY_WAIT`; setup errors (`agent exited 2: ...`) still show `NOT RUN  agent exited 2: ...`.
- Do not change `skill/SKILL.md`; `bin/dangle skill --print` is diffed against it in `bin/check`.
- Match skip/usage agent by resolved base name (`claude` covers `claude:opus`, `claude:sonnet`, aliases resolving to them, and bare models using the default agent); an explicit `name:model` skip pattern matches only that resolved label.

## Review Focus

- `--skip`/`SKIP_AGENTS` matching through `ALIAS_*` and bare-model default fallback: a plan naming an alias or bare model must be skipped when its resolved agent matches.
- `--skip claude:opus` must not skip `claude:sonnet`; a name without `:` must skip every model of that agent.
- A plan skipped before claiming must stay queued, leave no worktree/branch, and dependents must wait for it rather than run.
- Usage/credit/quota errors must not wait through `RETRY_WAIT`, and `Credit balance is too low` from the event stream must be treated as usage too.
- After an out-of-usage base agent is quarantined, later plans using that agent are skipped while plans using another agent land; exit status stays 1 because the first plan was NOT RUN.

---

### Task 1: `--skip` agent filtering

**Files:**
- Modify: `bin/dangle` (agent helpers near `resolve_agent`; option parsing/queue/dry-run in `cmd_run`; `usage`)
- Modify: `test/run.sh` (skip tests near the provider-error tests)
- Modify: `README.md` (Run options, Configuration, environment override line)

**Interfaces:**
- Produces:
  - `expand_alias <spec>` prints `spec` with `ALIAS_` names expanded (up to 5) preserving extra args and model suffix.
  - `agent_label_of <spec> <fallback>` prints the resolved label (`claude:opus`, custom command first token) or returns 1 if unknown; does not call `die`.
  - `agent_skip_reason <spec> <fallback> <skip patterns> <unavailable bases>` prints one of `agent <name> is out of usage`, `agent <pattern> skipped`, or returns 1.
- Consumes: existing `preset`, `cfg`, `resolve_agent`.

- [ ] **Step 1: Write failing tests in `test/run.sh`**

Add a fake `claude` wrapper near the fake agent setup:

```sh
mkdir -p "$tmp/bin"
cat > "$tmp/bin/claude" <<EOF
#!/bin/sh
exec "$tmp/agent" "\$@"
EOF
chmod +x "$tmp/bin/claude"
```

Add these cases after the existing provider-error tests:

```sh
repo skipagents
printf 'ALIAS_fast=claude:sonnet\n' >> .dangle/config
plan 010-a.md a.txt '<!-- dangle: agent=claude:opus -->'
plan 020-b.md b.txt '<!-- dangle: agent=fast -->'
plan 030-c.md c.txt
commit
PATH="$tmp/bin:$PATH" "$DANGLE" -y --skip codex,claude > "$tmp/out" 2>&1; rc=$?
check "--skip NAME with commas skips that agent's models and aliases, leaving plans queued" \
  '[ ! -f a.txt ] && [ ! -f b.txt ] && [ -f c.txt ] && [ -f plans/010-a.md ] && [ -f plans/020-b.md ] && grep -q "010 skipped  (agent claude skipped)" "$tmp/out" && grep -q "020 skipped  (agent claude skipped)" "$tmp/out" && [ $rc = 0 ]'

repo skipexact
plan 010-a.md a.txt '<!-- dangle: agent=claude:opus -->'
plan 020-b.md b.txt '<!-- dangle: agent=claude:sonnet -->'
commit
PATH="$tmp/bin:$PATH" "$DANGLE" -y --skip codex --skip claude:opus > "$tmp/out" 2>&1; rc=$?
check "--skip NAME:MODEL skips only that exact resolved agent, and --skip repeats" \
  '[ ! -f a.txt ] && [ -f b.txt ] && grep -q "010 skipped  (agent claude:opus skipped)" "$tmp/out" && ! grep -q "020 skipped" "$tmp/out" && [ $rc = 0 ]'

repo skipdefault
printf 'AGENT=claude:haiku\nSKIP_AGENTS=claude\n' >> .dangle/config
plan 010-a.md a.txt
commit
PATH="$tmp/bin:$PATH" "$DANGLE" -y > "$tmp/out" 2>&1; rc=$?
check "SKIP_AGENTS skips a plan falling back to the default agent" \
  '[ ! -f a.txt ] && [ -f plans/010-a.md ] && grep -q "010 skipped  (agent claude skipped)" "$tmp/out" && [ $rc = 0 ]'

repo skipdry
plan 010-a.md a.txt '<!-- dangle: agent=claude:opus -->'
plan 020-b.md b.txt
commit
"$DANGLE" -n --skip claude > "$tmp/out" 2>&1
check "--dry-run marks the plans --skip would skip" \
  'grep -q "010 .*agent claude skipped" "$tmp/out" && grep -q "^  020 " "$tmp/out" && ! grep -q "020 .*skipped" "$tmp/out"'
```

Run `test/run.sh`; the new skip checks fail (unknown option / no skip).

- [ ] **Step 2: Implement resolved agent matching in `bin/dangle`**

Add `expand_alias` and rewrite `resolve_agent` to use it without changing `AGENT_CMD` / `AGENT_LABEL` results. Add `agent_label_of` (same alias loop via `expand_alias`, same preset/custom/bare-model fallback logic but print the label instead of setting globals or calling `die`) and `agent_skip_reason` as specified in Interfaces. Normalize comma skip lists with `printf '%s' "$skip" | tr ',' ' '`.

- [ ] **Step 3: Wire `--skip` into `cmd_run`**

Parse `--skip SPEC`, `--skip=SPEC`, accumulating comma/space-separated patterns (repeatable; missing arg dies with `--skip needs an agent`). Default from `DANGLE_SKIP_AGENTS` else `$(cfg SKIP_AGENTS)`. Normalize commas. In the dry-run loop and in the main loop after `id=$(plan_id "$f")` and before `claim`, compute the effective spec exactly as the run already does:

```sh
spec=${agent:-$(plan_field "$f" agent)}
spec=${spec:-$(cfg AGENT)}
```

If `agent_skip_reason "$spec" "$(cfg AGENT)" "$skip" "$unavailable"` prints a reason: increment `n`/`skipped`, print the plan title, `note_result "skipped  ($reason)"`, remove `f` from `pending` and `continue` (dry-run prints the plan line with `($reason)` and removes it from `pending`, without counting as landed). Ensure `unavailable` starts empty in `cmd_run` (Task 2 populates it). Update `usage` help with `--skip AGENT[,AGENT]` and `SKIP_AGENTS`/`DANGLE_SKIP_AGENTS`.

- [ ] **Step 4: Update README**

Document `--skip AGENT[,AGENT]` in Run options, `SKIP_AGENTS=claude` in Configuration, and `DANGLE_SKIP_AGENTS` in the environment-overrides line. State name vs `name:model` matching and that plans stay queued.

- [ ] **Step 5: Run tests and shellcheck**

Run `bin/check`. Expected: shellcheck clean, all tests pass, skill diff clean.

- [ ] **Step 6: Commit**

```bash
git add bin/dangle test/run.sh README.md
git commit -m "add --skip AGENT to leave an agent's plans queued"
```

---

### Task 2: Quarantine out-of-usage agents and continue

**Files:**
- Modify: `bin/dangle` (`not_run_reason`, `USAGE_ERRORS`/`not_run_words`; retry and NOT RUN handling in `cmd_run`)
- Modify: `test/run.sh` (usage tests; adjust the event-stream credit test to cover no retry)
- Modify: `README.md` (NOT RUN paragraph, configuration `RETRY_WAIT` wording if needed)

**Interfaces:**
- Consumes: `agent_label_of`, `agent_skip_reason`, `spec`/`unavailable` from Task 1.
- Produces:
  - `USAGE_ERRORS` regex constant.
  - `not_run_reason` prints `usage <error>` for quota/credit/weekly-limit errors, `provider <error>` for transient errors, `agent ...` for setup exits.
  - `not_run_words <reason>` strips `provider ` or `usage ` for display, leaving `agent ...` untouched so existing output wording stays.
  - `unavailable` in `cmd_run` is a space-separated list of out-of-usage base agent names.

- [ ] **Step 1: Write failing tests in `test/run.sh`**

Add after the provider tests:

```sh
repo usageout
printf 'RETRY_WAIT=1s 1s\n' >> .dangle/config
plan 010-a.md a.txt '<!-- dangle: agent=claude:opus -->'
plan 020-b.md b.txt '<!-- dangle: agent=claude:sonnet -->'
plan 030-c.md c.txt
commit
mkdir -p "$tmp/usagebin"
cat > "$tmp/usagebin/claude" <<'EOF'
#!/bin/sh
echo "You've hit your weekly limit · resets Dec 26, 1am (UTC) · out of usage credits"
exit 1
EOF
chmod +x "$tmp/usagebin/claude"
PATH="$tmp/usagebin:$PATH" "$DANGLE" -y > "$tmp/out" 2>&1; rc=$?
check "a usage error is not retried" \
  '! grep -q "trying again" "$tmp/out" && [ "$(grep -c "^=== " .git/dangle/logs/010.log)" = 1 ]'
check "the out-of-usage plan is NOT RUN with its words" \
  'grep -q "010 NOT RUN  You'\''ve hit your weekly limit" "$tmp/out"'
check "later plans for the same agent base are skipped and stay queued" \
  'grep -q "020 skipped  (agent claude is out of usage)" "$tmp/out" && [ ! -f b.txt ] && [ -f plans/020-b.md ]'
check "a plan for another agent still lands after usage exhaustion" \
  '[ -f c.txt ] && grep -q "1 landed" "$tmp/out" && ! grep -q "stopping: the agent could not run" "$tmp/out"'
check "the run still exits 1 when a plan was not run" '[ $rc = 1 ]'
```

Change the existing `nocredit` test's config line from `RETRY_WAIT=0` to `RETRY_WAIT=1s` and its check to:

```sh
check "an event-stream credit error is reported as usage and is not retried" \
  'grep -q "010 NOT RUN  Credit balance is too low" "$tmp/out" && ! grep -q "trying again" "$tmp/out"'
```

Run `test/run.sh`; the usage tests fail because usage is still retried/stopping.

- [ ] **Step 2: Classify usage errors in `bin/dangle`**

Define `USAGE_ERRORS` covering `weekly limit|usage limit|out of usage|out of credits?|credit|quota|billing|insufficient|spending cap` (case-insensitive via `grep -iE`). In `not_run_reason`, after extracting `err`, print `usage ...` when the error matches `USAGE_ERRORS`, otherwise `provider ...`. Add `not_run_words` and replace all `${NOT_RUN#provider }` display uses with `$(not_run_words "$NOT_RUN")`.

- [ ] **Step 3: Stop retrying usage errors, quarantine and continue**

In the retry `case $NOT_RUN`, add `usage\ *) break ;;` alongside `provider\ *) ;;` so no `RETRY_WAIT` sleep occurs. When a plan ends with `NOT_RUN` matching `usage\ *`, append its resolved base name (`label=${...}; base=${label%%:*}` via `agent_label_of "$spec" "$(cfg AGENT)"`) to `unavailable` before the result is noted. In the stop-night branch, do not stop for `usage\ *`; other plans continue (and Task 1 will skip ones using that base). Keep stopping for `provider *` and `agent ...` as before.

- [ ] **Step 4: Update README**

In the NOT RUN paragraph, state that usage/credit/quota errors are not retried, make that agent base unusable for the rest of the run, skip its later plans (they stay queued), and let plans with other agents continue; mention `--skip` there as the manual control.

- [ ] **Step 5: Run tests and shellcheck**

Run `bin/check`. Expected: shellcheck clean, all tests pass (including `DANGLE_TIMEOUT_BIN=none test/run.sh`), skill diff clean.

- [ ] **Step 6: Commit**

```bash
git add bin/dangle test/run.sh README.md
git commit -m "treat an agent's usage exhaustion as unavailable for the run"
```
