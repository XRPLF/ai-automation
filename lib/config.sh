# shellcheck shell=bash
# shellcheck disable=SC2034 # Every variable here is read by the files that source this one.
#
# config.sh - the settings every polling bot reads, each overridable by environment.
#
# Sourced, never executed. The caller sets TOOL_NAME first: it names the default state
# directory. A tool's own settings live in the tool.

# Local directory, or gs://bucket with an optional /prefix, and the root rather than
# the leaf: the repository being watched is appended to it as <owner>/<name>, so any
# number of single-repo processes can be pointed at one root without colliding. The
# prefix is optional and production omits it, so parse_state_dir has to join without
# leaving a '//'. See the state section further down. ${HOME}/.local/state is the XDG fallback for XDG_STATE_HOME,
# which is unset on a stock macOS or Debian shell; /tmp only when HOME is unset too.
STATE_DIR="${STATE_DIR:-${XDG_STATE_HOME:-${HOME:-/tmp}/.local/state}/${TOOL_NAME}}"

# Defaults to ${STATE_DIR}/<owner>/<name>/lock. Only used by a local state
# directory: a gs:// one locks with an object in the bucket instead.
LOCK_FILE="${LOCK_FILE:-}"

# How long a head-commit marker is kept. It only guards the window between
# filing a request and GitHub reporting it as pending, so anything older is
# dead weight.
MARKER_MAX_AGE_DAYS="${MARKER_MAX_AGE_DAYS:-90}"

# How long a lock may be held before another run treats it as abandoned and
# breaks it. Has to exceed the longest healthy run, and should not exceed it by
# much: a run killed by its platform (a Cloud Run task timeout, say) holds the
# lock for the remainder of this window, and every tick in that window is lost.
LOCK_TTL_MINUTES="${LOCK_TTL_MINUTES:-30}"

# Heartbeat interval, in PRs, for non-verbose runs. 0 disables it. Verbose runs
# log every PR anyway and skip this.
PROGRESS_EVERY="${PROGRESS_EVERY:-25}"

# How many open PRs this repository is expected to have. Nothing here enforces it: the run
# reads however many there are. It exists so a run can say when the deployment's own
# assumption has gone stale, because that assumption is what deploy/rate-budget.sh charges
# the GraphQL quota at, and a repository that has grown past it spends more than the fleet
# was budgeted for. Nothing else compares the two - the declared figure lives in jobs.json,
# which the bot never reads, and the true count is only known here.
#
# Empty disables the check, which is what a local run gets. 0 is a real value meaning "warn
# about any open PR at all", so it cannot be the "unset" marker.
EXPECTED_OPEN_PRS="${EXPECTED_OPEN_PRS:-}"

# json (one object per line, for Cloud Logging and friends) or text (logfmt).
LOG_FORMAT="${LOG_FORMAT:-json}"

# Consecutive transient request failures before this run stops making requests
# altogether and leaves the rest to the next one. If GitHub is having a bad
# minute there is no point walking the remaining PRs one 502 at a time.
MAX_CONSECUTIVE_TRANSIENT="${MAX_CONSECUTIVE_TRANSIENT:-3}"

# The same guard for permanent failures. A permanent error on a review request is
# almost always repo-wide - the account lost Triage, Copilot has no seat, or
# ${REVIEWER} no longer resolves - so after a couple of them there is nothing to learn
# from trying the rest of the PRs one refusal at a time. 2 is enough to tell a
# repo-wide fact from a per-PR one.
MAX_CONSECUTIVE_PERMANENT="${MAX_CONSECUTIVE_PERMANENT:-2}"

# Consecutive read failures before the sweep is abandoned. Without this a
# degraded GitHub costs three attempts and nine seconds of sleeping per PR,
# which on a busy repo exceeds any sane task timeout.
MAX_CONSECUTIVE_READ_FAILURES="${MAX_CONSECUTIVE_READ_FAILURES:-3}"

# Wall-clock budget for the whole run, in seconds. Checked between PRs so the
# run stops on its own terms rather than being killed by the platform, which
# would cost the lock as well as the cycle. Keep it below the task timeout. 0
# disables it.
RUN_DEADLINE_SECONDS="${RUN_DEADLINE_SECONDS:-900}"

# Timeout for a single gh invocation. gh has no request timeout of its own, so a
# connected socket that stops sending bytes would otherwise stall the run until
# the platform kills it.
GH_TIMEOUT="${GH_TIMEOUT:-60}"

# Attempts per read, and the linear backoff base in seconds: attempt 1 waits
# 1x, attempt 2 waits 2x. Tunable because the resulting cost is what
# MAX_CONSECUTIVE_READ_FAILURES exists to bound, and because the test suites can
# then exercise the retry path without paying for it in wall clock.
GH_MAX_ATTEMPTS="${GH_MAX_ATTEMPTS:-3}"
GH_RETRY_BASE_SECONDS="${GH_RETRY_BASE_SECONDS:-3}"

# Per-call timeouts for Cloud Storage and for the metadata server. Both are
# lowered to CLEANUP_HTTP_TIMEOUT once the exit trap is running, because a
# platform that is shutting the run down gives it only a few seconds and the work
# has to fit inside that rather than inside these.
GCS_HTTP_TIMEOUT="${GCS_HTTP_TIMEOUT:-60}"
GCS_TOKEN_TIMEOUT="${GCS_TOKEN_TIMEOUT:-10}"
CLEANUP_HTTP_TIMEOUT="${CLEANUP_HTTP_TIMEOUT:-3}"

# Attempts per Cloud Storage call. Every call the bot makes is idempotent - an
# upload names its object, a delete carries a precondition - so a retry cannot
# duplicate a side effect. Without this a single 503 lost a whole run's markers.
GCS_MAX_ATTEMPTS="${GCS_MAX_ATTEMPTS:-3}"
# The linear backoff base in seconds, applied the same way GH_RETRY_BASE_SECONDS is:
# attempt 1 waits 1x and attempt 2 waits 2x, so the default costs 6s across the three
# attempts above. Tunable for the same reason as its GitHub counterpart - the suites
# exercise the retry path without paying for it in wall clock, since they assert that
# the retry happened and never on how long it waited. 0 retries immediately.
GCS_RETRY_BASE_SECONDS="${GCS_RETRY_BASE_SECONDS:-2}"

# Whether a transient failure should make the run exit non-zero. It is a warning
# by default: the retry is the remedy, and a job that fails every time GitHub
# hiccups trains people to ignore it. Set true if your alerting wants to know.
TRANSIENT_FAILURES_ARE_ERRORS="${TRANSIENT_FAILURES_ARE_ERRORS:-false}"

SLEEP_BETWEEN_MUTATIONS="${SLEEP_BETWEEN_MUTATIONS:-1}"

# What one run knows about itself.
# The one repository this process watches, from --repo or ${REPO}. Last wins, like
# every other setting here. Main splits it into the two halves below, which is what
# everything downstream wants.
repo=""
owner=""
name=""
dry_run=false
verbose=false
exit_status=0
transients=0
consecutive_transients=0
consecutive_permanents=0
consecutive_read_failures=0
stop_scanning=false
deadline_hit=false
viewer=""
