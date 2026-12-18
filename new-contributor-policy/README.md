# new-contributor-policy

For the developer who maintains this tool, or has to explain why it closed a PR. It covers the
rules, the settings, what it logs, and how to run it.

How to test a change is in [tests/README.md](tests/README.md). How it runs in production is in
[deploy/README.md](deploy/README.md). The runtime it shares with copilot-review-bot is in
[../lib/README.md](../lib/README.md).

## What it does

New contributors send large first PRs, and reviewers cannot absorb them. This tool polls the open
PRs of one repository and closes a PR from a new contributor that breaks a limit. It comments once
and says how to fix the problem. The author can reopen the PR when it meets the limits.

A new contributor is an author with fewer than `MERGED_PRS_TO_GRADUATE` merged PRs in the
repository. The limits are:

| Limit                  | Setting                  | Default | Effect                                            |
| ---------------------- | ------------------------ | ------- | ------------------------------------------------- |
| Changed lines          | `MAX_CHANGED_LINES`      | 100     | A PR that changes this many lines or more closes. |
| Open PRs               | `MAX_OPEN_PRS`           | 3       | The author's newest PRs over this number close.   |
| Merged PRs to graduate | `MERGED_PRS_TO_GRADUATE` | 5       | An author with this many has no limits.           |

Changed lines are additions plus deletions, and they include tests and generated files. The size
limit also keeps new contributors from sending a feature amendment, because an amendment does not
fit in it. The tool has no separate check for amendments.

## Which PRs it leaves alone

* A draft. The check runs when the author marks it ready.
* A PR from a bot account.
* A PR from an author with a role in the organization or write access to the repository. GitHub
  reports this as `OWNER`, `MEMBER` or `COLLABORATOR`.
* A PR with the `policy-exempt` label. A maintainer adds it to waive the limits for one PR.
* A PR from an author who has graduated.

## The decision

```mermaid
flowchart TD
    list[list open PRs] --> skip{draft, bot, maintainer,<br/>or policy-exempt?}
    skip -- yes --> leave[leave alone]
    skip -- no --> limit{over a limit?}
    limit -- no --> leave
    limit -- yes --> count[count the author's merged PRs]
    count --> grad{5 or more?}
    grad -- yes --> leave
    grad -- no --> seen{already commented for<br/>this commit and these limits?}
    seen -- no --> comment[comment]
    seen -- yes --> close
    comment --> close[close]
```

The list holds everything the rules need, so a run costs one GraphQL call for each 100 open PRs.
The count of merged PRs is a search, and it runs only for an author who is over a limit. The result
is kept for the rest of the run.

## Comments and reopening

The comment says which limits the PR broke and what to change for each. It never discourages the
author. The tool keeps a marker for each PR it commented on: the head commit and the limits. A PR
that an author reopens without a change is closed again with no second comment. A PR with a new
commit that still breaks a limit gets a new comment.

A PR that an author reopens after a fix shows up in the next list and passes the check. A tick is
about 20 minutes, so a reopened PR stays open until the next tick. Not checked: whether GitHub
lets an author reopen a PR that someone else closed. Check this before you tell authors they can.
GitHub may refuse after a force-push.

## Dry run

A dry run reports what it would close with `pr.would_close`, changes nothing, and takes no lock.
The deployed job starts with `"dry_run": true` in
[`deploy/jobs.json`](deploy/jobs.json), so compare its log with what you expect, and then turn it
off.

## Run it

```bash
export GH_TOKEN=...   # a token that can comment on and close PRs
new-contributor-policy/new-contributor-policy.sh --repo XRPLF/xrpld --dry-run --verbose --log-format text
```

`--help` lists the options. The exit status is 0 when nothing failed, 1 when something that should
have happened did not, and 2 for a fatal error or a bad option.

## Settings

Each one is an environment variable. The settings in `lib/config.sh` also apply: the lock, retries,
timeouts, and the run deadline.

| Variable                 | Default         | Meaning                                                   |
| ------------------------ | --------------- | --------------------------------------------------------- |
| `MERGED_PRS_TO_GRADUATE` | `5`             | Merged PRs after which an author has no limits.           |
| `MAX_CHANGED_LINES`      | `100`           | A new contributor's PR must change fewer lines than this. |
| `MAX_OPEN_PRS`           | `3`             | Open PRs a new contributor may have.                      |
| `EXEMPT_LABEL`           | `policy-exempt` | The label that waives the limits.                         |
| `MAX_CLOSES_PER_RUN`     | `10`            | Closes in one run. The rest wait for the next run.        |
| `CONTRIBUTING_URL`       | the repo's file | Where the comment sends authors.                          |

## What it logs

One JSON object per line. `--log-format text` writes logfmt.

| Event                         | Level   | Meaning                                                        |
| ----------------------------- | ------- | -------------------------------------------------------------- |
| `run.start`                   | INFO    | The settings of the run.                                       |
| `repo.start`                  | INFO    | How many open PRs there are.                                   |
| `repo.more_prs_than_expected` | WARNING | There are more open PRs than the quota was budgeted for.       |
| `pr.closed`                   | INFO    | A PR was commented on and closed. It carries the reasons.      |
| `pr.would_close`              | INFO    | The same, in a dry run.                                        |
| `pr.skipped`                  | DEBUG   | A PR was left alone, and why. Only with `--verbose`.           |
| `pr.close_failed`             | ERROR   | The comment or the close failed. It carries the failure class. |
| `pr.read_failed`              | ERROR   | The count of merged PRs could not be read.                     |
| `run.close_cap`               | WARNING | The run reached `MAX_CLOSES_PER_RUN`.                          |
| `run.halted`                  | ERROR   | The run stopped after repeated permanent failures.             |
| `repo.list_failed`            | ERROR   | The open PRs could not be listed.                              |
| `run.done`                    | INFO    | The totals. ERROR when the exit status is not 0.               |

The startup, state, lock and abort events are the shared ones. They are the same as
[copilot-review-bot's](../copilot-review-bot/README.md#what-it-logs).

## Token permissions

The token needs to read the repository, and to comment on and close its pull requests. A
fine-grained token needs `Pull requests: write`. Not checked: what access the
`@xrplf-bot` account has on `XRPLF/xrpld`.
