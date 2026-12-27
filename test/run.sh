#!/bin/sh
# Tests for dangle: each case builds a throwaway repository (with a bare "remote") and a
# fake agent, runs dangle, and checks what landed. Run: test/run.sh
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
DANGLE="$here/bin/dangle"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
pass=0 failed=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export DANGLE_AWAKE=1 NO_COLOR=1 XDG_CONFIG_HOME="$tmp/xdg"

ok() { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
no() { failed=$((failed + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; }
check() { if eval "$2"; then ok "$1"; else no "$1" "$(cat "$tmp/out" 2>/dev/null | tail -n 30)"; fi; }

# The fake agent: implements a plan by writing the file its "Create:" line names and committing.
# A plan line "Agent: idle" makes it do nothing; "Agent: broken" writes a file the gate rejects.
cat > "$tmp/agent" <<'EOF'
#!/bin/sh
prompt=$(eval "printf '%s' \"\${$#}\"")
[ -z "${DANGLE_TEST_PROMPT:-}" ] || printf '%s\n' "$prompt" > "$DANGLE_TEST_PROMPT"
case $prompt in *"Reply with the single word OK"*) echo OK; exit 0 ;; esac
case $prompt in *"read-only check"*)
  p=$(printf '%s\n' "$prompt" | sed -n 's/.*plan in \([^ ]*\.md\).*/\1/p' | head -n 1)
  touch SHOULD-BE-UNDONE
  if [ -e "$(sed -n 's/^Create: //p' "$p")" ]; then echo "DANGLE-AUDIT: done"; else echo "DANGLE-AUDIT: todo"; fi
  exit 0 ;;
esac
plan=$(printf '%s\n' "$prompt" | sed -n 's/.*plan in \([^ ,]*\.md\).*/\1/p' | head -n 1)
case $prompt in *"checks failed"*) rm -f BAD; git add -A; git commit -qm "fix: remove BAD"; exit 0 ;; esac
# The merge prompt: "Agent: race" resolves the conflict, "Agent: race-bad" commits the markers.
# "Agent: movebase" resolves, then lands a change on the base while dangle checks the result.
case $prompt in *"stopped on"*)
  if grep -q '^Agent: race-bad' "$plan"; then
    git add -A && git commit -q --no-edit; exit 0
  fi
  echo resolved > README
  git add -A && git commit -q --no-edit
  if grep -q '^Agent: movebase' "$plan"; then
    ( cd "$DANGLE_PRIMARY" && mkdir -p docs && echo note > docs/moved.md &&
      git add docs/moved.md && git commit -qm "base moved while the agent resolved" &&
      git push -q origin main )
  fi
  exit 0 ;;
esac
grep -q '^Agent: idle' "$plan" && exit 0
# "Agent: stall" works without ever committing (the stall watch stops it).
grep -q '^Agent: stall' "$plan" && { sleep 60; exit 0; }
# "Agent: busy" edits a file every second for longer than STALL_TIMEOUT, committing nothing.
if grep -q '^Agent: busy' "$plan"; then
  for i in 1 2 3 4 5 6; do echo "$i" > busy.txt; sleep 1; done
fi
# "Agent: cut" commits half its work and is still busy at AGENT_TIMEOUT; the run that continues it
# finishes. "Agent: cut-always" never does. "Agent: gone" ends as pi does when its server goes away.
if grep -qE '^Agent: (cut|gone)' "$plan"; then
  case $prompt in
    *"stopped before the plan was finished"*) grep -qE '^Agent: (cut|gone)$' "$plan" && again=1 ;;
  esac
  if [ -z "${again:-}" ]; then
    echo run >> half.txt; git add -A; git commit -qm half
    grep -q '^Agent: gone' "$plan" && { echo 'error: 503: {"message":"Loading model"}'; exit 0; }
    sleep 30; exit 0
  fi
fi
# "Says:" lines are the agent's report; "Then:" lines, that of the run that continues it.
case $prompt in
  *"stopped before the plan was finished"*) sed -n 's/^Then: //p' "$plan"; empty=--allow-empty ;;
  *) sed -n 's/^Says: //p' "$plan" ;;
esac
f=$(sed -n 's/^Create: //p' "$plan")
echo "made by $DANGLE_PLAN with ${DANGLE_MODEL:-?}" > "$f"
grep -q '^Agent: broken' "$plan" && touch BAD
# "Agent: race" lands a change to README on the base branch while the plan runs, then edits the
# same line; "Agent: append" adds a line where the base branch also adds one.
if grep -q '^Agent: race' "$plan"; then
  echo base-edit > "$DANGLE_PRIMARY/README"
  git -C "$DANGLE_PRIMARY" commit -qam race && git -C "$DANGLE_PRIMARY" push -q origin main
  echo plan-edit > README
fi
# "Agent: binary" changes a file the base branch changes too, with no text in it to merge.
if grep -q '^Agent: binary' "$plan"; then
  printf 'base\000\001\n' > "$DANGLE_PRIMARY/$f"
  git -C "$DANGLE_PRIMARY" add -A && git -C "$DANGLE_PRIMARY" commit -qm "base image" &&
    git -C "$DANGLE_PRIMARY" push -q origin main
  printf 'plan\000\002\n' > "$f"
fi
# "Agent: hashes" is "Agent: binary" with text in the file: a list the project records again.
if grep -q '^Agent: hashes' "$plan"; then
  printf 'screen = "base"\n' > "$DANGLE_PRIMARY/$f"
  git -C "$DANGLE_PRIMARY" add -A && git -C "$DANGLE_PRIMARY" commit -qm "base hashes" &&
    git -C "$DANGLE_PRIMARY" push -q origin main
  printf 'screen = "plan"\n' > "$f"
fi
if grep -q '^Agent: twice' "$plan"; then
  printf 'base\nbase-line\nend\nsame-line\n' > "$DANGLE_PRIMARY/README"
  git -C "$DANGLE_PRIMARY" commit -qam race && git -C "$DANGLE_PRIMARY" push -q origin main
  printf 'base\nsame-line\nend\n' > README
fi
if grep -q '^Agent: append' "$plan"; then
  printf 'base\nbase-line\nend\n' > "$DANGLE_PRIMARY/README"
  git -C "$DANGLE_PRIMARY" commit -qam race && git -C "$DANGLE_PRIMARY" push -q origin main
  printf 'base\nplan-line\nend\n' > README
fi
# "Agent: truncate" leaves what a full disk leaves: an emptied file and an empty copy of a
# landed plan, and commits them with the rest.
if grep -q '^Agent: truncate' "$plan"; then
  : > README
  : > plans/010-one.md
fi
git add -A && git commit -q ${empty:-} -m "implement $DANGLE_PLAN"
EOF
chmod +x "$tmp/agent"
mkdir -p "$tmp/bin"
cat > "$tmp/bin/claude" <<EOF
#!/bin/sh
exec "$tmp/agent" "\$@"
EOF
chmod +x "$tmp/bin/claude"

# repo <name>: a repository with a remote, dangle configured, on branch main.
repo() {
  r="$tmp/$1"
  git init -q --bare "$r.git"
  git init -q -b main "$r"
  cd "$r" || exit 1
  git remote add origin "$r.git"
  mkdir -p plans .dangle/hooks
  printf 'BASE=main\nPLANS=plans\nAGENT=%s\nFIXES=1\n' "$tmp/agent" > .dangle/config
  printf '#!/bin/sh\n[ ! -e BAD ] || { echo "BAD file present"; exit 1; }\n' > .dangle/hooks/gate
  chmod +x .dangle/hooks/gate
  echo base > README
  git add -A && git commit -qm init && git push -q origin main
}
plan() { # <file> <create> [extra lines]
  printf '# Plan %s\n\n%s\nCreate: %s\n' "$1" "${3-}" "$2" > "plans/$1"
}
commit() { git add -A && git commit -qm "${1:-plans}" && git push -q origin main; }

echo "dangle tests"

repo basic
plan 010-one.md one.txt
plan 020-two.md two.txt '<!-- dangle: depends=010 -->'
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "both plans land in order" '[ -f one.txt ] && [ -f two.txt ]'
check "plans move to done/" '[ -f plans/done/010-one.md ] && [ -f plans/done/020-two.md ] && [ ! -f plans/010-one.md ]'
check "landed commits are pushed" '[ "$(git rev-parse main)" = "$(git rev-parse origin/main)" ]'
check "one squashed commit per plan" '[ "$(git rev-list --count main)" = 4 ]'
check "commit subject is the plan title" 'git log -1 --format=%s | grep -q "^Plan 020-two.md$"'
check "worktrees are removed" '[ -z "$(ls .worktrees 2>/dev/null)" ] && [ -z "$(git branch --list "plan-*")" ]'
check "the carrot summary" 'grep -q "2 landed" "$tmp/out"'

repo estimate
plan 010-a.md a.txt
plan 020-b.md b.txt
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "a run says how long it may take before starting" 'grep -q "estimate  ~1h-2h for 2 plan(s) (30m-1h each, no past runs)" "$tmp/out"'
check "the run records each plan's time" '[ "$(wc -l < .git/dangle/durations | tr -d " ")" = 2 ]'
plan 030-c.md c.txt
plan 040-d.md d.txt
commit "plans 030 and 040"
"$DANGLE" -y > "$tmp/out" 2>&1
check "a later run estimates from past plan times" 'grep -q "estimate  .* for 2 plan(s) (.*from 2 past plans)" "$tmp/out"'

repo estimate-spread
mkdir -p .git/dangle
printf '600\n2400\n' > .git/dangle/durations
plan 010-a.md a.txt
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "the estimate covers the spread of past cycle times" 'grep -q "estimate  ~10m-40m for 1 plan(s) (10m-40m each, from 2 past plans)" "$tmp/out"'

repo genericprompt
plan 010-a.md a.txt
commit
DANGLE_TEST_PROMPT="$tmp/prompt" "$DANGLE" -y > "$tmp/out" 2>&1
check "the prompt describes the runner instead of saying dangle lands" '! grep -q "dangle lands" "$tmp/prompt" && grep -q "automated" "$tmp/prompt"'
check "the prompt sends the agent to generic repository instructions" 'grep -q "CONTRIBUTING.md" "$tmp/prompt" && grep -q "project.s checks" "$tmp/prompt"'

repo stall
printf 'STALL_TIMEOUT=2s\n' >> .dangle/config
plan 010-stuck.md a.txt 'Agent: stall'
commit
t0=$(date +%s)
"$DANGLE" -y > "$tmp/out" 2>&1
export took=$(( $(date +%s) - t0 ))
check "an agent with no new commit for STALL_TIMEOUT is stopped" '[ $took -lt 30 ] && grep -q "stopped: no new commit or edit in 2s" "$tmp/out" && grep -q "no new commit or edit in 2s" .git/dangle/logs/010.log'

repo cut
printf 'AGENT_TIMEOUT=2s\n' >> .dangle/config
plan 010-cut.md a.txt 'Agent: cut'
commit
"$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "an agent cut off at AGENT_TIMEOUT is continued, and the plan lands whole" '[ $rc = 0 ] && [ -f a.txt ] && [ -f half.txt ] && grep -q "not finished (stopped after 2s); continuing (1 of 2)" "$tmp/out"'

repo cut-always
printf 'AGENT_TIMEOUT=1s\nCONTINUES=1\n' >> .dangle/config
plan 010-cut.md a.txt 'Agent: cut-always'
commit
"$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "a plan whose agent is always cut off never lands" '[ $rc != 0 ] && [ ! -f half.txt ] && [ -f plans/010-cut.md ] && grep -q "FAILED   the agent did not finish the plan: stopped after 1s" "$tmp/out"'
check "its worktree and commits are kept" '[ -f .worktrees/plan-010/half.txt ] && [ "$(wc -l < .worktrees/plan-010/half.txt)" -eq 2 ]'

repo gone
printf 'RETRY_WAIT=1s\n' >> .dangle/config
plan 010-gone.md a.txt 'Agent: gone'
commit
"$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "an agent whose model server went away half way is continued" '[ $rc = 0 ] && [ -f a.txt ] && grep -q "not finished (error: 503" "$tmp/out"'

repo report
printf 'REPORT=1\nCONTINUES=1\n' >> .dangle/config
plan 010-done.md a.txt '## Task 1: a
## Task 2: b
Says: - **DANGLE-TASK 1: done**
Says: DANGLE-TASK 2: done'
plan 020-later.md b.txt '## Task 1: a
## Task 2: b
Says: DANGLE-TASK 1: done
Says: DANGLE-TASK 2: not done, the tests
Then: DANGLE-TASK 1: done
Then: DANGLE-TASK 2: done'
plan 030-short.md c.txt '## Task 1: a
## Task 2: b
Says: DANGLE-TASK 1: done
Then: DANGLE-TASK 1: done'
plan 040-none.md d.txt 'Says: DANGLE-TASK plan: done'
commit
DANGLE_TEST_PROMPT="$tmp/prompt" "$DANGLE" -y > "$tmp/out" 2>&1
check "REPORT=1: a plan with every task reported done lands" '[ -f a.txt ] && [ -f d.txt ]'
check "REPORT=1: a task not done is continued, then lands" '[ -f b.txt ] && grep -q "tasks not done: 2 not done, the tests); continuing" "$tmp/out"'
check "REPORT=1: a task with no report does not land" '[ ! -f c.txt ] && [ -f plans/030-short.md ] && grep -q "tasks not done: 2 has no report" "$tmp/out"'
check "REPORT=1: the prompt asks for the report" 'grep -q "^DANGLE-TASK <task>: done" "$tmp/prompt"'

repo busy
printf 'STALL_TIMEOUT=2s\n' >> .dangle/config
plan 010-busy.md a.txt 'Agent: busy'
commit
"$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "an agent that keeps editing without committing is not stopped as stalled" '[ $rc = 0 ] && grep -q "1 landed" "$tmp/out" && ! grep -q "stopped: no new commit" "$tmp/out"'

repo deps
plan 010-bad.md a.txt 'Agent: idle'
plan 020-after.md b.txt '<!-- dangle: depends=010 -->'
plan 030-free.md c.txt
commit
"$DANGLE" -y > "$tmp/out" 2>&1; rc=$?
check "a plan with no commits fails and keeps its worktree" '[ -d .worktrees/plan-010 ] && grep -q "made no commits" "$tmp/out"'
check "its dependent is skipped" 'grep -q "waits for 010" "$tmp/out" && [ ! -f b.txt ]'
check "an independent plan still lands" '[ -f c.txt ]'
check "exit code 1 when a plan failed" '[ $rc = 1 ]'

# A failed plan whose work then lands by hand (fixed in its kept worktree, merged into main):
# the next run retires the plan instead of asking the agent for commits it cannot make.
for how in merge squash; do
  repo "byhand-$how"
  printf 'BASE=main\nPLANS=plans\nAGENT=%s\nFIXES=0\n' "$tmp/agent" > .dangle/config
  plan 010-a.md a.txt 'Agent: race'
  plan 020-b.md b.txt '<!-- dangle: depends=010 -->'
  commit
  "$DANGLE" -y > "$tmp/out" 2>&1
  ( cd .worktrees/plan-010 && { git merge -q main >/dev/null 2>&1; echo by-hand > README; } &&
    git add -A && git commit -qm "merge main by hand" )
  if [ $how = merge ]; then git merge -q --ff-only plan-010
  else git merge -q --squash plan-010 && git commit -qm "squashed by hand"; fi
  git push -q origin main
  "$DANGLE" status > "$tmp/out" 2>&1
  check "status shows work landed by hand ($how)" 'grep -q "^010 *on-main" "$tmp/out"'
  "$DANGLE" -y > "$tmp/out" 2>&1
  check "work landed by hand retires the plan ($how)" 'grep -q "landed by hand" "$tmp/out" && grep -q "010 landed" "$tmp/out" && [ -f plans/done/010-a.md ] && [ ! -d .worktrees/plan-010 ] && ! sed -n "/^  010 /,/010 landed/p" "$tmp/out" | grep -q "^  agent "'
  check "and its dependent runs ($how)" '[ -f b.txt ] && [ -f plans/done/020-b.md ]'
done

repo fix
plan 010-broken.md x.txt 'Agent: broken'
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "a failed gate gets a fix-up and lands" '[ -f x.txt ] && [ ! -f BAD ] && grep -q "fix-up 1" "$tmp/out"'

# A gate that prints a 200 KiB line (a cargo command line) still gets a fix-up: Linux refuses to
# start any command with one environment string over 128 KiB, so {{gate_tail}} is clipped.
repo fix-long
printf '#!/bin/sh\n[ ! -e BAD ] || { head -c 200000 /dev/zero | tr "\\\\0" x; echo; echo "BAD file present"; exit 1; }\n' > .dangle/hooks/gate
plan 010-broken.md x.txt 'Agent: broken'
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "a gate log with a huge line still gets a fix-up and lands" '[ -f x.txt ] && [ ! -f BAD ] && grep -q "fix-up 1" "$tmp/out" && ! grep -q "Argument list too long" "$tmp/out"'

# A fix agent is optional: unset, fix-ups use the plan's agent (above); set, they use it.
cat > "$tmp/fixagent" <<EOF
#!/bin/sh
echo used >> "$tmp/fix-used"
exec "$tmp/agent" "\$@"
EOF
chmod +x "$tmp/fixagent"

repo fixagent-merge
rm -f "$tmp/fix-used"
printf 'FIX_AGENT=%s\n' "$tmp/fixagent" >> .dangle/config
plan 010-race.md a.txt 'Agent: race'
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "FIX_AGENT from the config resolves a merge conflict" '[ "$(cat README)" = resolved ] && [ "$(cat "$tmp/fix-used" 2>/dev/null)" = used ] && grep -q "1 landed" "$tmp/out"'

repo fixagent-cli
rm -f "$tmp/fix-used"
plan 010-race.md a.txt 'Agent: race'
commit
"$DANGLE" -y --fix-agent "$tmp/fixagent" > "$tmp/out" 2>&1
check "--fix-agent on a run resolves a merge conflict" '[ "$(cat README)" = resolved ] && [ "$(cat "$tmp/fix-used" 2>/dev/null)" = used ] && grep -q "1 landed" "$tmp/out"'

repo fixagent-land
"$DANGLE" new side > "$tmp/out" 2>&1
( cd .worktrees/side && echo side > side.txt && touch BAD && git add -A && git commit -qm "break the gate" )
rm -f "$tmp/fix-used"
"$DANGLE" land side --fix-agent "$tmp/fixagent" > "$tmp/out" 2>&1; export rc=$?
check "dangle land --fix-agent fixes a failed gate with the fix agent" '[ $rc = 0 ] && [ -f side.txt ] && [ -f "$tmp/fix-used" ] && grep -q "fix-up 1" "$tmp/out" && ! git cat-file -e main:BAD 2>/dev/null'

repo fixagent-land-merge
printf 'FIX_AGENT=%s\n' "$tmp/fixagent" >> .dangle/config
git add -A && git commit -qm "fix agent" && git push -q origin main
"$DANGLE" new side > "$tmp/out" 2>&1
( cd .worktrees/side && echo theirs > README && git commit -qam "side edit" )
echo ours > README && commit "base edit"
rm -f "$tmp/fix-used"
"$DANGLE" land side --fix > "$tmp/out" 2>&1; export rc=$?
check "dangle land --fix resolves a merge conflict with the fix agent" '[ $rc = 0 ] && [ "$(cat README)" = resolved ] && [ "$(cat "$tmp/fix-used" 2>/dev/null)" = used ] && grep -q "the agent resolves them" "$tmp/out" && [ ! -d .worktrees/side ]'

repo order
plan 010-a.md a.txt
plan 020-b.md b.txt
plan 030-c.md c.txt
commit
"$DANGLE" -y 030 > "$tmp/out" 2>&1
check "ids given run only those" '[ -f c.txt ] && [ ! -f a.txt ] && [ ! -f b.txt ]'
"$DANGLE" -y 020 --rest > "$tmp/out" 2>&1
check "--rest runs the id first, then the rest" '[ "$(git log --format=%s main | sed -n 2p)" = "Plan 020-b.md" ] && [ -f a.txt ]'

repo fast
plan 010-a.md a.txt 'Agent: idle'
plan 020-b.md b.txt 'Agent: idle'
plan 030-c.md c.txt
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "two fast failures stop the night" 'grep -q "failed fast twice" "$tmp/out" && [ ! -f c.txt ]'
check "the fast-failure stop names the last reason" 'grep -q "failed fast twice in a row; the last: the agent made no commits" "$tmp/out"'

# A provider error (pi: `error: 429 …`, exit 0) is tried again after RETRY_WAIT, then NOT RUN:
# the plan stays queued, its empty worktree goes, the night stops.
printf '#!/bin/sh\necho "error: 429: The inference service is overloaded."\nexit 0\n' > "$tmp/agent-overloaded"
chmod +x "$tmp/agent-overloaded"
repo overloaded
printf 'AGENT=%s\nRETRY_WAIT=1s 1s\n' "$tmp/agent-overloaded" >> .dangle/config
plan 010-a.md a.txt
plan 020-b.md b.txt
commit
"$DANGLE" -y > "$tmp/out" 2>&1; rc=$?
check "a provider error is tried again after each RETRY_WAIT" '[ "$(grep -c "trying again in 1s" "$tmp/out")" = 2 ] && [ "$(grep -c "^=== " .git/dangle/logs/010.log)" = 3 ]'
check "then the plan is NOT RUN with the error, not FAILED" 'grep -q "010 NOT RUN  error: 429: The inference service is overloaded" "$tmp/out" && ! grep -q FAILED "$tmp/out"'
check "a plan not run stays queued and its worktree goes" '[ -f plans/010-a.md ] && [ ! -d .worktrees/plan-010 ] && [ -z "$(git branch --list plan-010)" ]'
check "a plan not run stops the night" 'grep -q "stopping: the agent could not run" "$tmp/out" && [ ! -f b.txt ] && grep -q "1 not run" .git/dangle/last-run.md'
check "exit code 1 when a plan was not run" '[ $rc = 1 ]'

# Overloaded once, then fine: the retry lands it.
cat > "$tmp/agent-flaky" <<EOF
#!/bin/sh
if [ ! -f "$tmp/flaky-once" ]; then touch "$tmp/flaky-once"; echo "API Error: 529 Overloaded"; exit 1; fi
exec "$tmp/agent" "\$@"
EOF
chmod +x "$tmp/agent-flaky"
repo flaky
printf 'AGENT=%s\nRETRY_WAIT=1s\n' "$tmp/agent-flaky" >> .dangle/config
plan 010-a.md a.txt
commit
"$DANGLE" -y > "$tmp/out" 2>&1; rc=$?
check "a provider error that clears lands on the retry" '[ -f a.txt ] && [ $rc = 0 ] && grep -q "trying again in 1s" "$tmp/out"'

# The error only in the event stream (claude stream-json `is_error`).
printf '#!/bin/sh\necho %s\nexit 1\n' "'{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"result\":\"Credit balance is too low\"}'" > "$tmp/agent-nocredit"
chmod +x "$tmp/agent-nocredit"
repo nocredit
printf 'AGENT=%s\nRETRY_WAIT=1s\n' "$tmp/agent-nocredit" >> .dangle/config
plan 010-a.md a.txt
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "an event-stream credit error is reported as usage and is not retried" 'grep -q "010 NOT RUN  Credit balance is too low" "$tmp/out" && ! grep -q "trying again" "$tmp/out"'

# An agent that exits with an error at once is not run, and not tried again.
printf '#!/bin/sh\necho "unknown flag: --bogus"\nexit 2\n' > "$tmp/agent-badflag"
chmod +x "$tmp/agent-badflag"
repo badflag
printf 'AGENT=%s\nRETRY_WAIT=1s\n' "$tmp/agent-badflag" >> .dangle/config
plan 010-a.md a.txt
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "an agent that exits with an error at once is NOT RUN with its words" 'grep -q "010 NOT RUN  agent exited 2: unknown flag: --bogus" "$tmp/out" && ! grep -q "trying again" "$tmp/out"'

repo usageout
printf 'RETRY_WAIT=1s 1s\n' >> .dangle/config
plan 010-a.md a.txt '<!-- dangle: agent=claude:opus -->'
plan 020-b.md b.txt '<!-- dangle: agent=claude:sonnet -->'
plan 030-c.md c.txt
commit
mkdir -p "$tmp/usagebin"
cat > "$tmp/usagebin/claude" <<'EOF'
#!/bin/sh
echo "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"result\":\"You've hit your weekly limit · resets Dec 26, 1am (UTC) · out of usage credits\"}"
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

repo skipagents
printf 'ALIAS_fast=claude:sonnet\n' >> .dangle/config
plan 010-a.md a.txt '<!-- dangle: agent=claude:opus -->'
plan 020-b.md b.txt '<!-- dangle: agent=fast -->'
plan 030-c.md c.txt
plan 040-d.md d.txt '<!-- dangle: depends=010 -->'
commit
PATH="$tmp/bin:$PATH" "$DANGLE" -y --skip codex,claude > "$tmp/out" 2>&1; rc=$?
check "--skip NAME with commas skips that agent's models and aliases, leaving plans queued" \
  '[ ! -f a.txt ] && [ ! -f b.txt ] && [ -f c.txt ] && [ -f plans/010-a.md ] && [ -f plans/020-b.md ] && grep -q "010 skipped  (agent claude skipped)" "$tmp/out" && grep -q "020 skipped  (agent claude skipped)" "$tmp/out" && [ $rc = 0 ]'
check "a skipped plan leaves no worktree or branch, and its dependent waits for it" \
  '[ ! -d .worktrees/plan-010 ] && [ -z "$(git branch --list plan-010)" ] && [ ! -d .worktrees/plan-020 ] && [ -z "$(git branch --list plan-020)" ] && [ ! -f d.txt ] && grep -q "040 skipped  (waits for 010)" "$tmp/out"'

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
plan 020-b.md b.txt '<!-- dangle: agent=opus -->'
commit
PATH="$tmp/bin:$PATH" "$DANGLE" -y > "$tmp/out" 2>&1; rc=$?
check "SKIP_AGENTS skips plans falling back to the default agent and a bare model" \
  '[ ! -f a.txt ] && [ ! -f b.txt ] && [ -f plans/010-a.md ] && [ -f plans/020-b.md ] && grep -q "010 skipped  (agent claude skipped)" "$tmp/out" && grep -q "020 skipped  (agent claude skipped)" "$tmp/out" && [ $rc = 0 ]'

repo skipdry
plan 010-a.md a.txt '<!-- dangle: agent=claude:opus -->'
plan 020-b.md b.txt
commit
"$DANGLE" -n --skip claude > "$tmp/out" 2>&1
check "--dry-run marks the plans --skip would skip" \
  'grep -q "010 .*agent claude skipped" "$tmp/out" && grep -q "^  020 " "$tmp/out" && ! grep -q "020 .*skipped" "$tmp/out"'

repo dated
mkdir -p plans
printf '# Dated\n\nCreate: d.txt\n' > plans/2026-10-14-865-dated.md
printf '# Undated\n\nCreate: e.txt\n' > plans/2026-10-15-some-feature.md
commit
"$DANGLE" -n > "$tmp/out" 2>&1
check "ids: number after a date, else the name" 'grep -q "^  865 " "$tmp/out" && grep -q "^  some-feature " "$tmp/out"'
"$DANGLE" -y some-feat > "$tmp/out" 2>&1
check "a part of a name finds a plan" '[ -f e.txt ] && [ ! -f d.txt ]'

repo hookland
plan 010-a.md a.txt
commit
cat > .dangle/hooks/land <<'EOF'
#!/bin/sh
# Lands with a merge commit instead of a squash, as a project might.
set -e
git push -q "$DANGLE_REMOTE" "HEAD:refs/heads/landed-$DANGLE_BRANCH"
cd "$DANGLE_PRIMARY"
git merge -q --no-ff -F "$DANGLE_MESSAGE_FILE" "$DANGLE_BRANCH"
git push -q "$DANGLE_REMOTE" "$DANGLE_BASE"
EOF
chmod +x .dangle/hooks/land
commit "land hook"
"$DANGLE" -y > "$tmp/out" 2>&1
check "a land hook replaces the squash" '[ -f a.txt ] && [ "$(git log -1 --format=%p | wc -w | tr -d " ")" = 2 ] && git ls-remote origin | grep -q landed-plan-010'

repo prhook
plan 010-a.md a.txt
plan 020-b.md b.txt
commit
printf '#!/bin/sh\ngit push -q "$DANGLE_REMOTE" "HEAD:refs/heads/pr-$DANGLE_BRANCH"\n' > .dangle/hooks/land
chmod +x .dangle/hooks/land
commit "pr hook"
"$DANGLE" -y > "$tmp/out" 2>&1
check "a land hook that only opens a PR leaves the plan submitted" 'grep -q "submitted" "$tmp/out" && [ -f plans/010-a.md ]'
"$DANGLE" -y > "$tmp/out" 2>&1
check "a submitted plan is skipped by the next run" 'grep -q "010 skipped  (submitted" "$tmp/out"'
"$DANGLE" status > "$tmp/out" 2>&1
check "status shows it submitted" 'grep -q "^010 *submitted" "$tmp/out"'

repo agents
cd "$tmp/agents" || exit 1
printf 'BASE=main\nPLANS=plans\nAGENT=claude:sonnet\nALIAS_cheap=claude:haiku\nALIAS_local=pi:ollama-local/qwen3.8:latest\n' > .dangle/config
lib="$tmp/lib.sh"; sed 's/^main "\$@"$//' "$DANGLE" > "$lib"
res() { sh -c '. "$1"; find_repo; settings; resolve_agent "$2" "$(cfg AGENT)"; printf "%s|%s" "$AGENT_LABEL" "$AGENT_CMD"' sh "$lib" "$1"; }
check "preset with a model" '[ "$(res claude:haiku)" = "claude:haiku|claude -p --output-format stream-json --verbose --dangerously-skip-permissions --model haiku" ]'
check "a model with a colon stays whole" '[ "$(res pi:ollama-local/qwen3.8:latest)" = "pi:ollama-local/qwen3.8:latest|pi -p --mode json --approve --model ollama-local/qwen3.8:latest" ]'
check "a bare model uses the default agent" '[ "$(res opus)" = "claude:opus|claude -p --output-format stream-json --verbose --dangerously-skip-permissions --model opus" ]'
check "an alias" '[ "$(res local)" = "pi:ollama-local/qwen3.8:latest|pi -p --mode json --approve --model ollama-local/qwen3.8:latest" ]'
check "extra arguments pass through" '[ "$(res "opencode --variant high")" = "opencode|opencode run --auto --variant high" ]'
printf 'BASE=main\nPLANS=plans\n' > .dangle/config
check "with no AGENT the default is Claude Code" '[ "$(res opus)" = "claude:opus|claude -p --output-format stream-json --verbose --dangerously-skip-permissions --model opus" ]'

repo manual
"$DANGLE" new feature > "$tmp/out" 2>&1
cd .worktrees/feature && echo hi > hi.txt && git add -A && git commit -qm "add hi" && cd ../..
"$DANGLE" land feature > "$tmp/out" 2>&1
check "dangle new + dangle land by hand" '[ -f hi.txt ] && [ ! -d .worktrees/feature ] && git log -1 --format=%s | grep -q "^add hi$"'
"$DANGLE" new feature2 > "$tmp/out" 2>&1
( cd .worktrees/feature2 && env DANGLE=1 "$DANGLE" land ) > "$tmp/out" 2>&1
check "an agent cannot land" 'grep -q "refused" "$tmp/out"'

repo copyfiles
echo secret > .env
printf '.env\nlink shared\n' > .dangle/copy
mkdir shared
printf '#!/bin/sh\necho "$DANGLE_BRANCH" > .setup-ran\n' > .dangle/hooks/setup
chmod +x .dangle/hooks/setup
printf '.env\nshared\n.setup-ran\n' > .gitignore
commit "copy"
"$DANGLE" new t > "$tmp/out" 2>&1
check ".dangle/copy copies and links, setup runs" '[ "$(cat .worktrees/t/.env)" = secret ] && [ -L .worktrees/t/shared ] && [ "$(cat .worktrees/t/.setup-ran)" = t ]'

repo initrepo
rm -rf .dangle
echo '{"scripts":{"test":"true"}}' > package.json
"$DANGLE" init > "$tmp/out" 2>&1
check "init writes a gate for the project's language" 'grep -q "npm test" .dangle/hooks/gate && grep -q node_modules .dangle/copy && [ -x .dangle/hooks/setup ]'
check "init leaves the agent to each person" '! grep -q "^AGENT=" .dangle/config'

repo conflict
"$DANGLE" new side > "$tmp/out" 2>&1
( cd .worktrees/side && echo theirs > README && git commit -qam "side edit" )
echo ours > README && commit "base edit"
"$DANGLE" land side > "$tmp/out" 2>&1; export rc=$?
check "a conflict with the base stops the landing" '[ $rc = 1 ] && grep -q "conflicts" "$tmp/out" && [ "$(cat README)" = ours ]'
check "dangle land by hand leaves a merge conflict for you" '[ -d .worktrees/side ] && git -C .worktrees/side rev-parse -q --verify MERGE_HEAD >/dev/null'

repo settle
plan 010-append.md a.txt 'Agent: append'
printf 'base\nend\n' > README
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "both sides adding lines at one place is settled: the base's lines, then the plan's" '[ -f a.txt ] && [ "$(cat README)" = "$(printf "base\nbase-line\nplan-line\nend")" ] && grep -q "settled 1 conflict" "$tmp/out" && ! grep -q "resolves them" "$tmp/out"'

repo twice
plan 010-twice.md a.txt 'Agent: twice'
printf 'base\nend\n' > README
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "a line both sides added is not kept twice: the agent resolves it" '! grep -q "settled" "$tmp/out" && grep -q "the agent resolves them" "$tmp/out"'

repo mergeagent
plan 010-race.md a.txt 'Agent: race'
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "any other conflict goes to the agent, and the plan lands" '[ -f a.txt ] && [ "$(cat README)" = resolved ] && grep -q "the agent resolves them" "$tmp/out" && grep -q "1 landed" "$tmp/out"'

repo mergebad
plan 010-race.md a.txt 'Agent: race-bad'
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "an agent merge that leaves conflict markers fails and is undone" '[ ! -f a.txt ] && grep -q "conflicts with main" "$tmp/out" && [ "$(cat .worktrees/plan-010/README)" = plan-edit ] && ! git -C .worktrees/plan-010 rev-parse -q --verify MERGE_HEAD >/dev/null'

repo movemerge
plan 010-race.md a.txt 'Agent: race
Agent: movebase'
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "a base that moves while the merge agent works keeps the resolution and lands" '[ -f a.txt ] && [ "$(cat README)" = resolved ] && [ -f docs/moved.md ] && grep -q "main moved while resolving" "$tmp/out" && grep -q "1 landed" "$tmp/out" && ! grep -q "FAILED" "$tmp/out"'

repo binarymerge
plan 010-img.md img.png 'Agent: binary'
commit
"$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "a binary conflict is named and handed to no agent" '[ $rc = 1 ] && grep -q "only binary conflicts (img.png)" "$tmp/out" && ! grep -q "the agent resolves them" "$tmp/out" && ! git -C .worktrees/plan-010 rev-parse -q --verify MERGE_HEAD >/dev/null'

# rerecord_hook [exit code]: a .dangle/hooks/rerecord that records every file named on stdin again.
rerecord_hook() {
  printf '#!/bin/sh\nwhile IFS= read -r f; do printf "recorded\\000\\n" > "$f"; done\nexit %s\n' "${1:-0}" > .dangle/hooks/rerecord
  chmod +x .dangle/hooks/rerecord
}

repo rerecord
rerecord_hook
plan 010-img.md img.png 'Agent: binary'
commit
"$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "a binary conflict takes the base's side and hooks/rerecord records it again" '[ $rc = 0 ] && grep -q "1 landed" "$tmp/out" && printf "recorded\000\n" | cmp -s - img.png && ! grep -q "the agent resolves them" "$tmp/out" && grep -q "took main.s side of 1 binary file" "$tmp/out"'

repo rerecordfail
rerecord_hook 3
plan 010-img.md img.png 'Agent: binary'
commit
"$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "a rerecord hook that fails stops the landing and undoes the merge" '[ $rc = 1 ] && grep -q "rerecord exited 3" "$tmp/out" && ! git -C .worktrees/plan-010 rev-parse -q --verify MERGE_HEAD >/dev/null && printf "plan\000\002\n" | cmp -s - .worktrees/plan-010/img.png'

repo rerecordmixed
rerecord_hook
plan 010-img.md img.png 'Agent: binary
Agent: race'
commit
"$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "text conflicts go to the agent while the binary ones are recorded again" '[ $rc = 0 ] && [ "$(cat README)" = resolved ] && printf "recorded\000\n" | cmp -s - img.png && grep -q "the agent resolves them" "$tmp/out"'

repo rerecordattr
rerecord_hook
printf '*.toml dangle-rerecord\n' > .gitattributes
plan 010-hashes.md hashes.toml 'Agent: hashes'
commit
"$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "a text file marked dangle-rerecord is recorded again, not handed to an agent" '[ $rc = 0 ] && grep -q "1 landed" "$tmp/out" && printf "recorded\000\n" | cmp -s - hashes.toml && ! grep -q "the agent resolves them" "$tmp/out"'

repo mergebudget
printf 'BASE=main\nPLANS=plans\nAGENT=%s\nFIXES=0\nMERGE_FIXES=1\n' "$tmp/agent" > .dangle/config
plan 010-race.md a.txt 'Agent: race'
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "a merge keeps its own fix-up budget (MERGE_FIXES): it is resolved when FIXES is spent" '[ "$(cat README)" = resolved ] && grep -q "the agent resolves them" "$tmp/out" && grep -q "1 landed" "$tmp/out"'

repo mergebudget-spent
printf 'BASE=main\nPLANS=plans\nAGENT=%s\nFIXES=2\nMERGE_FIXES=0\n' "$tmp/agent" > .dangle/config
plan 010-race.md a.txt 'Agent: race'
commit
"$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "a spent merge budget says so, not that no agent is configured" '[ $rc = 1 ] && grep -q "the merge fix-ups are spent (MERGE_FIXES=0)" "$tmp/out" && ! grep -q "no agent for a merge" "$tmp/out"'

repo landlog
plan 010-race.md a.txt 'Agent: race-bad'
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "why a landing stopped is kept in its land log" 'grep -q "failed: conflicts with main (the resolution has a leftover conflict marker)" .git/dangle/logs/010.landing.log'

# A fix agent that cannot start (a bad flag): the failure says so, not just "conflicts".
printf '#!/bin/sh\necho "Error: Unknown option: --bogus"\nexit 1\n' > "$tmp/badfix"
chmod +x "$tmp/badfix"

repo badfixmerge
printf 'FIX_AGENT=%s\n' "$tmp/badfix" >> .dangle/config
plan 010-race.md a.txt 'Agent: race'
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "a fix agent that fails on a conflict reports its own error" 'grep -q "conflicts with main (the agent exited 1 and left them: Error: Unknown option: --bogus)" "$tmp/out"'

repo badfixgate
printf 'FIX_AGENT=%s\n' "$tmp/badfix" >> .dangle/config
plan 010-broken.md a.txt 'Agent: broken'
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "a fix agent that fails and changes nothing stops the landing with its error" 'grep -q "the fix agent exited 1 and changed nothing: Error: Unknown option: --bogus" "$tmp/out" && [ "$(grep -c "fix-up" "$tmp/out")" = 1 ]'

repo locked
plan 010-readme.md README
commit
# The first gate lands a change to README on the base branch, as another runner would.
cat > .dangle/hooks/gate <<EOF
#!/bin/sh
[ -e "$tmp/raced" ] && exit 0
touch "$tmp/raced"
cd "\$DANGLE_PRIMARY" && echo base-edit > README && git commit -qam race && git push -q origin main
EOF
commit "gate"
"$DANGLE" -y > "$tmp/out" 2>&1
check "a conflict found under the land lock: the lock is let go, the agent resolves, the gate runs again" '[ "$(cat README)" = resolved ] && grep -q "gate   running after the merge" "$tmp/out" && grep -q "1 landed" "$tmp/out" && [ ! -d .git/dangle/land.lock ]'

repo claims
plan 010-a.md a.txt
plan 020-b.md b.txt
commit
sleep 300 & other=$!
mkdir -p .git/dangle/claims/010 && echo $other > .git/dangle/claims/010/pid
DANGLE_POLL=1 "$DANGLE" -y > "$tmp/out" 2>&1 & run=$!
until grep -q "waiting for 010" "$tmp/out" 2>/dev/null; do sleep 1; done
# The other terminal lands 010.
mkdir -p plans/done && git mv plans/010-a.md plans/done/
echo a > a.txt && git add -A && git commit -qm "Plan 010" && git push -q origin main
wait $run; rc=$?; kill $other
check "a plan another dangle is running is passed over, not taken" '[ $rc = 0 ] && [ -f b.txt ] && [ "$(git log --format=%s main | grep -c "^Plan 010")" = 1 ]'
check "a plan another dangle landed leaves the count quietly" 'grep -q "010  landed by another run" "$tmp/out" && grep -q "020 landed" "$tmp/out" && grep -q "1 by another run" "$tmp/out" && ! grep -q "sed:" "$tmp/out"'

repo claimdies
plan 010-a.md a.txt
plan 020-b.md b.txt
commit
sleep 300 & other=$!
mkdir -p .git/dangle/claims/010 && echo $other > .git/dangle/claims/010/pid
DANGLE_POLL=1 "$DANGLE" -y > "$tmp/out" 2>&1 & run=$!
until grep -q "waiting for 010" "$tmp/out" 2>/dev/null; do sleep 1; done
kill $other  # the other dangle dies without finishing 010
wait $run; rc=$?
check "a plan whose dangle died is taken over in the same run" '[ $rc = 0 ] && [ -f a.txt ] && [ -f b.txt ] && grep -q "2 landed" "$tmp/out"'

# A run killed between `mkdir` and writing its pid leaves a lock and a claim holding nothing.
# They must not wait on a process that does not exist.
repo abandoned
plan 010-a.md a.txt
commit
mkdir -p .git/dangle/land.lock .git/dangle/claims/010
touch -t 200001010000 .git/dangle/land.lock .git/dangle/claims/010
"$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "a lock left with no pid is stale: the run lands" '[ $rc = 0 ] && [ -f a.txt ] && grep -q "1 landed" "$tmp/out"'

repo claimfails
plan 010-a.md a.txt
plan 020-b.md b.txt
commit
sleep 300 & other=$!
mkdir -p .git/dangle/claims/010 .git/dangle/results && echo $other > .git/dangle/claims/010/pid
DANGLE_POLL=1 "$DANGLE" -y > "$tmp/out" 2>&1 & run=$!
until grep -q "waiting for 010" "$tmp/out" 2>/dev/null; do sleep 1; done
echo "$(date '+%F %T') FAILED   the gate failed" > .git/dangle/results/010
kill $other
wait $run; rc=$?
check "a plan that failed in another run is not run again" '[ $rc = 0 ] && [ ! -f a.txt ] && [ -f b.txt ] && grep -q "010  failed in another run" "$tmp/out"'

repo regate
plan 010-a.md a.txt
cp "$here/examples/regate-docs-only" .dangle/hooks/regate
cat > .dangle/hooks/gate <<'EOF2'
#!/bin/sh
# Counts its runs; on the first, someone else lands a docs change on main meanwhile.
echo run >> "$DANGLE_PRIMARY/.gate-runs"
if [ ! -f "$DANGLE_PRIMARY/.moved" ]; then
  touch "$DANGLE_PRIMARY/.moved"
  cd "$DANGLE_PRIMARY" && mkdir -p docs && echo note > docs/note.md && git add docs && git commit -qm "docs" && git push -q origin main
fi
EOF2
printf '.gate-runs\n.moved\n' > .gitignore
commit "regate"
"$DANGLE" -y > "$tmp/out" 2>&1
check "base moved by docs only: lands without a second gate" '[ -f a.txt ] && [ -f docs/note.md ] && [ "$(wc -l < .gate-runs)" -eq 1 ]'

# A base that moves during each of the first three gates, by code: each move is gated again.
busy_base() { # <name> <config lines>
  repo "$1"
  plan 010-a.md a.txt
  printf '%s\n' "$2" >> .dangle/config
  cat > .dangle/hooks/gate <<'EOF2'
#!/bin/sh
# Records what each run is told; on the first three, someone else lands code on main meanwhile.
echo "${DANGLE_REGATE_OLD:-none} ${DANGLE_REGATE_NEW:-none} ${DANGLE_REGATE_GATED:-none}" >> "$DANGLE_PRIMARY/.gate-runs"
n=$(($(wc -l < "$DANGLE_PRIMARY/.gate-runs")))
if [ "$n" -le 3 ]; then
  cd "$DANGLE_PRIMARY" && echo "$n" > "code-$n.txt" && git add "code-$n.txt" && git commit -qm "code $n" && git push -q origin main
fi
EOF2
  printf '.gate-runs\n' > .gitignore
  commit "busy"
}
busy_base kept 'LAND_ROUNDS=2'
"$DANGLE" -y > "$tmp/out" 2>&1
check "LAND_ROUNDS: a base that keeps moving stops the landing, saying so" '[ ! -f a.txt ] && grep -q "kept moving (2 rounds" .git/dangle/logs/010.landing.log && [ "$(wc -l < .gate-runs)" -eq 3 ]'

busy_base keeps 'LAND_ROUNDS=0
LAND_TIMEOUT=1h'
"$DANGLE" -y > "$tmp/out" 2>&1
check "LAND_ROUNDS=0: the landing takes the base in until it lands" '[ -f a.txt ] && [ -f code-3.txt ] && [ "$(wc -l < .gate-runs)" -eq 4 ] && grep -q "1 landed" "$tmp/out"'
first=$(sed -n 1p .gate-runs)
read -r r_old r_new r_gated <<EOF2
$(sed -n 2p .gate-runs)
EOF2
check "the first gate is told nothing; a second gate is told what moved" \
  '[ "$first" = "none none none" ] && [ "$r_new" = "$(git log --format=%H -1 --grep="^code 1$" main)" ] && [ "$r_old" = "$(git rev-parse "$r_new^")" ] && git merge-base --is-ancestor "$r_old" "$r_gated" && ! git merge-base --is-ancestor "$r_new" "$r_gated"'

repo localcommit
plan 010-a.md a.txt
cat > .dangle/hooks/gate <<'EOF2'
#!/bin/sh
# First run: another runner lands on main, so the branch is gated again under the land lock.
# Second run: someone commits a plan on main in the main checkout, without pushing it.
echo run >> "$DANGLE_PRIMARY/.gate-runs"
cd "$DANGLE_PRIMARY" || exit 1
case $(wc -l < .gate-runs | tr -d ' ') in
  1) echo pushed > pushed.txt && git add pushed.txt && git commit -qm pushed && git push -q origin main ;;
  2) echo local > plans/local.md && git add plans/local.md && git commit -qm "local plan" ;;
esac
exit 0
EOF2
printf '.gate-runs\n' > .gitignore
commit "localcommit"
"$DANGLE" -y > "$tmp/out" 2>&1
check "a commit made on the base branch during the gate is kept and pushed with the landing" '[ -f a.txt ] && [ -f pushed.txt ] && [ -f plans/local.md ] && git log --format=%s main | grep -q "^local plan$" && [ "$(git rev-parse main)" = "$(git rev-parse origin/main)" ] && grep -q "1 landed" "$tmp/out"'

repo outoforder
plan 010-needs-later.md a.txt '<!-- dangle: depends=020 -->'
plan 020-first.md b.txt
plan 030-last.md c.txt
commit
"$DANGLE" -n > "$tmp/out" 2>&1
check "dry run orders a plan after the later-numbered plan it needs" '[ "$(grep -o "^  0[0-9]0" "$tmp/out" | tr -d " " | tr "\n" " ")" = "020 010 030 " ]'
"$DANGLE" -y > "$tmp/out" 2>&1
check "a plan that needs a later-numbered one runs after it, the same night" '[ -f a.txt ] && [ -f b.txt ] && [ "$(git log --format=%s main | sed -n 3p)" = "Plan 020-first.md" ]'

repo inside
"$DANGLE" new fix-typo > "$tmp/out" 2>&1
( cd .worktrees/fix-typo && echo typo > typo.txt && git add -A && git commit -qm "Fix the typo" &&
  "$DANGLE" land && [ -d "$PWD" ] && echo ok > cwd-ok ) > "$tmp/out" 2>&1; rc=$?
check "dangle land from inside the worktree keeps the shell's directory" '[ $rc = 0 ] && [ -f .worktrees/fix-typo/cwd-ok ]'
check "dangle land from inside still removes the worktree and its branch" '[ ! -e .worktrees/fix-typo/.git ] && [ -z "$(git worktree list | grep fix-typo)" ] && [ -z "$(git branch --list fix-typo)" ]'
check "a branch of one commit lands under that commit's subject" '[ "$(git log -1 --format=%s main)" = "Fix the typo" ]'
# exec, so the holder pid is the sleeper itself: kill must end the process whose cwd is in the tombstone
# (a plain subshell leaves sleep as an orphan on shells that do not exec it, as macOS's /bin/sh does not).
( cd .worktrees/fix-typo && exec sleep 5 ) & holder=$!
sleep 1
"$DANGLE" list > "$tmp/out" 2>&1
check "a placeholder another shell stands in is left alone" '[ -d .worktrees/fix-typo ]'
kill $holder 2>/dev/null; wait $holder 2>/dev/null
"$DANGLE" list > "$tmp/out" 2>&1
check "the next dangle command from outside removes the empty placeholder" '[ ! -d .worktrees/fix-typo ]'

"$DANGLE" new deep > "$tmp/out" 2>&1
( cd .worktrees/deep && mkdir sub && echo deep > deep.txt && git add -A && git commit -qm "Add deep" &&
  cd sub && "$DANGLE" land && [ -d "$PWD" ] && echo ok > cwd-ok ) > "$tmp/out" 2>&1; rc=$?
check "a landing from a subdirectory keeps that directory too" '[ $rc = 0 ] && [ -f .worktrees/deep/sub/cwd-ok ] && [ ! -e .worktrees/deep/deep.txt ] && [ -f .worktrees/deep/.dangle-landed ]'
"$DANGLE" list > "$tmp/out" 2>&1
check "the placeholder with a subdirectory goes too" '[ ! -d .worktrees/deep ]'

repo parallel
plan 010-a.md a.txt
plan 020-b.md b.txt '<!-- dangle: depends=010 -->'
commit
sleep 300 & other=$!
mkdir -p .git/dangle/claims/010 && echo $other > .git/dangle/claims/010/pid
DANGLE_POLL=1 "$DANGLE" -y 020 > "$tmp/out" 2>&1 & run=$!
sleep 3
# The other terminal lands 010.
git mv plans/010-a.md plans/done/ 2>/dev/null || { mkdir -p plans/done && git mv plans/010-a.md plans/done/; }
echo a > a.txt && git add -A && git commit -qm "Plan 010" && git push -q origin main
kill $other; wait $run; rc=$?
check "a plan waits for a dependency another dangle is running, then runs" '[ $rc = 0 ] && grep -q "waiting for 010" "$tmp/out" && [ -f b.txt ]'

repo linthook
plan 010-a.md a.txt 'Run cargo test -p db'
commit
printf '#!/bin/sh\n! grep -l -- "cargo test -p" "$@"\n' > .dangle/hooks/lint
chmod +x .dangle/hooks/lint
"$DANGLE" lint > "$tmp/out" 2>&1; rc=$?
check "a lint hook adds the project's own checks" '[ $rc = 1 ] && grep -q "010-a.md" "$tmp/out" && grep -q "1 error" "$tmp/out"'

repo audit
echo made > old.txt && git add old.txt && git commit -qm "old work" && git push -q origin main
plan 010-old.md old.txt
plan 020-new.md new.txt
commit
"$DANGLE" audit > "$tmp/out" 2>&1
check "audit finds a plan already done, changes nothing" 'grep -q "audit  done" "$tmp/out" && grep -q "audit  todo" "$tmp/out" && [ -f plans/010-old.md ] && [ ! -e SHOULD-BE-UNDONE ] && [ -z "$(git status --porcelain)" ]'
"$DANGLE" audit --apply > "$tmp/out" 2>&1
check "audit --apply moves the done plans in one commit" '[ -f plans/done/010-old.md ] && [ -f plans/020-new.md ] && git log -1 --format=%s | grep -q "1 plan(s) already implemented"'

repo shortids
plan 2026-10-12-shop-A1-links.md a.txt
plan 2026-10-12-shop-A10-guides.md b.txt '<!-- dangle: depends=shop-A1 -->'
commit
"$DANGLE" -n > "$tmp/out" 2>&1
check "a short id names a plan by its first words" '[ "$(awk "NR>1{print \$1}" "$tmp/out" | tr "\n" " ")" = "shop-A1-links shop-A10-guides " ]'
"$DANGLE" -y shop-A1 > "$tmp/out" 2>&1
check "dangle shop-A1 runs shop-A1, not shop-A10" '[ -f a.txt ] && [ ! -f b.txt ]'
"$DANGLE" -y > "$tmp/out" 2>&1
check "depends=shop-A1 is met once shop-A1-links lands" '[ -f b.txt ]'

repo userconfig
mkdir -p "$XDG_CONFIG_HOME/dangle"
printf 'AGENT=pi:ollama-local/qwen3.8:latest\nALIAS_q=pi:x\n' > "$XDG_CONFIG_HOME/dangle/config"
printf 'BASE=main\nPLANS=plans\n' > .dangle/config
check "the user config sets the agent when the repository does not" '[ "$(res opus)" = "pi:opus|pi -p --mode json --approve --model opus" ] && [ "$(res q)" = "pi:x|pi -p --mode json --approve --model x" ]'
printf 'BASE=main\nPLANS=plans\nAGENT=codex\n' > .dangle/config
check "the repository config wins over the user config" '[ "$(res o3)" = "codex:o3|codex exec --dangerously-bypass-approvals-and-sandbox --model o3" ]'
rm -rf "$XDG_CONFIG_HOME/dangle"

repo heartbeat
plan 010-slow.md s.txt
commit
printf 'BASE=main\nPLANS=plans\nAGENT=%s\nHEARTBEAT=1s\n' "$tmp/slow-agent" > .dangle/config
printf '#!/bin/sh\necho "compiling things"\nsleep 3\nexec "%s" "$@"\n' "$tmp/agent" > "$tmp/slow-agent"; chmod +x "$tmp/slow-agent"
commit "slow agent"
"$DANGLE" -y > "$tmp/out" 2>&1
check "a heartbeat line shows the time and the last line of output" 'grep -q "\.\.\.    agent [0-9]*s  │ compiling things" "$tmp/out" && [ -f s.txt ]'

repo private
printf 'plans/\n' > .gitignore && git add .gitignore && git commit -qm ignore && git push -q origin main
plan 010-a.md a.txt
plan 020-b.md b.txt '<!-- dangle: depends=010 -->'
"$DANGLE" -y > "$tmp/out" 2>&1
check "private plans (ignored by git) run, land, and move to done/ on disk" '[ -f a.txt ] && [ -f b.txt ] && [ -f plans/done/010-a.md ] && [ -f plans/done/020-b.md ] && [ -z "$(git ls-files plans)" ]'
check "a private plan lands without its plan file in the commit" '! git show --stat HEAD | grep -q "plans/"'

repo hbstop
plan 010-a.md a.txt
commit
printf 'BASE=main\nPLANS=plans\nAGENT=%s\nHEARTBEAT=300s\n' "$tmp/agent" > .dangle/config
commit "long heartbeat"
start=$(date +%s); export start
"$DANGLE" -y 2>&1 | cat > "$tmp/out"
check "the heartbeat stops with the plan (a pipe after dangle closes at once)" '[ $(( $(date +%s) - start )) -lt 60 ] && [ -f a.txt ]'

repo tworunners
plan 010-a.md a.txt
plan 020-b.md b.txt
plan 030-c.md c.txt '<!-- dangle: depends=010 -->'
plan 040-d.md d.txt
commit
printf 'BASE=main\nPLANS=plans\nAGENT=%s\n' "$tmp/slow-agent" > .dangle/config
commit "slow"
"$DANGLE" -y > "$tmp/out1" 2>&1 & r1=$!
sleep 1
"$DANGLE" -y > "$tmp/out2" 2>&1 & r2=$!
wait $r1; export rc1=$?; wait $r2; export rc2=$?
check "two runners in two terminals: every plan lands exactly once" '[ $rc1 = 0 ] && [ $rc2 = 0 ] && [ -f a.txt ] && [ -f b.txt ] && [ -f c.txt ] && [ -f d.txt ] && [ "$(git log --format=%s main | grep -c "^Plan ")" = 4 ]'
check "two runners: both did some of the work" 'grep -q " landed " "$tmp/out1" && grep -q " landed " "$tmp/out2"'

repo jsonagent
plan 010-a.md a.txt
commit
cat > "$tmp/json-agent" <<'EOF2'
#!/bin/sh
echo '{"type":"tool_execution_start","toolName":"bash","args":{"command":"cargo test -p widgets"}}'
sleep 3
echo '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"All done."}]}}'
exec "$DANGLE_TEST_AGENT" "$@" > /dev/null
EOF2
chmod +x "$tmp/json-agent"
printf 'BASE=main\nPLANS=plans\nAGENT=%s\nHEARTBEAT=1s\n' "$tmp/json-agent" > .dangle/config
commit "json agent"
DANGLE_TEST_AGENT="$tmp/agent" "$DANGLE" -y > "$tmp/out" 2>&1
check "a JSON event stream becomes readable lines in the log and the heartbeat" 'grep -q "agent [0-9]*s  │ → bash cargo test -p widgets" "$tmp/out" && grep -q "^All done.$" .git/dangle/logs/010.log && [ -s .git/dangle/logs/010.jsonl ] && [ -f a.txt ]'

repo editor
plan 010-a.md a.txt
commit
# The agent amends its commit without --no-edit; your editor must not open.
cat > "$tmp/amend-agent" <<'EOF2'
#!/bin/sh
"$DANGLE_TEST_AGENT" "$@" && git commit --amend -q && touch "$DANGLE_TEST_TMP/amended"
EOF2
chmod +x "$tmp/amend-agent"
printf '#!/bin/sh\ntouch "%s/editor-opened"\nexit 1\n' "$tmp" > "$tmp/fake-editor"; chmod +x "$tmp/fake-editor"
printf 'BASE=main\nPLANS=plans\nAGENT=%s\n' "$tmp/amend-agent" > .dangle/config
commit "amend agent"
GIT_EDITOR="$tmp/fake-editor" DANGLE_TEST_TMP="$tmp" DANGLE_TEST_AGENT="$tmp/agent" "$DANGLE" -y > "$tmp/out" 2>&1
check "an agent's git commands never open an editor" '[ -f "$tmp/amended" ] && [ ! -e "$tmp/editor-opened" ] && [ -f a.txt ]'

repo pickup
plan 010-a.md a.txt
commit
# While 010 runs, "you" commit plan 020 and leave 030 uncommitted in the main checkout.
cat > "$tmp/writer-agent" <<'EOF2'
#!/bin/sh
if [ ! -f "$DANGLE_PRIMARY/plans/020-b.md" ]; then
  ( cd "$DANGLE_PRIMARY" &&
    printf '# Plan 020-b.md\n\nCreate: b.txt\n' > plans/020-b.md &&
    printf '# Plan 030-c.md\n\nCreate: c.txt\n' > plans/030-c.md &&
    git add plans/020-b.md && git commit -qm "plan 020" )
fi
exec "$DANGLE_TEST_AGENT" "$@"
EOF2
chmod +x "$tmp/writer-agent"
printf 'BASE=main\nPLANS=plans\nAGENT=%s\n' "$tmp/writer-agent" > .dangle/config
commit "writer agent"
DANGLE_TEST_AGENT="$tmp/agent" "$DANGLE" -y > "$tmp/out" 2>&1; rc=$?
check "a plan committed during the run is picked up and lands" '[ $rc = 0 ] && grep -q "picked up  020" "$tmp/out" && ! grep -q "picked up  010" "$tmp/out" && grep -q " 2/2  020 landed" "$tmp/out" && [ -f a.txt ] && [ -f b.txt ] && [ -f plans/done/020-b.md ]'
check "an uncommitted plan is left alone" '! grep -q " 030 " "$tmp/out" && [ ! -f c.txt ] && [ -f plans/030-c.md ]'
rm -f plans/030-c.md

repo pickup-ids
plan 010-a.md a.txt
commit
printf 'BASE=main\nPLANS=plans\nAGENT=%s\n' "$tmp/writer-agent" > .dangle/config
commit "writer agent"
DANGLE_TEST_AGENT="$tmp/agent" "$DANGLE" -y 010 > "$tmp/out" 2>&1; rc=$?
check "a run of only the ids given picks up nothing" '[ $rc = 0 ] && [ -f a.txt ] && [ ! -f b.txt ] && ! grep -q "picked up" "$tmp/out"'
rm -f plans/030-c.md
"$DANGLE" -y 020 --watch > "$tmp/out" 2>&1; rc=$?
check "--watch with ids needs --rest" '[ $rc != 0 ] && grep -q "add --rest" "$tmp/out"'

repo watch
plan 010-a.md a.txt
commit
DANGLE_POLL=1 "$DANGLE" -y --watch > "$tmp/out" 2>&1 & run=$!
i=0; while [ $i -lt 60 ] && ! grep -q "watching plans" "$tmp/out"; do sleep 0.5; i=$((i + 1)); done
plan 020-b.md b.txt
commit "plan 020"
i=0; while [ $i -lt 60 ] && ! grep -q "020 landed" "$tmp/out"; do sleep 0.5; i=$((i + 1)); done
# After a landing dangle still records the time, picks up and prunes before it watches again.
# Signal it there, so the test checks a signal during the wait, not one that races the bookkeeping.
i=0; while [ $i -lt 60 ] && [ "$(grep -c "watching plans" "$tmp/out")" -lt 2 ]; do sleep 0.5; i=$((i + 1)); done
kill -TERM $run; wait $run; rc=$?
check "--watch waits for a new plan, runs it, and ends on a signal with a summary" '[ $rc = 0 ] && grep -q "picked up  020" "$tmp/out" && grep -q "stopped watching" "$tmp/out" && [ -f b.txt ] && grep -q "2 landed" .git/dangle/last-run.md'

# A remote that cannot be reached: the fetch warning names git's real reason, once per distinct
# failure, and the run goes on with the local base branch.
repo unreachable
plan 010-a.md a.txt
commit
git remote set-url origin "$tmp/no-such-remote.git"
"$DANGLE" -y > "$tmp/out" 2>&1
check "an unreachable remote says why it could not fetch" 'grep -q "could not fetch origin/main" "$tmp/out" && grep -q "does not appear to be a git repository" "$tmp/out"'
check "the same fetch error is not repeated" '[ "$(grep -c "could not fetch" "$tmp/out")" = 1 ]'
"$DANGLE" doctor > "$tmp/out" 2>&1
check "doctor warns when the remote cannot be reached" 'grep -q "cannot reach origin" "$tmp/out" && grep -q "does not appear to be a git repository" "$tmp/out"'
# The merge queue (QUEUE=batch): a landing waits in the queue; one gate runs for every branch
# waiting, and a failed batch is split until the branch that broke it is found.
queue_repo() { # <name> <gate script>
  repo "$1"
  printf 'BASE=main\nPLANS=plans\nAGENT=%s\nQUEUE=batch\nFIXES=0\n' "$tmp/agent" > .dangle/config
  printf '%s\n' "$2" > .dangle/hooks/gate
  printf '.gate-runs\n' > .gitignore
  commit "queue"
}
branch_with() { # <branch> <file> [content]
  "$DANGLE" new "$1" > /dev/null 2>&1
  ( cd ".worktrees/$1" && echo "${3:-$1}" > "$2" && git add -A && git commit -qm "add $1" )
}
export DANGLE_QUEUE_POLL=1
counting_gate='#!/bin/sh
echo run >> "$DANGLE_PRIMARY/.gate-runs"
sleep 6
[ ! -e BAD ] || { echo "BAD file present"; exit 1; }'

queue_repo queue "$counting_gate"
branch_with qa qa.txt; branch_with qb qb.txt; branch_with qc qc.txt
( cd .worktrees/qb && touch BAD && git add -A && git commit -qm "bad" )
"$DANGLE" land qa > "$tmp/outa" 2>&1 & ra=$!
sleep 1
"$DANGLE" land qb > "$tmp/outb" 2>&1 & rb=$!
"$DANGLE" land qc > "$tmp/outc" 2>&1 & rq=$!
wait $ra; export rca=$?; wait $rb; export rcb=$?; wait $rq; export rcc=$?
cat "$tmp/outa" "$tmp/outb" "$tmp/outc" > "$tmp/out"
check "queue: the branches that waited are gated as one batch" 'grep -q "gating 2 branch(es)" "$tmp/out"'
check "queue: a failed batch is split; the good branch lands, the bad one fails" '[ $rca = 0 ] && [ $rcc = 0 ] && [ $rcb = 1 ] && [ -f qa.txt ] && [ -f qc.txt ] && [ ! -f qb.txt ] && grep -q "the gate failed for qb" "$tmp/out" && grep -q "BAD file present" .git/dangle/logs/qb.gate.log'
check "queue: one gate per batch, then one per half" '[ "$(wc -l < .gate-runs | tr -d " ")" = 4 ]'
check "queue: one squashed commit per branch, pushed" '[ "$(git log --format=%s main | grep -c "^add q")" = 2 ] && [ "$(git rev-parse main)" = "$(git rev-parse origin/main)" ]'
check "queue: the queue worktree stays; landed worktrees go" '[ -d .worktrees/dangle-queue ] && [ ! -d .worktrees/qa ] && [ -d .worktrees/qb ] && [ -z "$(ls .git/dangle/queue)" ]'

# A git command stopped half-way in the queue worktree leaves index.lock; one deleted by hand
# leaves a registration without a folder. Neither hands the next branch back.
queue_repo queueheal '#!/bin/sh
exit 0'
branch_with ha ha.txt
"$DANGLE" land ha > "$tmp/out" 2>&1
lock=$(git -C .worktrees/dangle-queue rev-parse --path-format=absolute --git-path index.lock)
: > "$lock"
branch_with hb hb.txt
DANGLE_INDEX_LOCK_GRACE=0 "$DANGLE" land hb > "$tmp/out" 2>&1; export rc=$?
check "queue: a stale index.lock in the queue worktree is removed and the branch lands" '[ $rc = 0 ] && [ -f hb.txt ] && [ ! -e "$lock" ] && grep -q "left by a git command that was stopped" "$tmp/out"'
: > "$lock"
branch_with hc hc.txt
"$DANGLE" land hc > "$tmp/out" 2>&1; export rc=$?
check "queue: a fresh index.lock is left alone" '[ $rc != 0 ] && [ -e "$lock" ] && [ ! -f hc.txt ]'
rm -f "$lock"
rm -rf .worktrees/dangle-queue
branch_with hd hd.txt
"$DANGLE" land hd > "$tmp/out" 2>&1; export rc=$?
check "queue: a deleted queue worktree is made again" '[ $rc = 0 ] && [ -f hd.txt ] && [ -e .worktrees/dangle-queue/.git ]'

queue_repo queueconflict "$counting_gate"
branch_with qa qa.txt; branch_with qx README x; branch_with qy README y
"$DANGLE" land qa > "$tmp/outa" 2>&1 & ra=$!
sleep 1
"$DANGLE" land qx > "$tmp/outb" 2>&1 & rb=$!
sleep 0.2
"$DANGLE" land qy > "$tmp/outc" 2>&1 & rq=$!
wait $ra; wait $rb; export rcx=$?; wait $rq; export rcy=$?
cat "$tmp/outa" "$tmp/outb" "$tmp/outc" > "$tmp/out"
check "queue: a branch that conflicts with one ahead of it is handed back" '[ $rcx = 0 ] && [ $rcy = 1 ] && [ "$(cat README)" = x ] && grep -q "qy conflicts with a branch ahead of it" "$tmp/out" && grep -q "conflicts" "$tmp/outc"'

queue_repo queuenogate '#!/bin/sh
echo run >> "$DANGLE_PRIMARY/.gate-runs"; exit 1'
branch_with rel rel.txt
"$DANGLE" land rel --no-gate > "$tmp/out" 2>&1; export rc=$?
check "queue: --no-gate lands through the queue without the gate" '[ $rc = 0 ] && [ -f rel.txt ] && grep -q "landing without the gate: rel" "$tmp/out" && [ ! -f .gate-runs ]'

queue_repo queuerun '#!/bin/sh
[ ! -e BAD ] || exit 1'
plan 010-a.md a.txt
plan 020-b.md b.txt
commit
"$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "queue: a run lands its plans through the queue" '[ $rc = 0 ] && [ -f a.txt ] && [ -f b.txt ] && [ -f plans/done/020-b.md ] && grep -q "queue  submitted" "$tmp/out" && git log -1 --format=%s | grep -q "^Plan 020-b.md$"'

# .dangle/hooks/precheck: a branch broken on its own never joins a batch; it gets its fix-ups
# before the queue, and the good branches are gated together once.
queue_repo queueprecheck "$counting_gate"
printf '%s\n' '#!/bin/sh' \
  'echo check >> "$DANGLE_PRIMARY/.precheck-runs"' \
  '[ ! -e BAD ] || { echo "precheck: BAD file present"; exit 1; }' > .dangle/hooks/precheck
chmod +x .dangle/hooks/precheck
printf '.gate-runs\n.precheck-runs\n' > .gitignore
commit "precheck"
branch_with pa pa.txt; branch_with pb pb.txt
( cd .worktrees/pb && touch BAD && git add -A && git commit -qm "bad" )
"$DANGLE" land pa > "$tmp/outa" 2>&1 & ra=$!
"$DANGLE" land pb > "$tmp/outb" 2>&1 & rb=$!
wait $ra; export rca=$?; wait $rb; export rcb=$?
cat "$tmp/outa" "$tmp/outb" > "$tmp/out"
check "precheck: a branch that fails it never joins the queue" '[ $rca = 0 ] && [ $rcb = 1 ] && [ -f pa.txt ] && [ ! -f pb.txt ] && grep -q "the precheck failed" "$tmp/outb" && ! grep -q "queue  submitted" "$tmp/outb" && grep -q "precheck: BAD file present" .git/dangle/logs/pb.precheck.log'
check "precheck: the gate ran once, for the good branch alone" '[ "$(wc -l < .gate-runs | tr -d " ")" = 1 ]'

branch_with pc pc.txt
( cd .worktrees/pc && touch BAD && git add -A && git commit -qm "bad" )
rm -f .precheck-runs .gate-runs
printf 'BASE=main\nPLANS=plans\nAGENT=%s\nQUEUE=batch\nFIXES=1\n' "$tmp/agent" > .dangle/config
commit "one fix-up"
"$DANGLE" land pc --fix > "$tmp/out" 2>&1; export rc=$?
check "precheck: a failure gets a fix-up, then the branch joins the queue and lands" '[ $rc = 0 ] && [ -f pc.txt ] && [ ! -f BAD ] && grep -q "check  failed; fix-up 1 of 1" "$tmp/out" && grep -q "queue  submitted" "$tmp/out" && [ "$(wc -l < .precheck-runs | tr -d " ")" = 2 ] && [ "$(wc -l < .gate-runs | tr -d " ")" = 1 ]'

branch_with pd pd.txt
( cd .worktrees/pd && touch BAD && git add -A && git commit -qm "bad" )
"$DANGLE" land pd --no-gate > "$tmp/out" 2>&1; export rc=$?
check "precheck: --no-gate skips it" '[ $rc = 0 ] && [ -f pd.txt ] && ! grep -q "hooks/precheck" "$tmp/out"'

# A fix-up that does not fix it: once FIXES are spent the landing fails, the branch never joins
# the queue, and its worktree is kept.
printf '#!/bin/sh\nprompt=$(eval "printf %%s \\"\\${$#}\\"")\ncase $prompt in *"checks failed"*) echo try >> tried.txt; git add -A; git commit -qm "not a fix"; exit 0 ;; esac\nexec "%s" "$@"\n' "$tmp/agent" > "$tmp/agent-nofix"
chmod +x "$tmp/agent-nofix"
branch_with pe pe.txt
( cd .worktrees/pe && touch BAD && git add -A && git commit -qm "bad" )
rm -f .precheck-runs .gate-runs
printf 'BASE=main\nPLANS=plans\nAGENT=%s\nQUEUE=batch\nFIXES=1\n' "$tmp/agent-nofix" > .dangle/config
commit "a fix agent that does not fix"
"$DANGLE" land pe --fix > "$tmp/out" 2>&1; export rc=$?
check "precheck: once its fix-ups are spent, the landing fails outside the queue" '[ $rc = 1 ] && [ ! -f pe.txt ] && grep -q "check  failed; fix-up 1 of 1" "$tmp/out" && grep -q "the precheck failed" "$tmp/out" && ! grep -q "queue  submitted" "$tmp/out" && [ "$(wc -l < .precheck-runs | tr -d " ")" = 2 ] && [ ! -e .gate-runs ] && [ -d .worktrees/pe ] && [ -f .worktrees/pe/tried.txt ]'

# ---------------------------------------------------------------- landings run in the run
# A landing (gate, fix-ups, the merge queue) runs in the same process as the plan: the next plan
# starts only once it has landed. A PIPELINE= line (from an older dangle) changes nothing.
slow_gate='#!/bin/sh
sleep 2'
export DANGLE_POLL=1

repo sequential
printf 'PIPELINE=1\n' >> .dangle/config
printf '%s\n' "$slow_gate" > .dangle/hooks/gate
plan 010-a.md a.txt
plan 020-b.md b.txt
commit
"$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "sequential: both plans land" '[ $rc = 0 ] && [ -f a.txt ] && [ -f b.txt ] && grep -q "2 landed" "$tmp/out"'
check "sequential: the next plan starts only after the first landed" '
  first_land=$(grep -n "  land   .* on main" "$tmp/out" | head -n 1 | cut -d: -f1)
  [ -n "$first_land" ] &&
  [ "$(grep -n "  010  Plan" "$tmp/out" | head -n 1 | cut -d: -f1)" -lt "$first_land" ] &&
  [ "$first_land" -lt "$(grep -n "  020  Plan" "$tmp/out" | head -n 1 | cut -d: -f1)" ]'
check "sequential: nothing is left to land in the background" '[ ! -d .git/dangle/bg ] && [ ! -d .git/dangle/ready ] && [ -z "$(ls .git/dangle/logs/*.land.log 2>/dev/null)" ]'

# A plan an earlier, unfinished landing moved to done/ and an agent then put back is in both
# folders: it still lands, and only the done copy is left.
repo bothplaces
plan 010-a.md a.txt
commit
"$DANGLE" new plan-010 > /dev/null 2>&1
( cd .worktrees/plan-010 && mkdir -p plans/done && cp plans/010-a.md plans/done/ && echo a > a.txt &&
  git add -A && git commit -qm "dangle: plan 010 done, and put back" )
"$DANGLE" -y 010 > "$tmp/out" 2>&1; export rc=$?
check "both-places: a plan in plans/ and done/ lands" '[ $rc = 0 ] && [ -f a.txt ] && [ -f plans/done/010-a.md ] && [ ! -f plans/010-a.md ]'

# AGENT_SLOTS=1: two runners on one clone never run two agents at once.
repo slots
printf '#!/bin/sh\nmkdir "$DANGLE_PRIMARY/.agent-on" 2>/dev/null || touch "$DANGLE_PRIMARY/.overlap"\nsleep 2\nrmdir "$DANGLE_PRIMARY/.agent-on"\nexec "%s" "$@"\n' "$tmp/agent" > "$tmp/slow-agent"
chmod +x "$tmp/slow-agent"
printf 'BASE=main\nPLANS=plans\nAGENT=%s\nFIXES=1\nAGENT_SLOTS=1\n' "$tmp/slow-agent" > .dangle/config
printf '.agent-on\n.overlap\n' > .gitignore
plan 010-a.md a.txt
plan 020-b.md b.txt
plan 030-c.md c.txt
commit
DANGLE_SLOT_POLL=1 "$DANGLE" -y > "$tmp/out" 2>&1 &
first=$!
sleep 1
DANGLE_SLOT_POLL=1 "$DANGLE" -y > "$tmp/out2" 2>&1
wait "$first"
check "slots: every plan lands and no two agents ran at once" '[ -f a.txt ] && [ -f b.txt ] && [ -f c.txt ] && [ ! -e .overlap ] && [ -z "$(ls .git/dangle/slots 2>/dev/null)" ] && grep -q "waiting for a free agent slot" "$tmp/out" "$tmp/out2"'

# SLOT_AGENTS: only the named agents take a slot; another agent runs beside them at once.
repo slotagents
printf 'BASE=main\nPLANS=plans\nAGENT=local\nFIXES=1\nAGENT_SLOTS=1\nSLOT_AGENTS=local\nALIAS_local=%s\nALIAS_cloud=%s\n' "$tmp/slow-agent" "$tmp/slow-agent" > .dangle/config
printf '.agent-on\n.overlap\n' > .gitignore
plan 010-a.md a.txt
plan 020-b.md b.txt
commit
DANGLE_SLOT_POLL=1 "$DANGLE" -y 010 > "$tmp/out" 2>&1 &
first=$!
sleep 1
DANGLE_SLOT_POLL=1 "$DANGLE" -y -a cloud 020 > "$tmp/out2" 2>&1
wait "$first"
check "slot-agents: an agent not in SLOT_AGENTS runs beside a slotted one" '[ -f a.txt ] && [ -f b.txt ] && [ -e .overlap ] && ! grep -q "waiting for a free agent slot" "$tmp/out" "$tmp/out2"'
unset DANGLE_POLL

# ---------------------------------------------------------------- REMOTE_CLAIMS
# Claims as refs on the remote: a plan another computer runs is left to it.
remote_claim_on() { # <id> [committer date]: a claim pushed by the computer "elsewhere"
  e=$(git hash-object -t tree -w /dev/null)
  c=$(printf 'dangle claim %s\n\nhost elsewhere\npid 1\n' "$1" | GIT_COMMITTER_DATE="${2:-$(date -R)}" git commit-tree "$e")
  git push -q origin "$c:refs/dangle/claims/$1"
}

repo remote-claims
printf 'REMOTE_CLAIMS=1\n' >> .dangle/config
plan 010-a.md a.txt
plan 020-b.md b.txt
commit
remote_claim_on 010
"$DANGLE" status > "$tmp/out" 2>&1
check "claims: status shows a plan claimed on another computer" 'grep -q "^010 *running" "$tmp/out" && grep -q "on elsewhere" "$tmp/out"'
( sleep 6; git push -q origin :refs/dangle/claims/010 ) &
DANGLE_POLL=1 "$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
wait
check "claims: a plan claimed elsewhere waits; the free one runs first" \
  'grep -q "another dangle is running it (010 on elsewhere)" "$tmp/out" &&
   [ "$(git log --format=%s main | head -n 2 | tr "\n" ,)" = "Plan 010-a.md,Plan 020-b.md," ]'
check "claims: it runs once released, and no claim is left on the remote" \
  '[ $rc = 0 ] && [ -f a.txt ] && [ -z "$(git ls-remote origin "refs/dangle/claims/*")" ]'

repo remote-claims-stale
printf 'REMOTE_CLAIMS=1\n' >> .dangle/config
plan 010-a.md a.txt
commit
remote_claim_on 010 "2020-01-01T00:00:00Z"
"$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "claims: a stale claim is taken over" '[ $rc = 0 ] && [ -f a.txt ] && grep -q "took over a stale claim on 010" "$tmp/out"'

# ---------------------------------------------------------------- disk
# A kept worktree is build output nobody is using: dangle prunes it (with the project's
# prune hook) when it has been idle long enough, is too big, or `dangle prune --rm` finds it
# with no work of its own. It never touches a worktree in use or with changes.
repo prune
printf 'PRUNE_DAYS=1\nPRUNE_AFTER_RUNS=0\n' >> .dangle/config
cat > .dangle/hooks/prune <<'EOF'
#!/bin/sh
printf '%s %s %s\n' "$DANGLE_BRANCH" "$DANGLE_PRUNE_DAYS" "$DANGLE_PRUNE_REASON" >> "$DANGLE_PRIMARY/pruned"
rm -rf junk
EOF
chmod +x .dangle/hooks/prune
printf 'junk*/\n' > .gitignore
plan 010-stuck.md a.txt 'Agent: idle'
commit
"$DANGLE" -y 010 > "$tmp/out" 2>&1
mkdir -p .worktrees/plan-010/junk && echo x > .worktrees/plan-010/junk/x
touch -t 202001010000 .git/dangle/results/010

"$DANGLE" prune -n > "$tmp/out" 2>&1
check "prune -n shows an idle worktree and its size, without running the hook" \
  'grep -q "would prune plan-010 (idle, " "$tmp/out" && [ ! -f pruned ]'

"$DANGLE" prune > "$tmp/out" 2>&1
check "prune runs the hook with the days and the reason" \
  'grep -q "^plan-010 1 idle$" pruned && [ ! -d .worktrees/plan-010/junk ]'
check "prune says what it freed" 'grep -q "pruned 1 worktree(s)" "$tmp/out"'

# A worktree pruned once is not pruned again until its build output has grown back: the same
# idle worktree would otherwise be pruned, and reported, on every pass of every run.
"$DANGLE" prune > "$tmp/out" 2>&1
check "a worktree pruned recently is not pruned again" \
  '! grep -q "pruning  plan-010" "$tmp/out" && [ "$(grep -c "^plan-010 " pruned)" = 1 ]'
check "a manual prune says there is nothing left to prune" 'grep -q "nothing to prune" "$tmp/out"'

"$DANGLE" prune --all > "$tmp/out" 2>&1
check "prune --all ignores the memory and runs the hook anyway" \
  '[ "$(grep -c "^plan-010 " pruned)" = 2 ]'

mkdir -p .worktrees/plan-010/junk2
dd if=/dev/zero of=.worktrees/plan-010/junk2/big bs=1048576 count=20 2>/dev/null
"$DANGLE" prune > "$tmp/out" 2>&1
check "a worktree whose build output grew back is pruned again" \
  'grep -q "pruning  plan-010" "$tmp/out" && [ "$(grep -c "^plan-010 " pruned)" = 3 ]'

printf 'wip\n' >> .worktrees/plan-010/README
"$DANGLE" prune --all > "$tmp/out" 2>&1
check "prune leaves a worktree with uncommitted changes alone" 'grep -q "skip     plan-010" "$tmp/out"'
git -C .worktrees/plan-010 checkout -q -- README

mkdir -p .worktrees/plan-010/junk3
dd if=/dev/zero of=.worktrees/plan-010/junk3/big bs=1048576 count=20 2>/dev/null
plan 020-next.md b.txt
commit "plan 020"
"$DANGLE" -y 020 > "$tmp/out" 2>&1
check "a run prunes an idle worktree whose build output grew back" \
  'grep -q "pruning  plan-010 (idle)" "$tmp/out" && [ "$(grep -c "^plan-010 " pruned)" = 4 ]'
check "the run's own housekeeping does not prune it again" \
  '[ "$(grep -c "^plan-010 " pruned)" = 4 ]'

# A worktree the hook cannot get under the size cap says so, instead of being pruned silently
# on every run from then on.
git worktree add -q --detach .worktrees/big main
mkdir -p .worktrees/big/junk2
dd if=/dev/zero of=.worktrees/big/junk2/big bs=1048576 count=1100 2>/dev/null
"$DANGLE" prune --max-gb 1 > "$tmp/out" 2>&1
check "prune says when a worktree stays over the size cap" \
  'grep -q "pruning  @big (size" "$tmp/out" &&
   grep -q "note     @big is still 1.1G after pruning (over PRUNE_MAX_GB=1" "$tmp/out"'
rm -rf .worktrees/big/junk2

"$DANGLE" prune --rm --all > "$tmp/out" 2>&1
check "prune --rm removes a plan worktree with no commits of its own" \
  '[ ! -d .worktrees/plan-010 ] && grep -q "removed  plan-010" "$tmp/out"'
check "removing a worktree forgets what it held" '[ ! -f .git/dangle/pruned/plan-010 ]'

git worktree add -q --detach .worktrees/side main
mkdir -p .worktrees/side/junk && echo x > .worktrees/side/junk/x
"$DANGLE" prune --all > "$tmp/out" 2>&1
check "prune runs the hook in a detached worktree and keeps it" \
  '[ ! -d .worktrees/side/junk ] && [ -d .worktrees/side ]'

repo prune-nohook
plan 010-stuck.md a.txt 'Agent: idle'
commit
"$DANGLE" -y 010 > "$tmp/out" 2>&1
"$DANGLE" prune > "$tmp/out" 2>&1
check "prune without a hook says where the policy lives" 'grep -q "no .dangle/hooks/prune" "$tmp/out"'

# A finished plan's worktree is build output too. After PRUNE_AFTER_RUNS plan cycles without
# use, dangle removes the worktree and keeps a branch that has commits of its own, so
# `dangle <id>` can still continue it. It needs no prune hook: fetching a recovery copy is not
# the project's policy.
repo retire
printf 'PRUNE_AFTER_RUNS=2\nFIXES=0\n' >> .dangle/config
plan 010-stuck.md a.txt 'Agent: broken'
plan 020-next.md b.txt
plan 030-last.md c.txt
commit
"$DANGLE" -y 010 > "$tmp/out" 2>&1
check "retire: a failed plan keeps its worktree" \
  '[ -d .worktrees/plan-010 ] && git show-ref -q --verify refs/heads/plan-010'
"$DANGLE" -y 020 > "$tmp/out" 2>&1
check "retire: one plan cycle later it is still kept" '[ -d .worktrees/plan-010 ]'
"$DANGLE" -y 030 > "$tmp/out" 2>&1
check "retire: two plan cycles later the worktree goes and the branch stays" \
  '[ ! -d .worktrees/plan-010 ] && git show-ref -q --verify refs/heads/plan-010 && grep -q "retired  plan-010" "$tmp/out"'
"$DANGLE" status > "$tmp/out" 2>&1
check "retire: status shows the plan failed with its branch kept, not ready" \
  'grep -q "^010 *failed" "$tmp/out"'
"$DANGLE" -y 010 > "$tmp/out" 2>&1 || true
check "retire: dangle <id> recreates the worktree from the kept branch" '[ -d .worktrees/plan-010 ]'

repo retire-untracked
printf 'PRUNE_AFTER_RUNS=1\n' >> .dangle/config
plan 010-stuck.md a.txt 'Agent: idle'
plan 020-next.md b.txt
commit
"$DANGLE" -y 010 > "$tmp/out" 2>&1
echo keep > .worktrees/plan-010/untracked.txt
"$DANGLE" -y 020 > "$tmp/out" 2>&1
check "retire: a worktree with untracked files is kept, with the reason" \
  '[ -d .worktrees/plan-010 ] && grep -q "keep     plan-010 .*untracked" "$tmp/out"'

repo retire-off
printf 'PRUNE_AFTER_RUNS=0\n' >> .dangle/config
plan 010-stuck.md a.txt 'Agent: idle'
plan 020-next.md b.txt
plan 030-last.md c.txt
commit
"$DANGLE" -y 010 > "$tmp/out" 2>&1
"$DANGLE" -y 020 > "$tmp/out" 2>&1
"$DANGLE" -y 030 > "$tmp/out" 2>&1
check "retire: PRUNE_AFTER_RUNS=0 turns it off" '[ -d .worktrees/plan-010 ]'

repo retire-submitted
plan 010-a.md a.txt
plan 020-b.md b.txt
commit
printf '#!/bin/sh\ngit push -q "$DANGLE_REMOTE" "HEAD:refs/heads/pr-$DANGLE_BRANCH"\n' > .dangle/hooks/land
chmod +x .dangle/hooks/land
commit "pr hook"
"$DANGLE" -y > "$tmp/out" 2>&1
mkdir -p plans/done
git mv plans/010-a.md plans/done/010-a.md
commit "land 010"
"$DANGLE" -y > "$tmp/out" 2>&1
check "retire: a submitted plan that landed is cleared and its worktree retired" \
  '[ ! -f .git/dangle/submitted/010 ] && [ ! -d .worktrees/plan-010 ] && [ -z "$(git branch --list plan-010)" ]'

repo branch-gc
plan 010-a.md a.txt
commit
git branch plan-099 main
"$DANGLE" -y > "$tmp/out" 2>&1
check "retire: a plan branch with no worktree and no work of its own is removed" \
  '[ -z "$(git branch --list plan-099)" ] && grep -q "removed  plan-099" "$tmp/out"'

repo add-ids
plan 010-one.md one.txt
mkdir -p plans/done plans/hold
printf '# old\n' > plans/done/030-old.md
printf '# parked\n' > plans/hold/020-parked.md
commit
f=$("$DANGLE" add next-thing "Next thing" 2> "$tmp/out")
check "add takes one past the highest id in every folder" \
  '[ "${f##*/}" = 031-next-thing.md ] && [ "$f" -ef plans/031-next-thing.md ] && [ "$(head -n 1 "$f")" = "# Next thing" ]'
f2=$("$DANGLE" add second 2>/dev/null)
check "a second add takes the next number, even before the first is committed" \
  '[ "${f2##*/}" = "032-second.md" ] && grep -q "^# second$" "$f2"'
git clone -q -b main "$tmp/add-ids.git" "$tmp/add-other" && (cd "$tmp/add-other" &&
  printf '# theirs\n' > plans/040-theirs.md && git add -A && git commit -qm theirs && git push -q origin main)
git fetch -q origin
f3=$("$DANGLE" add after-remote 2>/dev/null)
check "add counts the plans another computer pushed" '[ "${f3##*/}" = "041-after-remote.md" ]'
"$DANGLE" add a > /dev/null 2>&1 & "$DANGLE" add b > /dev/null 2>&1 & wait
check "two adds at once take two numbers" \
  '{ [ -f plans/042-a.md ] && [ -f plans/043-b.md ]; } || { [ -f plans/042-b.md ] && [ -f plans/043-a.md ]; }'
"$DANGLE" add 'bad name' > "$tmp/out" 2>&1
check "add refuses a name with a space" 'grep -q "a plan name is" "$tmp/out"'
printf '# dup\n' > plans/030-dup.md
printf '# dup2\n' > plans/020-dup2.md
"$DANGLE" lint > "$tmp/out" 2>&1
check "lint fails an active plan with a landed plan's id" 'grep -q "id 030 is a landed plan" "$tmp/out"'
check "lint warns of an active plan with a parked plan's id" 'grep -q "id 020 is also a parked" "$tmp/out"'

repo add-dated
printf '# a\n' > plans/2026-01-01-0099-a.md
commit
f=$("$DANGLE" add b 2>/dev/null)
check "add keeps the date prefix and the number's width" \
  '[ "${f##*/}" = "$(date +%F)-0100-b.md" ]'

# A branch that empties files or puts a landed plan back does not land (wenmar plan 3970).
repo damage
plan 010-one.md one.txt
commit
"$DANGLE" -y > "$tmp/out" 2>&1
plan 020-two.md two.txt 'Agent: truncate'
commit
"$DANGLE" -y > "$tmp/out" 2>&1
check "damage: a branch that empties a file and puts a landed plan back fails" \
  'grep -q "020 FAILED.*the branch empties README (and 1 more)" "$tmp/out" && [ ! -f two.txt ] && [ "$(cat README)" = base ]'
check "damage: each finding is listed" 'grep -q "damage puts the landed plan 010-one.md back in plans" "$tmp/out"'
check "damage: the landed plan stays done" '[ -s plans/done/010-one.md ] && [ ! -f plans/010-one.md ]'
check "damage: why is kept in the land log" 'grep -q "failed: the branch empties README" .git/dangle/logs/020.landing.log'
( cd .worktrees/plan-020 && git checkout -q main -- README && git rm -q plans/010-one.md && git commit -qm restore )
( cd .worktrees/plan-020 && "$DANGLE" land ) > "$tmp/out" 2>&1
check "damage: restored, the branch lands" '[ -f two.txt ] && [ -s plans/done/010-one.md ] && [ "$(cat README)" = base ]'

repo damage-allowed
printf 'ALLOW_EMPTIED=1\n' >> .dangle/config
echo text > notes.txt
commit
plan 010-one.md one.txt
commit
git checkout -q -b plan-x && : > notes.txt && git commit -qam empty && git checkout -q main
"$DANGLE" new emptied > /dev/null 2>&1
( cd .worktrees/emptied && git merge -q plan-x && "$DANGLE" land ) > "$tmp/out" 2>&1
check "damage: ALLOW_EMPTIED=1 lets a branch empty a file" '[ -f notes.txt ] && [ ! -s notes.txt ]'

# ---------------------------------------------------------------- lanes
# lane= splits the plans between computers: a runner takes only its LANE's plans (none: those
# with no lane), any takes all, and ids named run whatever their lane.
repo lanes
plan 010-api.md api.txt
plan 020-phone.md phone.txt '<!-- dangle: lane=mobile -->'
plan 030-desk.md desk.txt
commit
"$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "lanes: a runner with no LANE leaves the mobile plan alone" '[ $rc = 0 ] && [ -f api.txt ] && [ -f desk.txt ] && [ ! -f phone.txt ] && grep -q "2 plan(s), no lane" "$tmp/out"'
"$DANGLE" status > "$tmp/out" 2>&1
check "lanes: status names a plan's lane" 'grep -A1 "^020 " "$tmp/out" | grep -q "lane mobile"'
plan 040-phone2.md phone2.txt '<!-- dangle: lane=mobile -->'
commit
"$DANGLE" -n --lane mobile > "$tmp/out" 2>&1
check "lanes: --lane mobile would run only the mobile plans" 'grep -q "2 plan(s), lane mobile" "$tmp/out" && grep -q "^  020 " "$tmp/out" && grep -q "^  040 " "$tmp/out"'
DANGLE_LANE=mobile "$DANGLE" -y > "$tmp/out" 2>&1; export rc=$?
check "lanes: DANGLE_LANE=mobile lands the mobile plans" '[ $rc = 0 ] && [ -f phone.txt ] && [ -f phone2.txt ]'

repo lanes-ids
plan 010-phone.md phone.txt '<!-- dangle: lane=mobile -->'
plan 020-any.md any.txt
commit
"$DANGLE" -y 010 > "$tmp/out" 2>&1
check "lanes: an id named on the command line runs whatever its lane" '[ -f phone.txt ]'
printf 'LANE=mobile\n' >> .dangle/config
plan 030-phone.md phone3.txt '<!-- dangle: lane=mobile -->'
commit
"$DANGLE" -y --lane any > "$tmp/out" 2>&1
check "lanes: --lane any runs every plan" '[ -f any.txt ] && [ -f phone3.txt ]'

# Two computers (two clones of one remote): the mobile plan depends on a plan with no lane. The
# mobile runner waits for it, and its wait's fetch takes in the landing from the other computer.
repo lanes-wait
printf 'REMOTE_CLAIMS=1\n' >> .dangle/config
plan 010-api.md api.txt
plan 020-phone.md phone.txt '<!-- dangle: depends=010 lane=mobile -->'
commit
git clone -q -b main "$tmp/lanes-wait.git" "$tmp/lanes-wait-other"
DANGLE_POLL=1 "$DANGLE" -y --lane mobile > "$tmp/out" 2>&1 & run=$!
sleep 3
check "lanes: a dependency in another lane is waited for, not skipped" 'grep -q "waiting for 010: another lane runs it (010 in lane none)" "$tmp/out" && kill -0 $run'
( cd "$tmp/lanes-wait-other" && "$DANGLE" -y ) > "$tmp/out2" 2>&1
wait $run; export rc=$?
git pull -q --ff-only origin main 2>/dev/null
check "lanes: once the other computer lands it, the mobile plan runs" '[ $rc = 0 ] && [ -f api.txt ] && [ -f phone.txt ] && grep -q "1 landed" "$tmp/out"'

echo
echo "$pass passed, $failed failed"
[ $failed = 0 ]
