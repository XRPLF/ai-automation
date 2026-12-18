# lib

For the developer who writes or changes a polling bot. It covers what the shared runtime holds, the
settings it reads, and the hooks a bot may define.

Every bot here runs the same way. It checks a repository once, takes a lock, reads GitHub, acts,
and stores a small amount of state. The code for that is in this directory. Each file is sourced,
never executed, and a bot sources them in the order below.

| File           | What it holds                                                                                                       |
| -------------- | ------------------------------------------------------------------------------------------------------------------- |
| `preamble.sh`  | The bash 4.4 check, run before anything else is sourced, and `unset GH_DEBUG`.                                      |
| `config.sh`    | The settings every bot reads, with their defaults: state, locks, retries, timeouts, the run deadline.               |
| `log.sh`       | `emit`, which writes one JSON or logfmt event per line, and `die` and `usage`.                                      |
| `validate.sh`  | `need_value`, the `require_*` checks, and `validate_common_config`.                                                 |
| `gh.sh`        | `gql` and `gql_mutate`: `gh` with a timeout, a retry for reads, and failure classification. Also `diagnose_access`. |
| `state.sh`     | The state object, in a local directory or in Cloud Storage. It also holds the lock and the head-commit markers.     |
| `preflight.sh` | `require_binaries`, which checks the prerequisites, and date arithmetic that works on GNU and BSD `date`.           |
| `run.sh`       | `bot_start`, which does everything up to the first read, and the exit and signal traps.                             |

## What a bot does

1. Set `TOOL_NAME`, source `preamble.sh` and `config.sh`, then the other files.
2. Set its own settings, and its own `STATE_OBJECT`: the name of the object that holds its state.
3. Parse its options, then call `validate_common_config` and check its own settings.
4. Define the hooks it needs, and call `bot_start`. This resolves the repository, checks the
   prerequisites and the credentials, installs the traps, takes the lock, identifies the account,
   and loads the state.
5. Read GitHub, act, call `marker_write` for anything it must not repeat, then call `state_save`.

The two bots that exist are the examples: [copilot-review-bot](../copilot-review-bot/copilot-review-bot.sh)
and [new-contributor-policy](../new-contributor-policy/new-contributor-policy.sh).

## Hooks

`bot_start` calls each of these if the bot defines it.

| Hook             | When it runs                                          | Use                                                                       |
| ---------------- | ----------------------------------------------------- | ------------------------------------------------------------------------- |
| `bot_preflight`  | After the prerequisites are checked.                  | Checks that need `jq` or another program.                                 |
| `bot_after_lock` | After the lock is held, before the first GitHub call. | Work that must not run in two overlapping runs.                           |
| `abort_attrs`    | When a `run.aborted` event is written.                | Prints `key=value` lines for the event. It can read counters that change. |

## Globals

The files share global variables, as bash scripts do. A bot must set `TOOL_NAME` before it sources
`config.sh`. `config.sh` sets `repo`, `owner`, `name`, `dry_run`, `verbose`, `exit_status`, and the
other run state that `log.sh`, `gh.sh` and `state.sh` read. `emit` reads `ctx_repo` and `ctx_pr` and
adds them to each event.

State is a table of markers, `MARKER_HEAD` and `MARKER_AT`, keyed by `<owner>/<name>#<pr>`. A
marker holds one value for a PR and the time it was written. What the value means is the bot's own:
copilot-review-bot stores the head commit it requested a review for, and new-contributor-policy
stores the head commit and the limits it commented about.

## Changing this code

A change here reaches every bot. Run every suite before you push it. The Cloud Storage suite,
`copilot-review-bot/tests/copilot-review-bot-gcs-test.sh`, is the only test of the lock, and the
`e2e` suite is the only test of the startup order.
