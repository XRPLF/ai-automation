# deploy

For whoever builds the image or changes how jobs are deployed. It covers the scripts and the image
that every tool shares. The runbook, the GCP setup, and the alert filters are in
[copilot-review-bot/deploy/README.md](../copilot-review-bot/deploy/README.md). They apply to every
tool here, and each tool's own `deploy/README.md` says where it differs.

| File              | Purpose                                                                                                      |
| ----------------- | ------------------------------------------------------------------------------------------------------------ |
| `Dockerfile`      | The runtime image. The `TOOL` build argument names the bot that goes in, next to the shared `lib/`.          |
| `entrypoint.sh`   | Maps the job's environment onto the bot's flags, and passes `--args` through. It finds the bot from `TOOL`.  |
| `deploy-job.sh`   | Reconciles one Cloud Run job and its tick with a tool's `jobs.json`. Idempotent.                             |
| `rate-budget.sh`  | Validates one tool's `jobs.json` and refuses a fleet that cannot fit the API quota.                          |
| `fleet-budget.sh` | Runs `rate-budget.sh` for every tool and checks the sum, because the quota is per account.                   |
| `job-config.sh`   | Derives the job name and the tick cron from an entry. Sourced by the scripts above, so they cannot disagree. |

## What a tool provides

Each tool has a `deploy/` directory with two files that these scripts read.

* `jobs.json` lists the watched repositories and their schedules. The checks in `rate-budget.sh`
  apply to it.
* `tool.conf` holds what differs between tools. `STATE_PREFIX` is where its state lives under the
  bucket root. `POINTS_*` are what its calls cost against the quota. `tool_env_vars` prints the
  environment variables only that tool reads.

`deploy-job.sh <tool> <owner/name>` deploys one job. It sets `TOOL` in the job's environment, and the
entrypoint uses it to find `/app/<tool>/<tool>.sh`.

## Build the image

Build from the repository root. The root `.dockerignore` lists the files the build may read, so a
new tool adds its script there.

```bash
docker build -f deploy/Dockerfile --build-arg TOOL=new-contributor-policy -t new-contributor-policy .
```

## The shared quota

All the tools run as the same GitHub account, so they share one limit of 5,000 GraphQL points an
hour. `fleet-budget.sh` is the check that matters. It sums every tool, and it fails the build above
the quota. Run it after you add a repository or lengthen a schedule:

```bash
deploy/fleet-budget.sh
```
