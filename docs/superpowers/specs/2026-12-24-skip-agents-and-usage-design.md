# Skip agents and handle usage exhaustion

## Intent

When Claude (or another agent) is out of usage, dangle currently treats the error like a
transient provider outage: it retries after `RETRY_WAIT` (`5m 15m`), then marks the plan NOT RUN
and stops the whole night, even when later plans use another agent. Also, there is no way to tell
a run to leave one agent's plans queued.

dangle should mark an out-of-usage agent unusable for the rest of the run, skip its plans, and
carry on with plans assigned to other agents. A `--skip` option should let a run skip an agent's
plans up front.

## Goals

- A usage/credit/quota error is not retried. It makes that agent's base name (`claude` for
  `claude:opus`, `claude:sonnet`, an alias to either, or a bare model using it as default)
  unavailable for the rest of the run. Its later plans are skipped and stay queued; plans using
  other agents still run.
- `--skip AGENT[,AGENT]` (repeatable), `SKIP_AGENTS=` and `DANGLE_SKIP_AGENTS=` skip plans whose
  effective agent matches:
  - a name without a model (`--skip claude`) matches every model of that agent, after alias and
    bare-model resolution;
  - a name with a model (`--skip claude:opus`) matches only that exact resolved agent label;
  - plans with no `agent=` of their own use the run's effective agent (`-a`/`AGENT=`).
- Skipped plans are reported as `skipped  (agent ... skipped|is out of usage)`, stay queued,
  are not failed/not run, and do not stop the run. Dependents wait for them as they do for any
  queued plan.
- `--dry-run` marks plans that `--skip`/`SKIP_AGENTS` would skip.
- README, `dangle --help` and configuration examples describe the option and behavior.

## Non-goals

- Waiting until a usage reset time (for example a weekly reset days away).
- Falling back automatically to a different agent for the same plan.
- Changing fix-up or merge-agent behavior; this applies to plan runs.
- Persisting unavailable agents between runs.

## Approaches

1. **Quarantine out-of-usage agents per run + explicit `--skip` (chosen).** Classify usage
   errors separately in `not_run_reason`, add the base agent name to a run-local list, skip its
   plans, and continue. Explicit skip filters plans by effective agent before claiming them.
   Keeps provider retry behavior for transient errors and is predictable.
2. **Only add `--skip`.** Cheaper, but the user still has to notice the outage and rerun the
   command, and the current run wastes retries and stops.
3. **Automatic fallback agent.** Change the plan's agent on quota errors. Needs a fallback
   choice per plan and changes the result's meaning; not requested.

## Decisions

- Usage errors match phrases such as `weekly limit`, `usage limit`, `out of usage`, credit,
  quota, billing, insufficient balance. They print/record as `usage <error>`; transient provider
  errors stay `provider <error>`, and setup/bad-flag failures stay `agent ...`.
- Quota quarantine is account-wide per base agent name, so `claude:opus` running out also skips
  `claude:sonnet` plans; plans with another agent continue. With no other plans left the run
  ends naturally and still exits 1 because one plan was NOT RUN.
- Agent matching resolves aliases and bare models the same way `resolve_agent` does, without
  dying on an unknown agent during a skip check.
- Skip checks happen before claiming a plan, so a skipped plan is left for another runner.
