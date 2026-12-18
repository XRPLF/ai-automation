# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154 # Globals are shared with config.sh and the sourcing bot.
#
# state.sh - run state and locking, on a local directory or in Cloud Storage.
#
# Sourced, never executed. Shared by every polling bot in this repository.

# ---------------------------------------------------------------------------
# State: a local directory, or a Cloud Storage bucket
# ---------------------------------------------------------------------------
# One thing has to survive between runs:
#
#   the state object   { "<owner>/<name>#<pr>": {head, at} } - the head commit
#                    each review request was filed for, so a second request is
#                    not filed in the window before GitHub reports the first
#                    one as pending.
#
# Cloud Run gives each execution a fresh, empty filesystem, so a local
# STATE_DIR there is the same as having no state at all: every marker is lost.
# Setting STATE_DIR to gs://bucket/prefix keeps the object in Cloud Storage
# instead.
#
# One object, so a run costs one GET at startup and one PUT at the end rather than
# a few hundred GETs.
#
# Local state still uses flock. Cloud Storage state takes a lock object with an
# if-generation-match precondition, which is the only kind of mutual exclusion
# that means anything between two Cloud Run executions.
STATE_IS_GCS=false
GCS_BUCKET=""
GCS_PREFIX=""
STATE_LOCAL=""
MARKER_FILE=""

declare -A MARKER_HEAD=()
declare -A MARKER_AT=()
# Keys this run wrote. If another run wins the race to publish, only these are
# overlaid onto its version, so its markers survive and ours are not lost either.
declare -A MARKER_WROTE=()
# Generation of the state object as this run read it, so the write can be made
# conditional. Empty means it could not be determined; 0 means "did not exist".
MARKER_GENERATION=""
state_dirty=false
state_loaded=false
# Set when the state object exists but could not be read. The in-memory table is
# then empty for a reason that is not "there are no markers", so publishing it
# would destroy every stored marker.
markers_unread=false

# Named once, because this expression appeared byte-identical on two events and a
# third would have been a coin toss which spelling it used.
state_backend_name() {
    if [[ "${STATE_IS_GCS}" == true ]]; then printf gcs; else printf local; fi
}

# STATE_DIR is a root shared by every process, and the repository being watched is
# what namespaces it: both the lock and the state object land under <owner>/<name>. That
# is what lets a fleet of single-repo jobs be pointed at one bucket with nothing
# hand-chosen per job to keep unique. On the gs:// side the nesting is done once here,
# on GCS_PREFIX, because gcs_object() is the single place a bare object name becomes a
# full path, so both objects inherit it.
parse_state_dir() { # <owner> <name>
    if [[ "${STATE_DIR}" != gs://* ]]; then
        STATE_IS_GCS=false
        STATE_LOCAL="${STATE_DIR}/$1/$2"
        [[ -z "${LOCK_FILE}" ]] && LOCK_FILE="${STATE_LOCAL}/lock"
        return 0
    fi
    local rest="${STATE_DIR#gs://}"
    GCS_BUCKET="${rest%%/*}"
    if [[ "${rest}" == */* ]]; then
        GCS_PREFIX="${rest#*/}"
        GCS_PREFIX="${GCS_PREFIX%/}"
    fi
    if [[ -z "${GCS_BUCKET}" ]]; then
        emit ERROR run.fatal \
            "STATE_DIR looks like a Cloud Storage URL but names no bucket: '${STATE_DIR}'" \
            reason=bad_state_dir given="${STATE_DIR}"
        exit 2
    fi
    GCS_PREFIX="${GCS_PREFIX:+${GCS_PREFIX}/}$1/$2"
    STATE_IS_GCS=true
}

# Survivable rather than fatal, so it warns and carries on - but on every run,
# until somebody points STATE_DIR at a bucket.
warn_if_state_is_ephemeral() {
    [[ "${STATE_IS_GCS}" == true ]] && return 0
    [[ -n "${CLOUD_RUN_EXECUTION:-}${K_SERVICE:-}" ]] || return 0
    emit WARNING state.ephemeral \
        "STATE_DIR is a local path on a platform that does not keep one between executions, so no state survives this run and a review request can be filed twice for the same commit. Set STATE_DIR to gs://bucket/prefix." \
        state_dir="${STATE_DIR}" remedy=use_gcs_state_dir
    return 0
}

# Overridable only so the gs:// path can be driven against a stub in the test
# suite. Nothing in production sets it.
GCS_API_ROOT="${GCS_API_ROOT:-https://storage.googleapis.com}"

url_encode() { jq -rn --arg s "$1" '$s|@uri'; }

gcs_object() { # <name>
    printf '%s' "${GCS_PREFIX:+${GCS_PREFIX}/}$1"
}

gcs_url_object() { # <name>
    printf '%s/storage/v1/b/%s/o/%s' "${GCS_API_ROOT}" \
        "$(url_encode "${GCS_BUCKET}")" "$(url_encode "$(gcs_object "$1")")"
}

gcs_url_upload() { # <name>
    printf '%s/upload/storage/v1/b/%s/o?uploadType=media&name=%s' "${GCS_API_ROOT}" \
        "$(url_encode "${GCS_BUCKET}")" "$(url_encode "$(gcs_object "$1")")"
}

# Metadata-server identity. On Cloud Run this is the job's own service account,
# so there is no key file and nothing to rotate: whatever IAM that account has
# on the bucket is what applies.
#
# GOOGLE_OAUTH_ACCESS_TOKEN is the only other source, and it has to be supplied
# deliberately. There is no fall back to `gcloud auth print-access-token`: that
# would make a laptop run against a gs:// STATE_DIR authenticate as whoever is
# logged in, and a non-dry-run laptop run against the production prefix would
# take, and on release delete, the lock the scheduled job relies on. A --dry-run
# takes no lock at all (see acquire_lock), so this risk is specific to a real
# run pointed at the wrong prefix.
#
# The base URL is overridable for the same reason GCS_API_ROOT is: this is the
# only way the bot gets a token in production, so the test suite has to be able
# to point it at a stub. Nothing in production sets it.
metadata_url="${GCS_METADATA_ROOT:-http://metadata.google.internal}/computeMetadata/v1/instance/service-accounts/default"

gcs_token() {
    if [[ -n "${GOOGLE_OAUTH_ACCESS_TOKEN:-}" ]]; then
        printf '%s' "${GOOGLE_OAUTH_ACCESS_TOKEN}"
        return 0
    fi
    local body tok=""
    body="$(curl -sS -m "${GCS_TOKEN_TIMEOUT}" -H 'Metadata-Flavor: Google' \
        "${metadata_url}/token" 2>/dev/null || true)"
    [[ -n "${body}" ]] && tok="$(jq -r '.access_token // empty' <<<"${body}" 2>/dev/null || true)"
    [[ -z "${tok}" ]] && return 1
    printf '%s' "${tok}"
}

# Only consulted to make a permission error name the account that was denied.
gcs_service_account() {
    if [[ -n "${GOOGLE_SERVICE_ACCOUNT:-}" ]]; then
        printf '%s' "${GOOGLE_SERVICE_ACCOUNT}"
        return 0
    fi
    curl -sS -m 5 -H 'Metadata-Flavor: Google' "${metadata_url}/email" 2>/dev/null || true
}

# The token goes in a file rather than on a command line, so it never appears
# in the process table. Refreshed rather than cached, because the final state
# write happens at the end of a run that may have taken a while.
GCS_AUTH_FILE=""
gcs_auth_refresh() {
    local tok
    tok="$(gcs_token)" || {
        emit ERROR gcs.no_token \
            "could not get a Google access token from the metadata server; is this running on Google Cloud with a service account attached?" \
            reason=no_metadata_token
        return 1
    }
    GCS_AUTH_FILE="${TMPDIR_RUN}/gcs-auth"
    (
        umask 077
        printf 'Authorization: Bearer %s\n' "${tok}" >"${GCS_AUTH_FILE}"
    )
}

# One HTTP call, retried on the statuses that mean "ask again". Sets GCS_STATUS
# and leaves the response body in GCS_BODY_FILE and the headers in
# GCS_HEADER_FILE. Must not be called inside $( ), or the assignments are lost.
GCS_STATUS=""
GCS_BODY_FILE=""
GCS_HEADER_FILE=""

# A connection failure, a throttle or a server fault. Anything else is an answer,
# including 404 and 412, which callers here treat as meaningful rather than as
# errors to paper over.
gcs_status_retryable() {
    case "${GCS_STATUS}" in
        000 | 429 | 5??) return 0 ;;
        *) return 1 ;;
    esac
}

gcs_curl() { # <method> <url> [curl args...]
    local method="$1" url="$2"
    shift 2
    local attempt=1
    GCS_BODY_FILE="${TMPDIR_RUN}/gcs-body"
    GCS_HEADER_FILE="${TMPDIR_RUN}/gcs-headers"
    while :; do
        # curl writes %{http_code} even when it fails, so the status comes from -w
        # alone. A fallback appended to this command concatenates onto it rather
        # than replacing it, and "000000" then reaches the operator as the status.
        GCS_STATUS="$(curl -sS -m "${GCS_HTTP_TIMEOUT}" -o "${GCS_BODY_FILE}" \
            -D "${GCS_HEADER_FILE}" -w '%{http_code}' -X "${method}" \
            -H "@${GCS_AUTH_FILE}" "$@" "${url}" 2>/dev/null)" || true
        [[ -n "${GCS_STATUS}" ]] || GCS_STATUS=000
        [[ "${GCS_STATUS}" == 2* ]] && return 0
        if ((attempt >= GCS_MAX_ATTEMPTS)) || ! gcs_status_retryable; then
            return 1
        fi
        emit DEBUG gcs.retry "retrying a Cloud Storage call" \
            method="${method}" http_status="${GCS_STATUS}" attempt#="${attempt}"
        ((GCS_RETRY_BASE_SECONDS > 0)) && sleep $((attempt * GCS_RETRY_BASE_SECONDS))
        attempt=$((attempt + 1))
    done
}

# The generation of whatever the last call touched. An upload answers with the
# object resource, so the body carries it; a media download does not, so the
# x-goog-generation header is the fallback. Empty means it could not be learned,
# which callers treat as "write unconditionally" rather than guessing.
gcs_response_generation() {
    local gen=""
    [[ -s "${GCS_BODY_FILE}" ]] &&
        gen="$(jq -r '.generation // empty' "${GCS_BODY_FILE}" 2>/dev/null || true)"
    if [[ -z "${gen}" && -s "${GCS_HEADER_FILE}" ]]; then
        gen="$(tr -d '\r' <"${GCS_HEADER_FILE}" |
            sed -n 's/^[Xx]-[Gg]oog-[Gg]eneration:[[:space:]]*//p' | tail -1)"
    fi
    printf '%s' "${gen}"
}

# The message GCS puts in its error body, which says far more than the status.
gcs_error_detail() {
    [[ -s "${GCS_BODY_FILE}" ]] || return 0
    jq -r '.error.message // empty' "${GCS_BODY_FILE}" 2>/dev/null |
        head -1 || true
}

# ---------------------------------------------------------------------------
# Locking
# ---------------------------------------------------------------------------
# A run that overlaps its predecessor would decide on stale state and, with
# shared state, silently drop the other run's markers when it writes.
lock_acquired=false
LOCK_GENERATION=""
LOCK_HOLDER=""

lock_holder_name() {
    if [[ -n "${CLOUD_RUN_EXECUTION:-}" ]]; then
        printf '%s/task-%s' "${CLOUD_RUN_EXECUTION}" "${CLOUD_RUN_TASK_INDEX:-0}"
    else
        printf '%s/pid-%s' "${HOSTNAME:-$(uname -n 2>/dev/null || echo host)}" "$$"
    fi
}

# Rejected with 412 when the object already exists, which is what makes this a
# mutex rather than a hint. A lock older than LOCK_TTL_MINUTES is broken, so a
# killed run cannot wedge the schedule forever; the break itself is conditional
# on the generation it read, so two runs racing to break cannot both win.
#
# The 412 path reads the object before deciding, because a create whose response was
# lost - a 503 after the write landed, a dropped connection - retries into its own
# object and gets 412. Read as somebody else's lock, that makes the run skip itself
# and leave a lock nobody releases until the TTL.
#
# One `?alt=media` GET answers all three questions, which is why there is no second
# request here to fail on its own: the body is the JSON this function wrote, so it
# carries both the holder and the start time, and the generation comes back as the
# x-goog-generation header. The start time is preferred over the object's own
# timeCreated for exactly that reason - it is in the half of the response that cannot
# go missing.
#
# 0 acquired, 1 held by a live run (skip this run, not an error), 2 the bucket is
# unusable and the run cannot continue.
gcs_lock_acquire() {
    local body="${TMPDIR_RUN}/lock-body" attempt=1 gen="" cutoff="" held_by="" \
        started="" url=""
    LOCK_HOLDER="$(lock_holder_name)"
    jq -n --arg holder "${LOCK_HOLDER}" --arg at "$(timestamp_now)" \
        '{holder: $holder, started_at: $at}' >"${body}"

    while :; do
        if gcs_curl POST "$(gcs_url_upload lock)&ifGenerationMatch=0" \
            -H 'Content-Type: application/json' --data-binary "@${body}"; then
            LOCK_GENERATION="$(gcs_response_generation)"
            lock_acquired=true
            emit DEBUG lock.acquired "took the lock" \
                holder="${LOCK_HOLDER}" generation="${LOCK_GENERATION}"
            return 0
        fi

        if [[ "${GCS_STATUS}" != 412 ]]; then
            emit ERROR run.fatal \
                "cannot write to the state bucket: HTTP ${GCS_STATUS}. $(gcs_error_detail)" \
                reason=state_bucket_unusable bucket="${GCS_BUCKET}" \
                http_status="${GCS_STATUS}" \
                service_account="$(gcs_service_account)" \
                remedy=grant_storage_objectAdmin
            return 2
        fi

        if ! gcs_curl GET "$(gcs_url_object lock)?alt=media"; then
            # Released between the 412 and this read, so there is a lock to take.
            if [[ "${GCS_STATUS}" == 404 ]] && ((attempt < 2)); then
                attempt=2
                continue
            fi
            emit INFO run.skipped "the lock is held and could not be read; exiting" \
                reason=locked http_status="${GCS_STATUS}"
            return 1
        fi
        held_by="$(jq -r '.holder // empty' "${GCS_BODY_FILE}" 2>/dev/null || true)"
        started="$(jq -r '.started_at // empty' "${GCS_BODY_FILE}" 2>/dev/null || true)"
        gen="$(gcs_response_generation)"

        # Ours already? The create landed and its response did not come back.
        # Adopt rather than treat it as a competitor. An unknown generation is not a
        # reason to refuse: gcs_lock_release deletes unconditionally rather than
        # leaving the mutex held, so adopting is always safe.
        if [[ -n "${held_by}" && "${held_by}" == "${LOCK_HOLDER}" ]]; then
            LOCK_GENERATION="${gen}"
            lock_acquired=true
            emit WARNING lock.adopted \
                "this run had already created the lock, so its create response was lost; adopting it rather than skipping the run" \
                holder="${LOCK_HOLDER}" generation="${gen}"
            return 0
        fi

        if ((attempt >= 2)); then
            emit INFO run.skipped \
                "another run took the lock while this one was breaking a stale one; exiting" \
                reason=locked
            return 1
        fi

        cutoff="$(date_minutes_ago "${LOCK_TTL_MINUTES}")"
        # Compared as strings at second resolution, which is all RFC 3339 in a fixed
        # zone needs. A body with no start time is broken rather than respected: it
        # cannot be aged, and respecting an unageable lock would wedge the schedule
        # permanently rather than for one TTL.
        if [[ -n "${started}" && "${started:0:19}" > "${cutoff:0:19}" ]]; then
            emit INFO run.skipped "another run holds the lock; exiting" \
                reason=locked held_since="${started}"
            return 1
        fi
        emit WARNING lock.broken \
            "breaking a lock held since ${started:-an unrecorded time}, which is outside the ${LOCK_TTL_MINUTES} minute limit; the run that took it is presumed dead" \
            held_since="${started}" holder="${held_by}" \
            ttl_minutes#="${LOCK_TTL_MINUTES}"
        url="$(gcs_url_object lock)"
        [[ -n "${gen}" ]] && url+="?ifGenerationMatch=${gen}"
        if ! gcs_curl DELETE "${url}"; then
            emit INFO run.skipped \
                "another run broke the stale lock first; exiting" \
                reason=locked http_status="${GCS_STATUS}"
            return 1
        fi
        attempt=2
    done
}

# Reached only from the exit trap, via release_lock.
# shellcheck disable=SC2329
gcs_lock_release() {
    [[ "${lock_acquired}" == true ]] || return 0
    gcs_auth_refresh || return 0
    local url
    url="$(gcs_url_object lock)"
    if [[ -n "${LOCK_GENERATION}" ]]; then
        url+="?ifGenerationMatch=${LOCK_GENERATION}"
    else
        # Unconditional, deliberately. This races a run that has already broken this
        # lock and taken its own, which costs that run its cycle. Returning without
        # deleting costs *every* run until the TTL expires, and does it silently. The
        # same trade is already made the same way in gcs_state_upload.
        emit WARNING lock.release_unconditional \
            "the lock generation was never learned, so the lock is being released without a precondition rather than left behind" \
            holder="${LOCK_HOLDER}"
    fi
    if ! gcs_curl DELETE "${url}"; then
        if [[ "${GCS_STATUS}" == 412 ]]; then
            # The lock this run held is gone and a newer one is in its place, so the
            # TTL it will expire under is not this run's.
            emit WARNING lock.release_failed \
                "the lock had already been broken by another run, so this run overran the ${LOCK_TTL_MINUTES} minute limit" \
                http_status#=412 ttl_minutes#="${LOCK_TTL_MINUTES}"
        else
            emit WARNING lock.release_failed \
                "could not release the lock: HTTP ${GCS_STATUS}. It expires after ${LOCK_TTL_MINUTES} minutes." \
                http_status="${GCS_STATUS}" ttl_minutes#="${LOCK_TTL_MINUTES}"
        fi
    fi
    lock_acquired=false
}

# flock is enough for a local state directory: everything that shares it also
# shares the kernel holding the lock.
# 0 acquired, 1 held by a live run (skip this run, not an error), 2 fatal.
flock_acquire() {
    # Both guarded, because a read-only or missing parent directory otherwise dies on
    # the redirect with a raw bash error on stderr, which is both unactionable and not
    # a JSON event. The redirection has to be on a group: `exec 9>f 2>/dev/null`
    # applies its redirections left to right and so fails before the second one is in
    # place.
    if ! mkdir -p "$(dirname "${LOCK_FILE}")" 2>/dev/null ||
        ! { exec 9>"${LOCK_FILE}"; } 2>/dev/null; then
        emit ERROR run.fatal \
            "cannot create the lock file, so this run cannot guarantee it is the only one; check that the state directory exists and is writable" \
            reason=lock_unwritable lock_file="${LOCK_FILE}"
        return 2
    fi
    local status=0
    flock -n 9 || status=$?
    case "${status}" in
        0)
            lock_acquired=true
            return 0
            ;;
        126 | 127)
            emit ERROR run.fatal \
                "flock could not be executed; refusing to run unlocked. Fix: $(install_hint flock)" \
                reason=flock_unusable lock_status#="${status}"
            return 2
            ;;
        *)
            emit INFO run.skipped "another instance is running; exiting" \
                reason=locked lock_status#="${status}"
            return 1
            ;;
    esac
}

# 0 acquired, 1 held by a live run (skip this run, not an error), 2 fatal. main
# decodes these three at the call site, so they have to mean the same thing in both
# backends.
#
# A dry run makes no mutation and writes no marker, which is everything the lock
# exists to protect (see state_save and the mutation helpers, all gated on
# dry_run the same way). Taking it anyway bought nothing and cost a real hazard:
# a --dry-run pointed at the production gs:// prefix took the lock the scheduled
# job needs and deleted it on release. Skipping it here removes that hazard.
acquire_lock() {
    if [[ "${dry_run}" == true ]]; then
        emit DEBUG lock.skipped \
            "a dry run makes no writes, so it takes no lock" \
            reason=dry_run
        return 0
    fi
    if [[ "${STATE_IS_GCS}" == true ]]; then
        gcs_lock_acquire
    else
        flock_acquire
    fi
}

# Reached only from the exit trap. flock needs no counterpart: the kernel drops
# it when the process goes away.
# shellcheck disable=SC2329
release_lock() {
    [[ "${STATE_IS_GCS}" == true ]] && gcs_lock_release
    return 0
}

# ---------------------------------------------------------------------------
# State load and save
# ---------------------------------------------------------------------------
state_load() {
    if [[ "${STATE_IS_GCS}" == true ]]; then
        STATE_LOCAL="${TMPDIR_RUN}/state"
    fi
    if ! mkdir -p "${STATE_LOCAL}" 2>/dev/null; then
        emit ERROR run.fatal "cannot create the state directory" \
            reason=state_dir_unwritable path="${STATE_LOCAL}"
        exit 2
    fi
    MARKER_FILE="${STATE_LOCAL}/${STATE_OBJECT}"

    if [[ "${STATE_IS_GCS}" == true ]]; then
        # A 404 just means this is a first run. The bucket itself is already
        # proven, because the lock was written to it.
        if gcs_curl GET "$(gcs_url_object "${STATE_OBJECT}")?alt=media"; then
            cp "${GCS_BODY_FILE}" "${MARKER_FILE}" 2>/dev/null || markers_unread=true
            MARKER_GENERATION="$(gcs_response_generation)"
        elif [[ "${GCS_STATUS}" == 404 ]]; then
            # No object yet, so the write may only create one.
            MARKER_GENERATION=0
        else
            # Not the same as "no markers": the object may hold every marker from
            # every previous run. Latched so state_save leaves it alone instead of
            # publishing this run's handful over the top of it.
            markers_unread=true
            emit WARNING state.read_failed \
                "could not read the stored markers, so they will be left alone rather than replaced at the end of this run" \
                object="${STATE_OBJECT}" http_status="${GCS_STATUS}"
        fi
    fi

    local key head at count=0
    if [[ -s "${MARKER_FILE}" ]]; then
        # Whether the file parses is a separate question from whether it holds
        # anything. An empty object is a legitimate state, and reporting it as
        # corruption sent people looking for a problem that was not there.
        if ! jq -e 'type == "object"' "${MARKER_FILE}" >/dev/null 2>&1; then
            emit WARNING state.unreadable \
                "the stored markers are not a JSON object and are being ignored; at worst one extra review request is filed per PR" \
                object="${STATE_OBJECT}"
        else
            while IFS=$'\t' read -r key head at; do
                [[ -z "${key}" ]] && continue
                MARKER_HEAD["${key}"]="${head}"
                MARKER_AT["${key}"]="${at}"
                count=$((count + 1))
            done < <(jq -r 'to_entries[]? | [.key, (.value.head // ""), (.value.at // "")] | @tsv' \
                "${MARKER_FILE}" 2>/dev/null || true)
        fi
    fi
    state_loaded=true
    emit DEBUG state.loaded "state loaded" \
        backend="$(state_backend_name)" \
        location="${STATE_DIR}" markers#="${count}"
}

# Render the in-memory markers as the stored JSON object, dropping anything past
# MARKER_MAX_AGE_DAYS. mode "mine" keeps only what this run wrote, which is what
# a merge after a lost race overlays.
state_marker_json() { # <all|mine> <out-file>
    local mode="$1" out="$2" cutoff k
    cutoff="$(date_days_ago "${MARKER_MAX_AGE_DAYS}")"
    # stderr is suppressed because it is the same stream the events go to: an
    # unwritable destination makes the shell print a raw "cannot create" line,
    # which is not JSON and would break the log contract. The caller reports the
    # failure as an event instead.
    (
        {
            for k in "${!MARKER_HEAD[@]}"; do
                if [[ "${mode}" == mine && -z "${MARKER_WROTE[${k}]:-}" ]]; then
                    continue
                fi
                printf '%s\t%s\t%s\n' "${k}" "${MARKER_HEAD[${k}]}" "${MARKER_AT[${k}]:-}"
            done
        } | jq -R -s --arg cutoff "${cutoff}" '
                split("\n") | map(select(length > 0) | split("\t"))
                | map(select((.[2] // "") >= $cutoff))
                | map({ key: .[0], value: { head: .[1], at: .[2] } })
                | from_entries' >"${out}"
    ) 2>/dev/null
}

# Publish the markers, conditional on the generation this run read. Without the
# precondition a slow run whose lock had already been broken would overwrite the
# run that took over from it. On 412 the two views are merged rather than one
# winning: the other run's object is taken as the base and only the keys this run
# actually wrote are overlaid.
gcs_state_upload() { # <file>
    local file="$1" attempt=1 url merged mine
    while :; do
        gcs_auth_refresh || return 1
        url="$(gcs_url_upload "${STATE_OBJECT}")"
        # An unknown generation means the precondition cannot be formed, so the
        # write is unconditional. Better a small race than refusing to save.
        [[ -n "${MARKER_GENERATION}" ]] &&
            url+="&ifGenerationMatch=${MARKER_GENERATION}"
        if gcs_curl POST "${url}" \
            -H 'Content-Type: application/json' --data-binary "@${file}"; then
            MARKER_GENERATION="$(gcs_response_generation)"
            return 0
        fi
        if [[ "${GCS_STATUS}" != 412 ]] || ((attempt >= 2)); then
            emit ERROR state.write_failed \
                "could not store the markers: HTTP ${GCS_STATUS}. $(gcs_error_detail) The next run may re-file a request GitHub already has, which is a wasted call rather than a duplicate review." \
                object="${STATE_OBJECT}" http_status="${GCS_STATUS}"
            return 1
        fi
        emit WARNING state.write_conflict \
            "another run published markers while this one was working, so the two sets are being merged and the write retried" \
            object="${STATE_OBJECT}" http_status#=412
        if ! gcs_curl GET "$(gcs_url_object "${STATE_OBJECT}")?alt=media"; then
            emit ERROR state.write_failed \
                "could not re-read the markers after a write conflict" \
                object="${STATE_OBJECT}" http_status="${GCS_STATUS}"
            return 1
        fi
        MARKER_GENERATION="$(gcs_response_generation)"
        merged="${TMPDIR_RUN}/requested-merged.json"
        mine="${TMPDIR_RUN}/requested-mine.json"
        cp "${GCS_BODY_FILE}" "${TMPDIR_RUN}/requested-theirs.json"
        state_marker_json mine "${mine}"
        if ! jq -s '(.[0] // {}) * (.[1] // {})' \
            "${TMPDIR_RUN}/requested-theirs.json" "${mine}" >"${merged}"; then
            emit ERROR state.write_failed "could not merge the markers" \
                object="${STATE_OBJECT}"
            return 1
        fi
        file="${merged}"
        attempt=$((attempt + 1))
    done
}

# Called once from main, and again from the exit trap in case main never got
# there. Clearing state_dirty up front makes the second call a no-op, so a write
# failure is reported once rather than twice.
state_save() {
    [[ "${state_loaded}" == true ]] || return 0
    [[ "${state_dirty}" == true ]] || return 0
    [[ "${dry_run}" == true ]] && return 0
    state_dirty=false

    if [[ "${markers_unread}" == true ]]; then
        emit WARNING state.write_skipped \
            "the stored markers could not be read this run, so they are left alone rather than replaced; the next run may re-file a request GitHub already has, which is a wasted call rather than a duplicate review" \
            object="${STATE_OBJECT}"
        return 0
    fi

    # Built beside its destination in local mode, so the rename that publishes it
    # is atomic and cannot leave a half-written marker file behind. The run
    # directory is usually a different filesystem, where a rename is a copy.
    local tmp
    if [[ "${STATE_IS_GCS}" == true ]]; then
        tmp="${TMPDIR_RUN}/requested-new.json"
    else
        tmp="${MARKER_FILE}.tmp"
    fi
    if ! state_marker_json all "${tmp}"; then
        emit ERROR state.write_failed "could not build the marker file" \
            object="${STATE_OBJECT}" path="${tmp}"
        rm -f "${tmp}"
        exit_status=1
        return 1
    fi

    if [[ "${STATE_IS_GCS}" == true ]]; then
        if ! gcs_state_upload "${tmp}"; then
            exit_status=1
            return 1
        fi
    elif ! mv "${tmp}" "${MARKER_FILE}"; then
        emit ERROR state.write_failed \
            "could not write the marker file. The next run may re-file a request GitHub already has, which is a wasted call rather than a duplicate review." \
            path="${MARKER_FILE}"
        rm -f "${tmp}"
        exit_status=1
        return 1
    fi
    emit DEBUG state.saved "state saved" markers#="${#MARKER_HEAD[@]}"
}

# True once the run has used its wall-clock budget. Latched, so the reason
# reaches run.done even though the loops break immediately.
run_deadline_reached() {
    ((RUN_DEADLINE_SECONDS > 0)) || return 1
    ((SECONDS < RUN_DEADLINE_SECONDS)) && return 1
    deadline_hit=true
    return 0
}

# Markers stop a second request for the same head commit if GitHub has not
# (yet) surfaced the pending review request.
marker_key() { # <owner> <name> <pr>
    printf '%s/%s#%s' "$1" "$2" "$3"
}

marker_matches() { # <key> <head-oid>
    local key="$1" head="$2"
    [[ -n "${head}" ]] && [[ "${MARKER_HEAD[${key}]:-}" == "${head}" ]]
}

marker_write() { # <key> <head-oid>
    [[ "${dry_run}" == true ]] && return 0
    local key="$1" head="$2"
    MARKER_HEAD["${key}"]="${head}"
    MARKER_AT["${key}"]="$(timestamp_now)"
    MARKER_WROTE["${key}"]=1
    state_dirty=true
}
