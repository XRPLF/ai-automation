# Testing new-contributor-policy

For the developer who changes this tool. The suite needs no network, no token and no bucket.

```bash
new-contributor-policy/tests/new-contributor-policy-test.sh
```

It exits 1 if anything failed. It needs `flock` for the local lock, which macOS does not ship.

## What it covers

The suite runs the whole script against a stub `gh`. The stub answers the list, the search and the
mutations from files in a scenario directory, and records each mutation. The harness is the shared
[`tests/test-lib.sh`](../../tests/test-lib.sh).

| Scenario                          | What it proves                                                                           |
| --------------------------------- | ---------------------------------------------------------------------------------------- |
| Size                              | 99 changed lines passes and 100 closes, with one comment that says how to reopen.        |
| Experienced author                | 5 merged PRs means no limits. 4 does not.                                                |
| Maintainers, bots, drafts, waived | None of them is closed, and none costs a search.                                         |
| Open-PR limit                     | The newest PRs over the limit close, and the count is fetched once for an author.        |
| Pages                             | Every page of the list is read.                                                          |
| Dry run                           | Nothing is closed or commented, and no lock is taken.                                    |
| Reopened PR                       | It closes again with no second comment. A new commit that still breaks a limit gets one. |
| Close cap                         | The run stops at `--max-closes` and says why.                                            |
| Failures                          | A permanent failure exits 1 and halts the run. A transient failure exits 0.              |
| Settings and startup              | A bad value is refused by name, and the shared startup checks run.                       |

The decision logic is in the script, so a change to a limit or to who is exempt belongs in this
suite. A change to logging, retries, state or the lock belongs in the suites for `lib/`, which are
copilot-review-bot's, because that is where those paths are covered.
