# After the precheck: two ideas, on hold until there is data

`.dangle/hooks/precheck` shipped in bd887ec: a branch passes the gate's quick steps in its own
worktree before it joins a batch. These two ideas wait until the gate logs show how often a batch
still fails when every branch in it passed its precheck.

- **A batch of two is a pair of solo gates.** Splitting a failed batch of two always gates both
  halves alone, so when such batches still fail often, gating each branch alone from the start
  costs less. Cheap to try: a switch where the batch is split. Worth it only if the failure rate
  after the precheck stays high.
- **Blame by step, not by halves.** When a batch fails, the gate log says which steps failed; a
  project hook ("which of these branches can affect step X") could hand back the one branch and
  land the rest without a split. Costly: dangle would have to read step names from the gate, and
  each project would have to keep a new hook accurate (a wrong answer lands a broken branch).
  Only if failures in the slow steps are common and easy to pin on one branch.
