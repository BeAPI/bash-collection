#!/usr/bin/env bash
#
# Run WordPress cron tasks via WP-CLI, monitored by healthchecks.io.
# Single-site and multisite are handled by the SAME code path.
#
# Pinging strategy (one /start, one final ping):
#   /start            -> marks beginning (for runtime measurement)
#   /<exit_code>      -> 0 = success, 1..255 = failure, with the cron log as body
# No double-ping, no separate /fail except for pre-run bootstrap errors.

set -euo pipefail

# --- Logging (stderr, so it never pollutes captured cron output) -------------
log() {
    local level="$1" message="$2"
    if [ "$QUIET_MODE" != "true" ] || [ "$level" = "ERROR" ]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $message" >&2
    fi
}

show_help() {
    cat <<'EOF'
Usage: wp-cron-runner.sh [options]
Options:
  -p, --path      Path to WordPress installation (default: current directory)
  -c, --cli       WP-CLI command (default: 'wp'; may be multi-word, e.g. "php wp-cli.phar")
  -u, --url       WordPress URL (forces a single site; skips multisite detection)
  -q, --quiet     Suppress non-error output
  -H, --hc-url    Healthchecks.io ping URL (required)
  -t, --timeout   Max execution time per site in seconds (default: 300)
  -l, --logfile   Append full log to this file (optional)
  -h, --help      Display this help
EOF
    exit 0
}

# --- Defaults ----------------------------------------------------------------
WP_PATH="."
WP_CLI="wp"
WP_URL=""
QUIET_MODE="false"
HC_URL=""
TIMEOUT=300
LOGFILE=""

# --- Arg parsing -------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        -p|--path)     WP_PATH="${2:?--path requires a value}"; shift 2 ;;
        --path=*)      WP_PATH="${1#*=}"; shift ;;
        -c|--cli)      WP_CLI="${2:?--cli requires a value}"; shift 2 ;;
        --cli=*)       WP_CLI="${1#*=}"; shift ;;
        -u|--url)      WP_URL="${2:?--url requires a value}"; shift 2 ;;
        --url=*)       WP_URL="${1#*=}"; shift ;;
        -q|--quiet)    QUIET_MODE="true"; shift ;;
        -H|--hc-url)   HC_URL="${2:?--hc-url requires a value}"; shift 2 ;;
        --hc-url=*)    HC_URL="${1#*=}"; shift ;;
        -t|--timeout)  TIMEOUT="${2:?--timeout requires a value}"; shift 2 ;;
        --timeout=*)   TIMEOUT="${1#*=}"; shift ;;
        -l|--logfile)  LOGFILE="${2:?--logfile requires a value}"; shift 2 ;;
        --logfile=*)   LOGFILE="${1#*=}"; shift ;;
        -h|--help)     show_help ;;
        *)             echo "Unknown option: $1" >&2; show_help ;;
    esac
done

# --- Validation --------------------------------------------------------------
[ -d "$WP_PATH" ] || { log ERROR "WordPress path '$WP_PATH' is not a directory."; exit 1; }
[ -n "$HC_URL" ]  || { log ERROR "Healthchecks.io URL is required (-H/--hc-url)."; exit 1; }

# Split WP_CLI so multi-word commands ("php wp-cli.phar") work safely.
read -ra WP_CLI_ARR <<< "$WP_CLI"
command -v "${WP_CLI_ARR[0]}" &>/dev/null \
    || { log ERROR "WP-CLI binary '${WP_CLI_ARR[0]}' not found."; exit 1; }

command -v timeout &>/dev/null \
    || { log ERROR "'timeout' (coreutils) is required but not found."; exit 1; }

# --- Anti-overlap lock (per WordPress install) -------------------------------
LOCK_FILE="${TMPDIR:-/tmp}/wp-cron-$(printf '%s' "$WP_PATH" | md5sum | cut -c1-12).lock"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    log INFO "Another run is already in progress for '$WP_PATH'. Skipping."
    exit 0
fi

# --- Healthchecks.io ping (never logs the UUID) ------------------------------
hc_ping() {
    local suffix="$1" data="${2:-}"
    local url="${HC_URL}${suffix}"
    log INFO "Pinging Healthchecks.io (suffix: '${suffix:-<none>}')"
    if [ -n "$data" ]; then
        curl -fsS -m 10 --retry 3 --data-raw "$data" -o /dev/null "$url" \
            || log ERROR "Healthchecks.io ping failed (suffix: '${suffix}')"
    else
        curl -fsS -m 10 --retry 3 -o /dev/null "$url" \
            || log ERROR "Healthchecks.io ping failed (suffix: '${suffix}')"
    fi
}

# --- Run cron for one site; prints cron output to stdout, returns exit code ---
run_cron_for_site() {
    local site_url="$1"
    local start_time end_time duration exit_code out
    local label="${site_url:-<single>}"
    log INFO "Running cron for: $label"

    local -a cmd=(timeout "$TIMEOUT" "${WP_CLI_ARR[@]}" --path="$WP_PATH")
    [ -n "$site_url" ] && cmd+=(--url="$site_url")
    cmd+=(cron event run --due-now --no-color)

    start_time=$(date +%s)
    if out=$("${cmd[@]}" 2>&1); then
        exit_code=0
    else
        exit_code=$?
    fi
    end_time=$(date +%s)
    duration=$((end_time - start_time))

    if [ "$exit_code" -eq 0 ]; then
        log INFO "OK: $label in ${duration}s"
    elif [ "$exit_code" -eq 124 ]; then
        log ERROR "TIMEOUT: $label after ${TIMEOUT}s"
    else
        log ERROR "FAILED: $label (exit ${exit_code}, ${duration}s)"
    fi

    printf '%s\n' "$out"
    return "$exit_code"
}

# --- Resolve the list of sites to process ------------------------------------
declare -a SITES=()
hc_ping "/start"

if [ -n "$WP_URL" ]; then
    SITES=("$WP_URL")
else
    IS_MULTISITE=""
    IS_MULTISITE=$("${WP_CLI_ARR[@]}" --path="$WP_PATH" \
        eval 'echo is_multisite() ? "yes" : "no";' 2>/dev/null) || true

    case "$IS_MULTISITE" in
        yes)
            log INFO "Multisite detected. Running cron for all sites."
            site_list_out=""
            site_list_rc=0
            site_list_out=$("${WP_CLI_ARR[@]}" --path="$WP_PATH" \
                site list --field=url 2>&1) || site_list_rc=$?
            while IFS= read -r site_url; do
                [ -n "$site_url" ] && SITES+=("$site_url")
            done <<< "$site_list_out"
            if [ "$site_list_rc" -ne 0 ] || [ "${#SITES[@]}" -eq 0 ]; then
                log ERROR "Multisite detected but site list is empty/failed."
                [ -n "$site_list_out" ] && log ERROR "WP-CLI output: $site_list_out"
                hc_ping "/fail" "Multisite site list returned no URLs"
                exit 1
            fi
            ;;
        no)
            SITES=("")
            ;;
        *)
            # Empty/garbage => WP could not bootstrap (DB down, fatal at boot...).
            # Surface it instead of silently running a single-site cron.
            log ERROR "WordPress bootstrap failed (multisite check returned '$IS_MULTISITE')."
            hc_ping "/fail" "WordPress bootstrap failed during multisite detection"
            exit 1
            ;;
    esac
fi

# --- Execute -----------------------------------------------------------------
EXIT_CODE=0
COMBINED=""
for site in "${SITES[@]}"; do
    set +e
    site_out=$(run_cron_for_site "$site")
    rc=$?
    set -e
    [ "$rc" -ne 0 ] && EXIT_CODE=1
    COMBINED+="--- Site: ${site:-<single>} (exit ${rc}) ---"$'\n'"${site_out}"$'\n'
done

# Persist full log if requested
[ -n "$LOGFILE" ] && printf '%s' "$COMBINED" >> "$LOGFILE"

# Final ping: exit code + log body (trimmed to HC's 10kB limit; -c is POSIX)
COMBINED_10K=$(printf '%s' "$COMBINED" | tail -c 10000)
hc_ping "/${EXIT_CODE}" "$COMBINED_10K"

exit "$EXIT_CODE"