# Deploying new-contributor-policy

For whoever turns this tool on. It runs the same way as copilot-review-bot: one Cloud Run job for
each watched repository, on a Cloud Scheduler tick. The runbook, the GCP setup and the alert filters
are in [copilot-review-bot/deploy/README.md](../../copilot-review-bot/deploy/README.md). The scripts
are in [../../deploy/](../../deploy/README.md).

## Files

| File        | Purpose                                                                                    |
| ----------- | ------------------------------------------------------------------------------------------ |
| `jobs.json` | The watched repositories and their schedules. `max_requests_per_run` is the cap on closes. |
| `tool.conf` | The state prefix, the quota costs, and the `MAX_CLOSES_PER_RUN` environment variable.      |

## What differs from copilot-review-bot

* **State has a prefix.** The lock and the comment markers are under
  `gs://<bucket>/new-contributor-policy/<owner>/<name>/`. Both tools use the same bucket and watch
  `XRPLF/xrpld`. Without the prefix they would share one lock object, and each would skip the
  other's runs.
* **It spends little quota.** The list has everything it needs, so there is no per-PR query. The
  costs in `tool.conf` are upper bounds that nobody has measured. With one job on `XRPLF/xrpld`,
  `deploy/fleet-budget.sh` charges 141 points an hour. Measure them with `rateLimit { cost }`.
* **It starts in dry-run mode.** The first job has `"dry_run": true`.
* **It needs more access.** The token must close PRs. See [the README](../README.md#token-permissions).

## Turn it on

1. Merge. The job deploys in dry-run mode.
2. Create the `policy-exempt` label in the repository.
3. Read the `pr.would_close` events for a few days:

   ```bash
   gcloud logging read 'jsonPayload.event="pr.would_close"' --limit 50 \
       --format 'value(jsonPayload.repo, jsonPayload.pr, jsonPayload.reasons)'
   ```

4. Set `"dry_run": false` in `jobs.json` and merge. The next tick closes PRs.

To stop it, set `"dry_run": true` again. A PR that it closed stays closed until its author reopens
it or a maintainer does.
