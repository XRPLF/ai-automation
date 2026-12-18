# ai-automation

A collection of AI automation tools for the XRP Ledger Foundation. Start here, then follow the link
for the tool you need.

## Layout

**One directory per tool, holding everything that tool owns**: the application, its tests, and how
it is deployed. Only repository-wide concerns live at the root: the lint configuration, the
pre-commit hooks, `.github/workflows/`, which GitHub requires there, and the code the tools share.
The shared code is `lib/` for the runtime, `deploy/` for the image and the deploy scripts, and
`tests/` for the harness and the suites that cover them.

```text
.
├── README.md                             You are here.
├── CONTRIBUTING.md                       Hooks, branches, and adding a tool.
├── .github/workflows/                    One workflow per tool, the shared image workflow, linting.
├── lib/                                  The runtime every polling bot shares.
├── deploy/                               The image and deploy scripts every tool shares.
├── tests/                                The harness and the suites for what is shared.
└── [tool-name]/                          One tool, one directory.
    ├── README.md                         What the bot does and how to configure it.
    ├── [tool-name].sh                    The whole application.
    ├── deploy/README.md                  How it runs in production, and who may change it.
    └── tests/README.md                   How to verify a change, and how to debug one.
```

A tool is therefore added, read, or removed in one place. Nothing at the root has to be edited to
keep up with it.

## Tools

| Tool                   | What it does                                                                                                                                                                                                                                                                                                                                | Read next                                                            |
| ---------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------- |
| copilot-review-bot     | Uses the `@xrplf-bot` account to request a GitHub Copilot review on a PR, but only when one is due. It waits for Copilot's earlier review threads to be resolved, and for a commit that is demonstrably new work. It runs as one Cloud Run job per watched repository, polling periodically, and keeps its state in a Cloud Storage bucket. | [copilot-review-bot/README.md](copilot-review-bot/README.md)         |
| new-contributor-policy | Closes open PRs from new contributors (fewer than 5 merged PRs) that change 100 lines or more, or that go over 3 open PRs. A maintainer waives it with the `policy-exempt` label. It comments once, and an author can reopen the PR after a fix. It runs as one Cloud Run job per watched repository, in dry-run mode until you turn it on. | [new-contributor-policy/README.md](new-contributor-policy/README.md) |

## Where to start

Each document has one reader. Find yourself here rather than reading all five.

| You are                             | Read                                                                                                                                             |
| ----------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| Changing what a bot decides         | the tool's README, then its `tests/README.md`                                                                                                    |
| Setting up accounts and permissions | [Set it up from scratch](copilot-review-bot/deploy/README.md#set-it-up-from-scratch), which orders the eight steps and links to each one         |
| On call for a tick that failed      | [the runbook](copilot-review-bot/deploy/README.md#runbook), then [what it logs](copilot-review-bot/README.md#what-it-logs)                       |
| Adding a watched repository         | [Add or change a watched repository](copilot-review-bot/deploy/README.md#add-or-change-a-watched-repository). One `jobs.json` entry and a merge. |
| New to the repository               | [CONTRIBUTING.md](CONTRIBUTING.md), then this page's layout section above                                                                        |

## How a change reaches production

```mermaid
flowchart LR
    dev[Push a branch] --> pr[Pull request]
    pr --> pc[pre-commit.yml:<br/>markdownlint, shfmt, shellcheck]
    pr --> test[tool workflow:<br/>suites, jobs.json schema,<br/>fleet rate budget]
    test --> smoke[reusable-tool.yml:<br/>image smoke test]
    smoke --> merge{Merged to main?}
    merge -- no --> stop[Nothing else runs]
    merge -- yes --> ship[ship:<br/>build the image, push it,<br/>publish the digest]
    ship --> deploy[deploy:<br/>one leg per jobs.json entry]
    deploy --> gcp[execute:<br/>Cloud Run job and its<br/>Cloud Scheduler tick]
```

One workflow per tool, named after it, so the list stays readable as more tools land here:

* **`pre-commit.yml`** runs the same hooks a developer runs locally, over everything. It is
  repository-wide rather than tied to one tool, so it carries no prefix, and it means CI and a
  developer's own hooks cannot drift apart. See
  [CONTRIBUTING.md](CONTRIBUTING.md#install-the-hooks).
* **`copilot-review-bot.yml`** and **`new-contributor-policy.yml`** are each tool's pipeline. The
  `test` job runs that tool's suites and the shared deploy suites on every event that touches the
  tool or anything shared, validates every tool's `deploy/jobs.json`, and checks that all the tools
  together fit in GitHub's hourly API quota. The `image` job then calls the shared workflow below.
* **`reusable-tool.yml`** is the image and deployment half, the same for every tool, in three jobs:
  * `smoke` builds the image and checks it on every event: it carries this commit's code, every
    program it needs runs, and it refuses to run without credentials.
  * `ship` runs only on a push to `main`, and only if the tests passed. It builds the runtime image
    with the bot inside it, pushes it, and publishes the image digest for `deploy` to pin to.
  * `deploy` fans out over the tool's `deploy/jobs.json`, one leg per watched repository, and
    reconciles each Cloud Run job and its schedule to match that file.

Each tool workflow triggers on its own directory and on the shared directories, so a change to
`lib/` tests and redeploys every tool it can break.

A pull request therefore gets the tests and nothing else. Nothing that changes production can run
from one.

The image is the unit of deployment, and [How a change reaches
production](copilot-review-bot/deploy/README.md#how-a-change-reaches-production) explains what that
buys. Adding a repository is an entry in that tool's `deploy/jobs.json` and a merge.

## Working in this repository

[CONTRIBUTING.md](CONTRIBUTING.md) covers the pre-commit hooks, the branch and commit conventions,
and the checklist for adding a new tool. Install the hooks before your first commit.
