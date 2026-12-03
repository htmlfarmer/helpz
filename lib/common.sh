#!/usr/bin/env bash
# ============================================================================
# lib/common.sh - Shared utilities for Security & Diagnostic Suite
# ============================================================================

# ---------------------------------------------------------------------------
# sudo resets HOME to /root. That is wrong for this suite: the state
# directory, the build directory, the logs and the saved reports all belong
# to the human, not to root. It also makes tools forget what they did —
# "sudo kernelz build" would look in /root/linux-build and happily compile a
# kernel that is already sitting in $HOME/linux-build. Put HOME back
# before anything below reads it.
# ---------------------------------------------------------------------------
_kz_uid="${EUID:-$(id -u)}"
if [[ "$_kz_uid" -eq 0 ]]; then
    _kz_home=""
    if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
        _kz_home=$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6)
    elif [[ -n "${SUDO_UID:-}" && "$SUDO_UID" != "0" ]]; then
        _kz_home=$(getent passwd "$SUDO_UID" 2>/dev/null | cut -d: -f6)
    fi
    if [[ -n "$_kz_home" && -d "$_kz_home" ]]; then
        export HOME="$_kz_home"
    fi
    unset _kz_home
fi
unset _kz_uid

# ---------- Global Counters & State ----------
WARNINGS=0
CRITICAL=0
NO_COLOR=${NO_COLOR:-0}
JSON_OUT=${JSON_OUT:-0}     # respect a value set by the caller's arg parser
WATCH_INTERVAL=${WATCH_INTERVAL:-0}   # same: don't clobber a parsed --watch
START_TS=$(date +%s)
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S %Z')
HOSTNAME_SHORT=$(hostname -s 2>/dev/null || echo "host")
declare -a JSON_FIELDS=()

# ---------- Logging (errors.txt / warnings.txt) ----------
# SECURITY_LOG_DIR can be overridden by env var. Defaults to ~/.security-logs.
LOG_DIR="${SECURITY_LOG_DIR:-$HOME/.security-logs}"
ERROR_LOG="$LOG_DIR/errors.txt"
WARNING_LOG="$LOG_DIR/warnings.txt"
LOG_NO_WRITE="${LOG_NO_WRITE:-0}"   # set to 1 to skip writing to logs

# Ensure log directory exists (silently)
[[ "$LOG_NO_WRITE" -ne 1 ]] && mkdir -p "$LOG_DIR" 2>/dev/null || true

# Initialize logs with a header on first creation
_init_log_files() {
    [[ -f "$ERROR_LOG"  ]] || printf '# Security Suite Errors Log — appended, never overwritten\n# Format: [TIMESTAMP] [SCRIPT] [CATEGORY] message — FIX: one-liner\n\n' > "$ERROR_LOG"  2>/dev/null || true
    [[ -f "$WARNING_LOG" ]] || printf '# Security Suite Warnings Log — appended, never overwritten\n# Format: [TIMESTAMP] [SCRIPT] [CATEGORY] message — SUGGESTION: one-liner\n\n' > "$WARNING_LOG" 2>/dev/null || true
}
[[ "$LOG_NO_WRITE" -ne 1 ]] && _init_log_files

# Arrays to track issues with category + fix details (for one-liner verdict output)
declare -a CRITICAL_ISSUES=()    # entries: "category|message|one_liner_fix"
declare -a WARN_ENTRIES=()       # entries: "category|message|one_liner_suggestion"
declare -A _CRIT_DEDUP=()
declare -A _WARN_DEDUP=()

# ---------- Color Initialization ----------
init_colors() {
    if [[ -t 1 ]] && [[ "${NO_COLOR:-0}" -eq 0 ]] && [[ "${JSON_OUT:-0}" -eq 0 ]]; then
        C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
        # BRIGHT variants: the same hues, one step up. Every terminal that
        # can show colour at all shows these, so the full report gets the
        # vivid treatment without needing 256-colour support.
        C_RED=$'\033[91m'; C_GREEN=$'\033[92m'; C_YELLOW=$'\033[93m'
        C_BLUE=$'\033[94m'; C_MAGENTA=$'\033[95m'; C_CYAN=$'\033[96m'
        C_WHITE=$'\033[97m'
    else
        C_RESET=""; C_BOLD=""; C_DIM=""
        C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
        C_MAGENTA=""; C_CYAN=""; C_WHITE=""
    fi
}

# ============================================================================
# SUITE BOOTSTRAP — run the tools from anywhere, including under sudo
# ----------------------------------------------------------------------------
# Two things stop a suite tool from "just working":
#
#   1. it is not on PATH              -> link it into ~/.local/bin
#   2. sudo RESETS PATH to its secure_path, which normally does NOT include
#      ~/.local/bin -> "sudo kernelz" says "command not found" even though
#      the tool is sitting right there
#
# So the suite links itself into both places. The sudo-visible link needs
# root, so it is asked for once, the first time, and never again.
# ============================================================================
suite_links_to() {   # <link> <srcdir> — true when the link points into srcdir
    [[ -L "$1" ]] || return 1
    local t; t="$(readlink -f "$1" 2>/dev/null)" || return 1
    [[ "$t" == "$2"/* ]]
}

suite_link_all() {   # suite_link_all <srcdir> <bindir> [sudo-prefix]
    local src="$1" bin="$2" pre="${3:-}"
    local -a P=()
    [[ -n "$pre" ]] && P=("$pre")
    "${P[@]}" mkdir -p "$bin" 2>/dev/null || return 1
    local f n
    for f in "$src"/*z; do
        [[ -f "$f" && -x "$f" ]] || continue
        n="${f##*/}"
        [[ "$n" == "publishz" ]] && continue
        "${P[@]}" ln -sf "$f" "$bin/$n" 2>/dev/null
    done
    return 0
}

BOOTSTRAP_DONE=0
suite_bootstrap() {
    [[ "$BOOTSTRAP_DONE" -eq 1 ]] && return 0
    BOOTSTRAP_DONE=1
    [[ "${JSON_OUT:-0}" -eq 1 ]] && return 0
    [[ "${SUITE_NO_BOOTSTRAP:-0}" -eq 1 ]] && return 0
    [[ "$EUID" -eq 0 ]] && return 0            # already root: nothing to gain
    local tool="${0##*/}"
    [[ -z "$tool" || "$tool" == */* ]] && return 0
    local dir; dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
    [[ -d "$dir" ]] || return 0

    # 1) the user's PATH. An existing, working link is left alone — otherwise
    #    running the source tree and the published tree would keep flipping
    #    ~/.local/bin back and forth.
    local userbin="$HOME/.local/bin"
    if ! suite_links_to "$userbin/$tool" "$dir"; then
        if [[ -L "$userbin/$tool" ]] && ! suite_links_to "$userbin/$tool" "$dir" \
           && [[ -e "$(readlink -f "$userbin/$tool" 2>/dev/null)" ]]; then
            :   # points at another live copy of the suite — leave it alone
        else
            mkdir -p "$userbin" 2>/dev/null
            suite_link_all "$dir" "$userbin" "" || true
            [[ -L "$userbin/$tool" ]] && \
                printf "  ${C_DIM}linked the suite into %s so the tools work from anywhere${C_RESET}\n" "$userbin" >&2
        fi
        case ":$PATH:" in
            *":$userbin:"*) : ;;
            *) printf "  ${C_DIM}%s is not on your PATH yet — add it to ~/.bashrc: export PATH=\"%s:$PATH\"${C_RESET}\n" \
                   "$userbin" "$userbin" >&2 ;;
        esac
    fi

    # 2) what sudo can see
    local sysbin="/usr/local/bin"
    suite_links_to "$sysbin/$tool" "$dir" && return 0
    [[ -d "$sysbin" ]] || return 0
    if [[ -w "$sysbin" ]]; then
        suite_link_all "$dir" "$sysbin" "" && \
            printf "  ${C_DIM}linked the suite into %s — 'sudo %s' works now${C_RESET}\n" "$sysbin" "$tool" >&2
        return 0
    fi
    if sudo -n true 2>/dev/null; then
        suite_link_all "$dir" "$sysbin" "sudo" && \
            printf "  ${C_DIM}linked the suite into %s — 'sudo %s' works now${C_RESET}\n" "$sysbin" "$tool" >&2
        return 0
    fi
    # No cached sudo and root is needed — ask once, out loud, and explain why.
    if [[ -t 0 ]] && [[ -t 2 ]]; then
        printf "\n  ${C_YELLOW}sudo cannot see these tools${C_RESET} ${C_DIM}('sudo %s' would say 'command not found')${C_RESET}\n" "$tool" >&2
        printf "  ${C_BOLD}Install them into %s so sudo finds them? [Y/n]${C_RESET} " "$sysbin" >&2
        local ans; read -r ans || ans=""
        if [[ -z "$ans" || "${ans,,}" == y* ]]; then
            if suite_link_all "$dir" "$sysbin" "sudo"; then
                printf "  ${C_GREEN}✓${C_RESET} done — ${C_BOLD}sudo %s${C_RESET} works now\n" "$tool" >&2
            else
                printf "  ${C_YELLOW}!${C_RESET} could not write %s — try: sudo %s/installz --system\n" \
                    "$sysbin" "$dir" >&2
            fi
        else
            printf "  ${C_DIM}skipping. Later: sudo %s/installz --system${C_RESET}\n" "$dir" >&2
        fi
    fi
    return 0
}

# ============================================================================
# CROSS-MODULE SYMBOL CHECK
# ----------------------------------------------------------------------------
# A tool and its lib/ files must agree. When one lib file is updated and
# its sibling is not, the tool dies at runtime with "command not found" —
# long after the change that caused it. This walks the tools, collects the
# helpers they CALL, and checks that the libs they load actually define
# them. Run before publishing.
# ============================================================================
suite_check_symbols() {   # suite_check_symbols <dir> — prints problems, returns count
    local dir="${1:-.}" bad=0 f t sym called
    local -A defined=()
    for f in "$dir"/lib/*.sh; do
        [[ -f "$f" ]] || continue
        while read -r sym; do
            [[ -n "$sym" ]] && defined["$sym"]=1
        done < <(grep -oE '^[a-zA-Z_][a-zA-Z0-9_]*\(\)[[:space:]]*\{' "$f" 2>/dev/null | sed 's/().*//')
    done
    for t in "$dir"/*z; do
        [[ -f "$t" && -x "$t" ]] || continue
        local -A own=()
        # functions the tool defines itself
        while read -r sym; do
            [[ -n "$sym" ]] && own["$sym"]=1
        done < <(grep -oE '^[a-zA-Z_][a-zA-Z0-9_]*\(\)[[:space:]]*\{' "$t" 2>/dev/null | sed 's/().*//')
        # ...and its own local/array variables, which are not calls either
        while read -r sym; do
            [[ -n "$sym" ]] && own["$sym"]=1
        done < <(grep -oE '(^|[[:space:]])(local|declare|typeset)[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*[A-Za-z_][A-Za-z0-9_]*' "$t" 2>/dev/null \
                  | grep -oE '[A-Za-z_][A-Za-z0-9_]*$' | sort -u)
        while read -r sym; do
            [[ -n "$sym" ]] && own["$sym"]=1
        done < <(grep -oE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=' "$t" 2>/dev/null | grep -oE '[A-Za-z_][A-Za-z0-9_]*=' | tr -d '=' | sort -u)
        # Only identifiers in COMMAND position count. String literals and
        # variable references are stripped first, so a local array named
        # chart_rows or a JSON key "suite_dir" is not mistaken for a call.
        called=$(awk '
            { line = " " $0                       # a leading space guarantees
                                                 # a preceding character to
                                                 # anchor on, even at line start
              gsub(/"[^"]*"/, " ", line)           # string literals
              gsub(/\047[^\047]*\047/, " ", line)  # single-quoted literals
              gsub(/\$\{[^}]*\}/, " ", line)      # ${var}
              gsub(/\$[A-Za-z_][A-Za-z0-9_]*/, " ", line)
              while (match(line, /[^A-Za-z0-9_](kb|chart|suite)_[A-Za-z0-9_]+/)) {
                  print substr(line, RSTART + 1, RLENGTH - 1)
                  line = substr(line, RSTART + RLENGTH)
              } }' "$t" 2>/dev/null | sort -u)
        for sym in $called; do
            [[ -n "${own[$sym]:-}" ]] && continue
            [[ -n "${defined[$sym]:-}" ]] && continue
            printf '  %s calls %s() but no lib/ file defines it\n' "${t##*/}" "$sym"
            bad=$((bad + 1))
        done
    done
    printf '%s' "$bad"
    return 0
}

# Run color initialization initially
init_colors

# ---------- duration parsing ----------
# Shared "1hr" / "5min" / "2h" → "N unit ago" translation (lib/duration.sh).
[[ -z "${SCRIPT_DIR:-}" ]] && SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
# shellcheck source=lib/duration.sh
[[ -r "$SCRIPT_DIR/lib/duration.sh" ]] && source "$SCRIPT_DIR/lib/duration.sh"

# ---------- chart toolkit ----------
# Every tool that sources common.sh also gets the text-chart helpers.
[[ -z "${SCRIPT_DIR:-}" ]] && SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
# shellcheck source=lib/chart.sh
[[ -r "$SCRIPT_DIR/lib/chart.sh" ]] && source "$SCRIPT_DIR/lib/chart.sh"

# shellcheck source=lib/page.sh
# ONE-PAGE MODE — defines pg_* only; pg_init runs at the bottom of this
# file, AFTER the self-bootstrap, so a first-run prompt still reaches the
# tty instead of disappearing into the report file.
[[ -r "$SCRIPT_DIR/lib/page.sh" ]] && source "$SCRIPT_DIR/lib/page.sh"

# ---------- live heartbeat for slow commands ----------
# with_spin "label" cmd args...   → runs cmd (stdout stays capturable),
# paints a braille spinner + elapsed seconds on /dev/tty while it runs.
with_spin() {
    local label="$1"; shift
    if [[ "${JSON_OUT:-0}" -eq 1 || "${NO_SPIN:-0}" -eq 1 ]]; then
        "$@"; return $?
    fi
    local frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏) i=0 t0 rc=0 spinpid=""
    t0=$(date +%s)
    if (exec 200<>/dev/tty) 2>/dev/null; then
        ( while :; do
            printf "\r\033[2m  %s %s … %ss\033[0m" "${frames[$((i%10))]}" "$label" "$(( $(date +%s) - t0 ))" > /dev/tty 2>/dev/null
            i=$((i+1)); sleep 0.4
          done ) & spinpid=$!
    fi
    "$@"; rc=$?
    if [[ -n "$spinpid" ]]; then
        kill "$spinpid" 2>/dev/null; wait "$spinpid" 2>/dev/null
        printf "\r\033[K" > /dev/tty 2>/dev/null
    fi
    return $rc
}

# ---------- Output Helpers (JSON-aware) ----------
emit() {
    declare -F pg_ensure_capture >/dev/null 2>&1 && pg_ensure_capture
    [[ "${JSON_OUT:-0}" -eq 1 ]] && return 0
    # shellcheck disable=SC2059
    printf "$@"
}

section() {
    declare -F pg_ensure_capture >/dev/null 2>&1 && pg_ensure_capture
    [[ "${JSON_OUT:-0}" -eq 1 ]] && return 0
    printf "\n  ${C_BOLD}${C_CYAN}━${C_RESET}${C_BOLD}${C_MAGENTA}━━ %s ━━${C_RESET}${C_BOLD}${C_CYAN}━${C_RESET}\n" "$1"
}

subsec() {
    [[ "${JSON_OUT:-0}" -eq 1 ]] && return 0
    printf "  ${C_DIM}╭─ %s${C_RESET}\n" "$1"
}

ok() {
    [[ "${JSON_OUT:-0}" -eq 1 ]] && return 0
    printf "  ${C_GREEN}✓${C_RESET} %s\n" "$1"
}

info() {
    [[ "${JSON_OUT:-0}" -eq 1 ]] && return 0
    printf "  ${C_DIM}·${C_RESET} %s\n" "$1"
}

warn() {
    # Backward compatible: warn "message" [optional "suggestion"]
    # New form: warn "category" "message" "suggestion" via warnf (preferred)
    local category="${1:-General}" message="${2:-}" suggestion="${3:-}"
    if [[ $# -eq 1 ]]; then
        message="$1"
        category="$(infer_category "$message")"
        [[ -z "$category" ]] && category="General"
    fi
    _log_warn "$category" "$message" "$suggestion"
}

crit() {
    # Backward compatible: crit "message" [optional "one-line fix"]
    # New form: critf "category" "message" "one-line fix" (preferred — tracks category)
    local category="${1:-General}" message="${2:-}" fix="${3:-}"
    if [[ $# -eq 1 ]]; then
        message="$1"
        category="$(infer_category "$message")"
        [[ -z "$category" ]] && category="General"
    elif [[ $# -eq 2 ]]; then
        message="$1"
        fix="$2"
        category="$(infer_category "$message")"
        [[ -z "$category" ]] && category="General"
    fi
    _log_crit "$category" "$message" "$fix"
}

# ---------- JSON output discipline ----------
# Tools that support --json must put ONLY the JSON object on stdout, or
# `tool --json | jq` breaks. The human-readable report goes to stderr and
# the JSON object is written to fd 3 (the original stdout).
#
#   json_stdout_only        — call once, right after argument parsing
#   json_emit "..."         — write the JSON object to stdout
#
# fd 4 is used rather than fd 3 because lib/run_comparison.sh already claims
# fd 3 as "the real stdout" while it tees the report into a capture file.
# Two fd-3 conventions cannot coexist; fd 4 keeps them out of each other's
# way.
json_stdout_only() {
    [[ "${JSON_OUT:-0}" -eq 1 ]] || return 0
    [[ -z "${_JSON_FD4:-}" ]] || return 0
    _JSON_FD4=1
    exec 4>&1 1>&2
    return 0
}

json_emit() { printf '%s\n' "$@" >&4; }

# json_out_line <text> — write one JSON line to stdout, or to fd 3 when the
# stdout split is active (so the human report can live on stderr).
#
# The fd is probed rather than assumed: run_comparison_finalize does
# `exec 1>&3 3>&-` to hand stdout back, which CLOSES fd 3. After that the
# only valid destination is stdout itself.
json_out_line() {
    if [[ -n "${_JSON_FD4:-}" ]] && { true >&4; } 2>/dev/null; then
        printf '%s\n' "$1" >&4
    else
        printf '%s\n' "$1"
    fi
}

# ---------- finding category inference ----------
# Many tools call the one-argument form `crit "message"`, which leaves the
# category as "General" — and a breakdown chart full of "General" is useless.
# Instead of hand-editing hundreds of call sites, infer the category from the
# message text. An explicit category always wins; inference is only a
# fallback.
#
# This is an ORDERED list, not an associative array: bash hash order is not
# stable between processes, and the category for a given message must be
# deterministic or the findings chart would shuffle on every run. First match
# wins, so specific patterns come before generic ones.
FINDING_CATEGORY_HINTS=(
  'missing_tool:not found|not installed|no such file|apt install|isn.t available|unavailable|command not found|\bmissing\b'
  'insufficient_privileges:sudo|privilege|permission denied|not permitted|must be run as root|root-only|\bunreadable\b|need root'
  'memory_pressure:\bmemory\b|\bram\b|\bswap\b|\boom\b|out of memory|page cache'
  'cpu_thermal:temperature|thermal|throttl|overheat'
  'disk_health:\bdisk\b|filesystem|\bsmart\b|i/o error|io error|out of space|mount|read-only'
  'network_issue:\bdns\b|network|latency|packet|interface|wi-?fi|ethernet|bandwidth|traceroute'
  'exposure:listening|exposed|wildcard|0\.0\.0\.0|firewall|\bport\b|\bbind\b|open relay'
  'device_issue:\busb\b|\bpci\b|firmware'
  'gpu_issue:\bgpu\b|\bvram\b|nvidia|nvtop'
  'kernel_issue:\bkernel\b|\bgrub\b|\binitramfs\b|\bpanic\b|\boops\b'
  # BEFORE failed_service: its "\bfailed\b" matches the word "failed" in
  # "failed-login attempts", which filed a mistyped gdm password under the
  # failed-SERVICES bucket of the findings chart. Only auth phrasings are
  # claimed here, so a genuinely failed "sshd.service" still lands below.
  'auth_issue:failed[- ]login|failed password|authentication failure|invalid user|pam_unix'
  'failed_service:\bservice\b|\bunit\b|systemd|\bfailed\b'
  'scheduled_task:\bcron\b|schedule|\btimer\b|anacron'
  'process_issue:process|zombie|\bthread\b|\bhang\b|locked|stuck'
  'tls_expiry:certificate|\btls\b|\bssl\b|expire'
  'package_issue:\bapt\b|dpkg|\bpackage\b|dependency|\bhold\b'
  'clock_drift:\bclock\b|\bntp\b|\bdrift\b|time skew'
  'printer_issue:cups|printer|\bqueue\b|lpstat|spool'
  'auth_issue:password|\bauth\b|\blogin\b|\bssh\b|credential'
  'file_permissions:permission|ownership|\bmode\b|world-readable|world-writable'
  'container_issue:docker|container|podman|kubernetes|\bk8s\b'
  'log_health:journal|log rotation|/var/log'
)

# infer_category <message> → a canonical category name (or empty).
infer_category() {
    local msg="${1:-}" entry cat re
    [[ -z "$msg" ]] && return 0
    msg="${msg,,}"
    for entry in "${FINDING_CATEGORY_HINTS[@]}"; do
        cat="${entry%%:*}"
        re="${entry#*:}"
        if [[ "$msg" =~ $re ]]; then
            printf '%s' "$cat"
            return 0
        fi
    done
    printf ''
    return 0
}

# Preferred variants — explicit category + message + fix
critf() { _log_crit  "${1:-General}" "${2:-}" "${3:-}"; }
warnf() { _log_warn  "${1:-General}" "${2:-}" "${3:-}"; }

# Internal loggers — do the actual work
_log_crit() {
    local category="$1" message="$2" fix="$3"
    CRITICAL=$((CRITICAL + 1))

    # De-duplicate identical issues per run
    local key="${category}::${message}"
    if [[ -z "${_CRIT_DEDUP[$key]:-}" ]]; then
        _CRIT_DEDUP[$key]=1
        CRITICAL_ISSUES+=("$category|$message|$fix")
        [[ "$LOG_NO_WRITE" -ne 1 ]] && {
            printf '[%s] [%s] [%s] %s — FIX: %s\n' \
                "$(date '+%Y-%m-%d %H:%M:%S %Z')" "${0##*/}" "$category" "$message" "${fix:-N/A}" \
                >> "$ERROR_LOG" 2>/dev/null || true
        }
    fi

    [[ "${JSON_OUT:-0}" -eq 1 ]] && return 0
    printf "  ${C_RED}✗${C_RESET} %s\n" "$message"
}

_log_warn() {
    local category="$1" message="$2" suggestion="$3"
    WARNINGS=$((WARNINGS + 1))

    local key="${category}::${message}"
    if [[ -z "${_WARN_DEDUP[$key]:-}" ]]; then
        _WARN_DEDUP[$key]=1
        WARN_ENTRIES+=("$category|$message|$suggestion")
        [[ "$LOG_NO_WRITE" -ne 1 ]] && {
            printf '[%s] [%s] [%s] %s — SUGGESTION: %s\n' \
                "$(date '+%Y-%m-%d %H:%M:%S %Z')" "${0##*/}" "$category" "$message" "${suggestion:-N/A}" \
                >> "$WARNING_LOG" 2>/dev/null || true
        }
    fi

    [[ "${JSON_OUT:-0}" -eq 1 ]] && return 0
    printf "  ${C_YELLOW}!${C_RESET} %s\n" "$message"
}

heading() {
    [[ "${JSON_OUT:-0}" -eq 1 ]] && return 0
    printf "\n  ${C_BOLD}${C_MAGENTA}%s${C_RESET}\n" "$1"
}

# ---------- Comparison Helpers ----------
is_gt() {
    [[ -n "$1" && -n "$2" ]] || return 1
    [[ $(echo "$1 > $2" | bc -l 2>/dev/null) == "1" ]]
}

is_lt() {
    [[ -n "$1" && -n "$2" ]] || return 1
    [[ $(echo "$1 < $2" | bc -l 2>/dev/null) == "1" ]]
}

is_eq() {
    [[ -n "$1" && -n "$2" ]] || return 1
    [[ $(echo "$1 == $2" | bc -l 2>/dev/null) == "1" ]]
}

# Integer-only fast variants (no bc fork). Use these for pct/byte/count comparisons.
is_gt_int() { (( ${1:-0} > ${2:-0} )); }
is_lt_int() { (( ${1:-0} < ${2:-0} )); }
is_eq_int() { (( ${1:-0} == ${2:-0} )); }

has_cmd() {
    command -v "$1" >/dev/null 2>&1
}

# ---------- Formatting Helpers ----------
humansize() {
    local val="$1"
    numfmt --to=iec --suffix=B "$val" 2>/dev/null || echo "${val}B"
}

trunc() {
    local str="$1" len="$2"
    if (( ${#str} > len )); then
        printf "%s…" "${str:0:$((len - 1))}"
    else
        printf "%s" "$str"
    fi
}

temp_color() {
    local t=$1
    if [[ -z "$t" ]] || ! [[ "$t" =~ ^[0-9]+\.?[0-9]*$ ]]; then
        echo "$C_DIM"
    elif is_gt "$t" 80 2>/dev/null; then
        echo "$C_RED"
    elif is_gt "$t" 60 2>/dev/null; then
        echo "$C_YELLOW"
    else
        echo "$C_GREEN"
    fi
}

dur_color() {
    local s=$1
    if (( s < 60 )); then
        emit "${C_GREEN}%ds${C_RESET}" "$s"
    elif (( s < 300 )); then
        emit "${C_YELLOW}%dm%02ds${C_RESET}" $((s / 60)) $((s % 60))
    elif (( s < 3600 )); then
        emit "${C_MAGENTA}%dm%02ds${C_RESET}" $((s / 60)) $((s % 60))
    else
        emit "${C_RED}%dh%02dm${C_RESET}" $((s / 3600)) $((s / 60 % 60))
    fi
}

# ---------- table renderer (ANSI-width aware) ----------
_TBL_COLS=(); _TBL_ROWS=(); _TBL_ON=0
_vlen() { awk -v s="$1" 'BEGIN{gsub(/\033\[[0-9;]*m/,"",s); print length(s)}'; }
table_begin() { [[ "${JSON_OUT:-0}" -eq 1 ]] && return 0; _TBL_COLS=("$@"); _TBL_ROWS=(); _TBL_ON=1; }
table_row()   { [[ "${JSON_OUT:-0}" -eq 1 || ${_TBL_ON:-0} -eq 0 ]] && return 0
    local r="" f
    for f in "$@"; do r+="${f}"$'\t'; done
    _TBL_ROWS+=("${r%$'\t'}"); }
table_end() {
    [[ "${JSON_OUT:-0}" -eq 1 || ${_TBL_ON:-0} -eq 0 ]] && { _TBL_ON=0; return 0; }
    local i j row cell pad c
    local -a W=() cells
    for ((i=0;i<${#_TBL_COLS[@]};i++)); do W[i]=$(_vlen "${_TBL_COLS[i]}"); done
    for row in "${_TBL_ROWS[@]}"; do
        IFS=$'\t' read -r -a cells <<< "$row"
        for ((i=0;i<${#cells[@]};i++)); do
            c=$(_vlen "${cells[i]}")
            (( c > ${W[i]:-0} )) && W[i]=$c
        done
    done
    local sep dash padstr line
    line="  ╔"
    for ((i=0;i<${#W[@]};i++)); do
        printf -v dash '%*s' "$(( W[i] + 2 ))" ''; dash=${dash// /─}
        line+="$dash"; (( i < ${#W[@]} - 1 )) && line+="╦"
    done
    printf "%s\n" "${C_DIM}${line}╗${C_RESET}"
    line="  ║"
    for ((i=0;i<${#_TBL_COLS[@]};i++)); do
        pad=$(( W[i] - $(_vlen "${_TBL_COLS[i]}") )); printf -v padstr '%*s' "$pad" ''
        line+=" ${C_BOLD}${_TBL_COLS[i]}${C_RESET}${padstr} │"
    done
    printf "%b\n" "${line%?}║"
    for row in "${_TBL_ROWS[@]}"; do
        IFS=$'\t' read -r -a cells <<< "$row"
        line="  ║"
        for ((i=0;i<${#W[@]};i++)); do
            cell="${cells[i]:-}"
            pad=$(( W[i] - $(_vlen "$cell") )); printf -v padstr '%*s' "$pad" ''
            line+=" $cell${padstr} │"
        done
        printf "%b\n" "${line%?}║"
    done
    line="  ╚"
    for ((i=0;i<${#W[@]};i++)); do
        printf -v dash '%*s' "$(( W[i] + 2 ))" ''; dash=${dash// /─}
        line+="$dash"; (( i < ${#W[@]} - 1 )) && line+="╩"
    done
    printf "%s\n" "${C_DIM}${line}╝${C_RESET}"
    _TBL_ON=0
}

# ---------- visual primitives ----------
bar() {
    local pct=$1 width=${2:-20}
    (( pct < 0 )) && pct=0
    (( pct > 100 )) && pct=100
    local filled=$(( pct * width / 100 ))
    local empty=$(( width - filled ))
    # green → lime → amber → orange → red ramp
    local color="$C_GREEN"
    (( pct >= 85 )) && color="$C_RED"
    (( pct >= 70 )) && color="$C_YELLOW"
    (( pct >= 55 && pct < 70 )) && color="$C_YELLOW"
    local filled_str="" empty_str=""
    if (( filled > 0 )); then
        printf -v filled_str '%*s' "$filled" ''
        filled_str=${filled_str// /█}
    fi
    if (( empty > 0 )); then
        printf -v empty_str '%*s' "$empty" ''
        empty_str=${empty_str// /░}
    fi
    emit "%s%s%s%s%s %3d%%" "$color" "$filled_str" "$C_DIM" "$empty_str" "$C_RESET" "$pct"
}

# spark <n1> <n2> ...  → unicode sparkline (auto-scaled, with min/max labels)
spark() {
    local data
    data=$(printf '%s\n' "$@")
    awk '
        BEGIN{ g[1]="▁"; g[2]="▂"; g[3]="▃"; g[4]="▄"; g[5]="▅"; g[6]="▆"; g[7]="▇"; g[8]="█"
               n=0; mn=""; mx="" }
        NF==0 { next }
        $1 !~ /^-?[0-9.]+$/ { next }
        {
            n++; v[n]=$1+0
            if (mn=="" || v[n]<mn) mn=v[n]
            if (mx=="" || v[n]>mx) mx=v[n]
        }
        END{
            if (n==0) { print "(no data)"; exit }
            out=""
            for (i=1;i<=n;i++) {
                lvl = (mx==mn) ? 5 : int((v[i]-mn)/(mx-mn)*7)+1
                out = out g[lvl]
            }
            printf "%s  %g→%g\n", out, v[1], v[n]
        }' <<< "$data"
}

# kpi <label> <value> <color>   — one-line stat card
kpi() {
    local lbl="$1" val="$2" col="${3:-$C_GREEN}"
    emit "  ${C_DIM}▏${C_RESET} ${C_DIM}%-14s${C_RESET} ${C_BOLD}%b%s${C_RESET}\n" "$lbl" "$col" "$val"
}

# hr — thin divider
hr() { emit "  ${C_DIM}┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈${C_RESET}\n"; }

# ---------- Suggestion Catalog (extensive) ----------
# Each key is a category; value is a multi-line detailed remediation.
# Use get_suggestion() to retrieve by category.
declare -A SUGGESTION_CATALOG=(
    # --- Network / Ports ---
    ["postgres_exposed"]="Bind PostgreSQL to localhost: set 'listen_addresses = localhost' in /etc/postgresql/*/main/postgresql.conf, restrict 'host all all 0.0.0.0/0 md5' in pg_hba.conf to your subnet, then 'sudo systemctl restart postgresql'. Better: place behind firewall/SSH tunnel."
    ["mysql_exposed"]="Bind MySQL to 127.0.0.1: add 'bind-address = 127.0.0.1' to /etc/mysql/mysql.conf.d/mysqld.cnf and 'sudo systemctl restart mysql'. Use SSH tunnel or firewall for remote access."
    ["redis_exposed"]="Redis without auth on wildcard is remote-root. Bind to 127.0.0.1 in /etc/redis/redis.conf ('bind 127.0.0.1 ::1'), set 'requirepass' and 'rename-command FLUSHALL \"\"', then restart. Better: use a private network and TLS."
    ["mongodb_exposed"]="MongoDB on 0.0.0.0 has been mass-exploited (ransomware). Add 'bindIp: 127.0.0.1' to /etc/mongod.conf, enable authorization ('security.authorization: enabled'), and restart mongod."
    ["memcached_exposed"]="Memcached on wildcard is a UDP amplification vector. Bind to 127.0.0.1 in /etc/memcached.conf ('-l 127.0.0.1') and disable UDP ('-U 0'). Restart the service."
    ["telnet_exposed"]="Telnet sends credentials in plaintext. Disable: 'sudo systemctl disable --now telnet.socket' (or xinetd). Use SSH instead. Remove the package if unused: 'sudo apt remove telnetd'."
    ["dev_server_exposed"]="Dev servers (Node/Flask/etc.) on 0.0.0.0 leak source code and debug info. Bind to 127.0.0.1 in your dev config or use 'ssh -L 8080:localhost:8080 user@host' for remote work. Restrict with UFW: 'sudo ufw deny 8080'."
    ["docker_ufw_bypass"]="Docker publishes ports directly via iptables PREROUTING, bypassing UFW. Fix: bind to loopback in compose ('127.0.0.1:8080:80'), or add explicit rules to the DOCKER-USER chain: 'sudo iptables -I DOCKER-USER -i ext_if -j DROP' (replace ext_if)."
    ["docker_published_wildcard"]="Container publishing to 0.0.0.0 may bypass host firewall. Edit docker-compose.yml ports to '127.0.0.1:HOST:CONTAINER' or rely on an external reverse proxy with TLS auth."
    ["wildcard_listener_generic"]="Anonymous service on all interfaces. Disable if unused ('sudo systemctl disable --now <svc>'), bind to localhost in its config, or restrict via firewall: 'sudo ufw deny <port>'."

    # --- SSH ---
    ["ssh_root_login"]="Set 'PermitRootLogin prohibit-password' (or 'no') in /etc/ssh/sshd_config, then 'sudo sshd -t && sudo systemctl reload sshd'. Use a sudo user with key for admin tasks."
    ["ssh_password_auth"]="Set 'PasswordAuthentication no' in /etc/ssh/sshd_config. Distribute public keys first: 'ssh-copy-id user@host'. Reload sshd. Optional: install fail2ban."
    ["ssh_empty_passwords"]="Set 'PermitEmptyPasswords no' in /etc/ssh/sshd_config and 'sudo passwd -l <account>' for any account with no password. Reload sshd."
    ["ssh_weak_cipher_3des"]="Remove 3des from 'Ciphers' in /etc/ssh/sshd_config. Use: chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com,aes256-ctr,aes192-ctr,aes128-ctr."
    ["ssh_weak_cipher_arcfour"]="Remove arcfour (RC4) from 'Ciphers' and 'Ciphers +' lines in /etc/ssh/sshd_config — it is broken."
    ["ssh_weak_cipher_cbc"]="Prefer AEAD ciphers (ChaCha20-Poly1305, AES-GCM) over CBC. Edit sshd_config 'Ciphers' line and remove any *-cbc entries."
    ["ssh_weak_mac_md5"]="Remove MD5 and *-96 MACs from 'MACs' in /etc/ssh/sshd_config. Use: hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,umac-128-etm@openssh.com."
    ["ssh_dir_perms"]="Run 'chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys ~/.ssh/id_* && chmod 644 ~/.ssh/*.pub' for each user. sshd refuses keys with loose perms."
    ["ssh_private_key_perms"]="Run 'chmod 600 <key>' (or 400) on the private key file. Group/world-readable private keys are treated as compromised by sshd."
    ["ssh_authorized_keys_perms"]="Run 'chmod 600 ~/.ssh/authorized_keys'. sshd will ignore authorized_keys with looser permissions."
    ["ssh_weak_rsa_key"]="RSA < 2048 bits is broken. Replace: 'ssh-keygen -t ed25519 -C \"user@host\"', append the new pubkey to authorized_keys, remove the old RSA key, reload sshd."
    ["ssh_dsa_key"]="DSA keys are deprecated and disabled in modern OpenSSH. Generate Ed25519: 'ssh-keygen -t ed25519', distribute, and remove DSA entries from authorized_keys."
    ["ssh_pubkey_auth_disabled"]="Set 'PubkeyAuthentication yes' in /etc/ssh/sshd_config and reload. Useful for keys-only deployments."

    # --- Server conversion (serverz) ---
    ["ssh_not_enabled"]="A headless box with SSH disabled at boot is unreachable after a reboot. Fix: 'sudo systemctl enable ssh' — or run 'serverz apply', which enables and VERIFIES SSH before it touches the display manager, so you can never lock yourself out."
    ["ssh_not_running"]="SSH is installed but not running, so there is no remote path to this machine. Fix: 'sudo systemctl start ssh' (or 'serverz apply', which starts and verifies it before disabling the GUI). Check 'systemctl status ssh' if it refuses to start."
    ["ssh_missing"]="OpenSSH server is not installed — a server without it can only be managed at the physical console. Fix: 'sudo apt install openssh-server', then 'sudo systemctl enable --now ssh'. 'serverz apply' does this for you as its FIRST step, before any desktop removal."

    # --- Hardening / Sysctl ---
    ["shadow_perms"]="Run 'sudo chown root:shadow /etc/shadow /etc/gshadow && sudo chmod 640 /etc/shadow /etc/gshadow'. World-readable shadow enables offline cracking."
    ["aslr_disabled"]="ASLR = 0 disables exploit mitigations. 'echo kernel.randomize_va_space=2 | sudo tee /etc/sysctl.d/99-aslr.conf && sudo sysctl -p'. Reboot recommended for full coverage."
    ["syncookies_disabled"]="Enable SYN cookies to resist SYN floods: 'echo net.ipv4.tcp_syncookies=1 | sudo tee /etc/sysctl.d/99-syncookies.conf && sudo sysctl -p'."
    ["sysctl_unhardened"]="Run 'sudo ./harden.sh --apply' to apply CIS-aligned sysctl settings (ASLR, SYN cookies, dmesg restrict, kptr restrict, rp_filter, martian logging)."
    ["dmesg_restricted"]="Set 'kernel.dmesg_restrict=1' to prevent unprivileged users from reading kernel logs (info leaks). 'sudo sysctl -w kernel.dmesg_restrict=1' and persist via /etc/sysctl.d/."
    ["kptr_restricted"]="Set 'kernel.kptr_restrict=2' to hide kernel pointers from non-root users (mitigates KASLR bypass)."
    ["suid_dumpable"]="Set 'fs.suid_dumpable=0' so setuid programs cannot dump core (prevents leak of privileged memory)."
    ["rp_filter_disabled"]="Enable reverse-path filtering: 'net.ipv4.conf.all.rp_filter=1' and 'net.ipv4.conf.default.rp_filter=1'. Helps defeat IP spoofing."
    ["accept_redirects_enabled"]="Disable ICMP redirects: 'net.ipv4.conf.all.accept_redirects=0' and 'send_redirects=0'. Prevents MITM via redirect injection."
    ["source_route_enabled"]="Disable source routing: 'net.ipv4.conf.all.accept_source_route=0'. Source routing has been abused for spoofing since the 90s."
    ["log_martians_disabled"]="Enable martian logging: 'net.ipv4.conf.all.log_martians=1' to surface spoofed/bogus packets in kernel logs."

    # --- Account / User ---
    ["empty_password_account"]="Lock or set a password: 'sudo passwd -l <user>' (lock) or 'sudo passwd <user>' (set). Empty-password accounts can be SSH'd into with no credentials on some configs."
    ["extra_uid0_account"]="Multiple UID-0 accounts increase attack surface. Demote the duplicate: 'sudo usermod -u 1001 -g 1001 extrauser' after fixing ownership of their files, OR remove if not needed."
    ["no_firewall"]="Install and enable a firewall: 'sudo apt install ufw && sudo ufw default deny incoming && sudo ufw allow ssh && sudo ufw enable'. For richer rules use nftables."
    ["world_writable_file"]="Files with mode 0002 are writable by anyone. 'sudo chmod o-w <path>' or remove the file. Review with 'find / -xdev -perm -0002 -type f'."
    ["world_writable_dir_no_sticky"]="World-writable directory without sticky bit allows any user to delete others' files. 'sudo chmod +t <dir>' or restrict with 'sudo chmod 755 <dir>'."
    ["unowned_file"]="Files with no user/group break permission checks. 'sudo find / -xdev \\( -nouser -o -nogroup \\) -exec chown root:root {} +'."
    ["unexpected_suid"]="SUID binaries grant root to anyone who runs them. Audit with 'find / -perm -4000 -type f'. Remove SUID if not needed: 'sudo chmod u-s <binary>'."
    ["rootkit_signature"]="Run 'sudo rkhunter --check' and 'sudo chkrootkit -q'. Inspect any matches manually. Keep system patched and avoid untrusted binary downloads."

    # --- Service / Process ---
    ["failed_service"]="Investigate: 'systemctl status <service>' and 'journalctl -u <service> --since \"1 hour ago\"'. Restart if needed: 'sudo systemctl restart <service>'."
    ["promiscuous_interface"]="Interface in promiscuous mode is packet sniffing. Run 'sudo ip link set <iface> promisc off' and investigate which process enabled it (check /proc)."
    ["high_cpu_process"]="Identify with 'ps aux --sort=-%cpu | head' or 'top -c'. If miner: kill PID, find persistence (cron, systemd), patch entry point."
    ["excessive_login_failures"]="Brute force in progress. Install fail2ban: 'sudo apt install fail2ban && sudo systemctl enable --now fail2ban'. Inspect banned IPs: 'sudo fail2ban-client status sshd'."
    ["invalid_user_login"]="Credential-stuffing scan. Tighten 'PermitRootLogin no' and 'PasswordAuthentication no'. Install fail2ban with recidive jail."

    # --- Logging ---
    ["log_no_rotation"]="Logs without rotation will fill the disk. Configure /etc/logrotate.d/<service> with rotate, compress, maxage. Test: 'sudo logrotate -d /etc/logrotate.conf'."
    ["auth_log_unreadable"]="auth.log is unreadable — auditing is blind. 'sudo chmod 640 /var/log/auth.log && sudo chown root:adm /var/log/auth.log && sudo usermod -aG adm <user>'."

    # --- Generic ---
    ["general"]="Review the issue and apply appropriate remediation. See script documentation and man pages for the affected subsystem. Re-run the audit after applying changes."

    # --- kernelz: build / install / boot ---
    # Looked up with the category lowercased (get_suggestion), so these keys
    # are lowercase even though critf logs them as BuildToolchain / BuildFail.
    ["buildtoolchain"]="A source build cannot start until the compiler toolchain is present. Run the exact line shown under '↳ Fix:' (it lists only what is missing), then re-run 'kernelz build' — it re-scans and proceeds. kernelz installs them itself the moment it detects them: you only type the sudo password, and the exact line under '↳ Fix:' appears only when it cannot install (no TTY, or the package is not in the repos). Missing flex/bison is what turns into a bare 'flex: not found' halfway through make."
    ["buildfail"]="The compile stopped BEFORE anything was installed — you are still on your current kernel, nothing is broken. Read the first 'make: ***' error above: if it names a missing tool, install it (see BuildToolchain); if it says Killed/Out of memory, retry with fewer jobs ('kernelz build --jobs 2') or a smaller config ('kernelz build --minimal'); if it says 'No rule to make target', the config points at a file this source tree does not have — a distro packaging path like Ubuntu's debian/canonical-certs.pem — and kernelz clears it and retries on its own. Then re-run — the download is cached, so it resumes instead of restarting."
    ["installfail"]="The packages never reached /boot, so no reboot will pick them up. Re-run the install explicitly: 'sudo kernelz build --apply --ver <version>'. If sudo timed out at the password prompt (a common cause), run the whole command under sudo so the prompt is not swallowed."
    ["grubcfg"]="Without a readable grub.cfg the one-shot fallback cannot be armed, so a bad kernel could become the default. Regenerate it: 'sudo update-grub' (Debian/Ubuntu) or 'sudo grub2-mkconfig -o /boot/grub2/grub.cfg' (Fedora), then re-run 'kernelz verified'."
    ["grubentry"]="GRUB could not resolve entries for the running/new kernel, so the boot-once net cannot be armed. Run 'sudo update-grub', confirm the entry exists: 'grep -m1 menuentry /boot/grub/grub.cfg', then 'kernelz recover' to pin the last known-good kernel."
    ["sourcenet"]="kernel.org could not be reached, so the newest version is unknown. Check connectivity ('curl -I https://www.kernel.org'), retry, or pin a version you already know: 'kernelz build --ver 7.3.4'. Offline with the tarball cached? 'kernelz build --ver <ver>' still works from $HOME/linux-build."
    ["upstream"]="The kernel.org release table is unreadable, so 'latest' has nothing to rank. Retry when back online; until then take the distro's own kernel instead: 'kernelz upgrade' (tested and security-updated) or 'kernelz best' to see the pick."
    ["target"]="The requested version/selector is not usable as given. Use 'kernelz build --ver X.Y.Z' (or --lts), and note 'kernelz latest' deliberately refuses --ver because it picks its own target — drop the flag there."
    ["confirm"]="The run stopped at the confirmation prompt instead of doing 30-90 minutes of work unasked. Re-run with '-y' to answer yes: 'sudo kernelz build -y'. Use '--dry-run' first to review the plan without building."
    ["privileges"]="Installing a kernel or changing GRUB needs root. Re-run with sudo: 'sudo kernelz <subcommand>'. Without it kernelz still reports (read-only), it just cannot change anything."
    ["initrd"]="That kernel has no initramfs, so it cannot boot your root filesystem. Rebuild it: 'sudo mkinitramfs -o /boot/initrd.img-<ver> <ver>' (Debian/Ubuntu) or 'sudo dracut --force' (Fedora), then re-check with 'kernelz status'."
    ["secureboot"]="Secure Boot is on and the kernel is unsigned/custom, so the firmware may refuse modules or the image. Either enroll a signing key ('mokutil --import' + build with CONFIG_MODULE_SIG), disable Secure Boot in firmware, or run a distro-signed repo kernel: 'kernelz upgrade'."
    ["pending"]="A kernel install is half-applied: the package landed but the system came back on the old kernel. Run 'kernelz verified' to see why it was not promoted, then 'kernelz recover' (re-pin last good) or 'kernelz upgrade' to finish cleanly."
    ["stalemodule"]="This copy of the suite is out of step — lib/kernelbest.sh is missing a function the tool calls, so part of the analysis was skipped. Update the clone: 'git -C <install-dir> pull --ff-only', then re-run the command."
    ["binmissing"]="A tool the boot chain depends on is absent, so kernel/initramfs/GRUB steps would fail. Install what owns it: 'sudo apt install initramfs-tools' (mkinitramfs/lsinitramfs), 'sudo apt install grub-efi-amd64' (update-grub/grub-mkconfig), or 'sudo apt install kmod' (depmod/modprobe)."
    ["downgrade"]="The requested kernel is OLDER than the one running, so this would be a downgrade. Confirm that is intended and add --force, or list what is installed: 'kernelz status'."
    ["install"]="The package install failed and nothing changed — you are still on your current kernel. Read the manager's own error above (lock held, no space, or a held package), fix that one thing, then re-run. 'sudo kernelz fix --apply' repairs a broken dpkg/apt state."
    ["cleanup"]="Old kernels/packages could not be removed, usually because a hold or dependency blocks them. Inspect holds: 'apt-mark showhold'; release one with 'apt-mark unhold <pkg>', then 'kernelz cleanup' again. /boot keeps filling until this succeeds."
    ["verify"]="The install ran but the expected image never appeared in /boot, so nothing was promoted. Check the package manager's output above, then 'kernelz status' to list what actually landed and 'sudo kernelz build --apply --ver <ver>' to retry."
    ["verifyfail"]="The new kernel did not boot healthy — but the fallback worked and you are safe on your current kernel. Diagnose: './bootz' (boot errors), then either fix the cause and retry or stay put: 'kernelz protect' holds the working one."
    ["recover"]="Recovery could not find the target kernel's image or GRUB entry. Boot any remaining kernel (GRUB → Advanced options), then 'sudo update-grub' and 'kernelz recover'. If nothing boots, use a live USB and chroot."
    ["aptdeps"]="apt has unmet dependencies, which will make any kernel upgrade fail. Repair first: 'sudo apt-get -f install -y', then 'kernelz upgrade'."
    ["dpkgbroken"]="The dpkg database has unfinished installs, so kernel postinst hooks (initramfs, GRUB) would fail mid-way. Rebuild the state: 'sudo dpkg --configure -a && sudo apt-get -f install -y' — 'kernelz fix --apply' runs exactly that."
    ["pkgmissing"]="A package required by the kernel/boot pipeline is absent. Install it with the line under '↳ Fix:' — 'kernelz fix' names every one and 'kernelz fix --apply' installs them."
    ["holdmissing"]="The running kernel is not protected, so 'apt upgrade' could remove it. Fix: 'sudo kernelz protect' — it installs the meta-package, apt-mark holds the running kernel, and simulates removal to prove it sticks."
    ["bootspace"]="There is not enough room for a new kernel's image+initramfs, so the install will fail part-way. Free space first: 'kernelz cleanup' previews a safe purge of superseded kernels, or move /home off a full /boot disk."
    ["cpuvuln"]="CPU mitigation gaps (Spectre/Meltdown class) — a newer kernel usually carries the fixed microcode mitigations. Run 'kernelz' to compare, and check current exposure: 'kernelz study' lists every mitigation on/off."
    ["gpudriver"]="The GPU driver is out of sync with the kernel — on NVIDIA this means a black screen after reboot. Rebuild it for the new kernel before rebooting: './driverz' (dkms status), and 'sudo dkms autoinstall'."
    ["dkms"]="DKMS modules are out of sync with the running kernel, so third-party drivers (nvidia, wireguard, zfs) will not load. Rebuild: 'sudo dkms autoinstall' or reinstall the module package; './driverz' cross-checks each one."
    ["preflight"]="A preflight check blocked the run so nothing was half-changed. Read the line above for the specific check, fix exactly that, then re-run the same command."

    # --- Inferred categories (from lib/common.sh category inference) ---
    ["missing_tool"]="Install the missing helper, then re-run: 'sudo apt install <package>' — run './depz' to see every optional helper the suite wants and what it maps to."
    ["insufficient_privileges"]="Some checks need root. Re-run with sudo: 'sudo ./<tool>'. Without it the tool degrades gracefully but cannot see everything."
    ["memory_pressure"]="Memory is tight. Check what is resident: './memoryz'. Drop caches or stop a heavy process, and watch swap: 'swapon --show'."
    ["cpu_thermal"]="The CPU is hot or throttling. Check frequencies and thermals: './cpuz'. Improve airflow or clean the dust."
    ["disk_health"]="Check the drive: './diskz' for SMART and I/O errors, './filez' for what is filling it. Back up before running any repair."
    ["network_issue"]="Diagnose the path: './networkz' for interface/DNS/latency, './portz' for listening services, './dnsz' for name resolution."
    ["exposure"]="A service is reachable beyond localhost. Bind it to 127.0.0.1 or restrict it with the firewall: 'sudo ufw deny <port>'. Audit with './portz'."
    ["device_issue"]="A device is unbound or lacks firmware. List what the kernel sees: './driverz' (and './usbz' for USB, './pciz' for PCI)."
    ["gpu_issue"]="GPU health and VRAM pressure: './gpuz'. If VRAM is full, close other GPU users or lower their memory limit."
    ["kernel_issue"]="Kernel-level problem. Read the boot story with './bootz --boot -1', and study it with './kernelz' (safe upgrade, GRUB fallback)."
    ["failed_service"]="A unit will not start. Read why: 'sudo systemctl status <unit>' and 'sudo journalctl -u <unit> -n 50'. Then './bootz' for the rest."
    ["scheduled_task"]="Review what is scheduled and when: './cronz'. Confirm each timer is intentional and runs as the right user."
    ["process_issue"]="Something is stuck or leaking. Find it with './topz' and './threadz'; './slowz' ranks what is actually waiting on I/O."
    ["tls_expiry"]="A certificate is expiring or already expired. Renew it, then verify: 'openssl x509 -enddate -noout -in <cert>'. Audit with './sshauditz'."
    ["package_issue"]="The package database is unhappy. Check what is on hold and what is broken: 'apt list --held', 'dpkg --audit', and './kernelz fix'."
    ["clock_drift"]="The clock is off, which breaks logs, TLS and cron. Check it: 'timedatectl status' and 'chronyc tracking'."
    ["printer_issue"]="Printer trouble: './printerz' for CUPS state, queue and USB. Reset the queue with 'sudo cancel -a' then 'sudo lpstat -t'."
    ["auth_issue"]="Authentication or credential problem. Audit SSH and keys with './sshauditz', and hunt leaked credentials with './secretz'."
    ["file_permissions"]="Ownership or mode is wrong. Check with 'ls -l' and fix narrowly: 'sudo chown user:group <file>' or 'chmod 600 <file>'. Audit with './filez'."
    ["container_issue"]="Container networking or config problem: './portz' shows published ports, and Docker can bypass ufw — check with 'sudo iptables -L DOCKER-USER'."
    ["log_health"]="Log files are unreadable or filling the disk. Check: 'sudo journalctl --disk-usage', 'sudo logrotate -d /etc/logrotate.conf'."
)

get_suggestion() {
    local category="$1"
    local key="${category,,}"   # case-insensitive lookup
    if [[ -n "${SUGGESTION_CATALOG[$key]:-}" ]]; then
        printf "%s\n" "${SUGGESTION_CATALOG[$key]}"
    else
        printf "Review and remediate based on the affected subsystem. Consult upstream docs and CIS benchmarks.\n"
    fi
}

# Print all known suggestion keys (for --help)
suggestion_keys() {
    printf '%s\n' "${!SUGGESTION_CATALOG[@]}" | sort
}


# ---------- "what to run next" prescription router ----------
# category → "tool|reason". When a scan logs findings, emit_next_steps()
# recommends the exact follow-up tools so the user always knows what's next.
declare -A NEXT_TOOL_MAP=(
    ["BootSpace"]="kernelz|disk space is blocking kernel installs — kernelz fix audits the toolchain"
    ["Pending"]="kernelz|a kernel update is half-applied — finish it with: kernelz verify"
    ["GrubEntry"]="kernelz|GRUB entries are inconsistent — kernelz (status) to inspect, kernelz recover if booting"
    ["GrubDefault"]="kernelz|GRUB default not on a known-good kernel — kernelz recover pins it"
    ["GrubCfg"]="kernelz|grub config unreadable — run with sudo or kernelz recover"
    ["KernelMeta"]="kernelz|kernel meta-package missing — kernelz protect fixes apt tracking"
    ["HoldMissing"]="kernelz|running kernel unprotected from apt — kernelz protect"
    ["PkgMissing"]="kernelz fix|a required package is absent — kernelz fix names and installs them"
    ["BuildToolchain"]="kernelz build|compiler toolchain incomplete for source builds — kernelz build installs them for you before downloading"
    ["BuildFail"]="kernelz build|compile stopped before anything was installed — first 'make: ***' error above is the cause; --jobs 2 for OOM"
    ["InstallFail"]="kernelz build|packages never reached /boot — retry with: sudo kernelz build --apply --ver <version>"
    ["Confirm"]="kernelz build|stopped at the confirmation prompt — re-run with -y to build, or --dry-run to only review the plan"
    ["SourceNet"]="kernelz build|kernel.org unreachable — retry online, or pin a known version: kernelz build --ver X.Y.Z"
    ["Upstream"]="kernelz|kernel.org's release table unreadable — take the distro kernel instead: kernelz upgrade"
    ["Target"]="kernelz build|bad version/selector — kernelz build --ver X.Y.Z (or --lts); latest picks its own target"
    ["Privileges"]="kernelz|this action needs root — re-run with sudo: sudo kernelz <subcommand>"
    ["Install"]="kernelz|package install failed, nothing changed — read the manager's error above, then retry"
    ["Verify"]="kernelz status|install ran but no image landed in /boot — kernelz status lists what actually installed"
    ["VerifyFail"]="bootz|new kernel failed its one boot and fell back — ./bootz shows the boot errors to fix"
    ["Recover"]="kernelz recover|recovery target unresolved — kernelz recover re-pins the last known-good kernel"
    ["Initrd"]="kernelz|kernel has no initramfs and cannot boot — rebuild it, then kernelz status to confirm"
    ["SecureBoot"]="kernelz|unsigned kernel under Secure Boot — enroll a key, disable it, or run a signed repo kernel"
    ["BinMissing"]="kernelz fix|a boot-chain tool is absent — kernelz fix names the package that provides it"
    ["Cleanup"]="kernelz cleanup|old kernels could not be removed — kernelz cleanup previews a safe purge"
    ["Downgrade"]="kernelz status|requested kernel is older than the running one — kernelz status shows what you run"
    ["AptDeps"]="kernelz fix|apt has unmet dependencies blocking upgrades — kernelz fix --apply"
    ["DpkgBroken"]="kernelz fix|dpkg database unfinished — kernelz fix --apply repairs it"
    ["Dkms"]="driverz|dkms modules out of sync with the running kernel — driverz cross-checks"
    ["Firmware"]="driverz|firmware failed to load — driverz --events names the exact apt package"
    ["DriverMissing"]="driverz|hardware has no driver — driverz gives per-chip install playbooks"
    ["DriverUnbound"]="driverz|kernel module idle, not bound — driverz shows the modprobe fix"
    ["NetFirmware"]="driverz --net|network card missing firmware — driverz --net has the playbook"
    ["NetDriver"]="driverz --net|interface has no driver — driverz --net to diagnose the NIC"
    ["GPU"]="driverz --net|GPU/driver stack issue — driverz video section covers nvidia/nouveau"
    ["CpuVuln"]="kernelz|CPU mitigations missing — a newer kernel usually fixes this (kernelz)"
    ["no_firewall"]="firewallz|no active firewall — firewallz audits all backdoors"
    ["wildcard_db_exposed"]="portz|database exposed on all interfaces — portz to see who can reach it"
    ["wildcard_listener_generic"]="portz|service bound to 0.0.0.0 — portz maps exposure, firewallz blocks"
    ["dev_server_exposed"]="portz|dev server exposed publicly — portz to confirm, firewallz to bind"
    ["docker_published_wildcard"]="portz|docker published ports bypass firewall — portz lists mappings"
    ["ssh_root_login"]="sshauditz|SSH hardening gaps — sshauditz gives the config diff"
    ["ssh_password_auth"]="sshauditz|SSH allows passwords — sshauditz for key-only migration"
    ["ssh_empty_passwords"]="sshauditz|empty-password SSH logins — sshauditz + abusez"
    ["failed_service"]="logz|services failing — logz shows the recent error stream"
    ["FailedUnit"]="logz|failed systemd units — logz (or bootz) for cause and journal"
    ["PriorBoot"]="bootz|previous boot had errors — bootz --boot -1 for the full story"
    ["promiscuous_interface"]="networkz|NIC in promiscuous mode — networkz to trace why"
    ["wifi"]="wifiz|a wireless fault was found — wifiz shows the live signal, channel and rfkill state"
    ["net"]="networkz|a network fault was found — networkz shows the live interfaces, DNS and routes"
    ["disk"]="diskz|a disk fault was found — diskz shows the drive health and SMART data"
    ["mem"]="memoryz|a memory fault was found — memoryz shows what is eating the RAM"
    ["svc"]="bootz|a service fault was found — bootz shows the failed units and why they died"
    ["sys"]="bugz|a system-level fault was found — bugz names it and points at the fix"
    ["high_cpu_process"]="topz|a process is eating CPU — topz shows it at a glance"
    ["zombie_threads"]="topz|thread/process buildup — topz + threadz to see who leaks"
    ["browser_cred_perms"]="browserz|browser credential exposure — browserz audit + privacy score"
    ["browser_cookie_perms"]="browserz|cookie store perms — browserz flags credential risks"
    ["shadow_perms"]="securityz|account file perms — full re-scan with securityz"
    ["sysctl_unhardened"]="hardenz|kernel sysctls unhardened — hardenz --dry-run shows fixes"
    ["world_writable_file"]="securityz|world-writable files — securityz full audit"
    ["unexpected_suid"]="securityz|unexpected SUID binaries — securityz (and rkhunter)"
    ["rootkit_signature"]="securityz|possible rootkit indicators — securityz + rkhunter NOW"
    ["excessive_login_failures"]="abusez|brute-force pattern — abusez builds the evidence dossier"
    ["invalid_user_login"]="abusez|login probing — abusez aggregates attacker history"
    ["log_no_rotation"]="logz|logs growing unbounded — logz shows what to rotate"
    ["KernelPanic"]="kernelz|kernel panic/oops captured — kernelz studies the kernel; crashz bundle exports the evidence"
    ["MCE"]="kernelz|machine-check hardware errors — crashz bundle + bootz --boot -1 for the record"
    ["GpuHang"]="driverz|GPU hang/reset in the journal — driverz covers the video stack"
    ["Thermal"]="cpuz|thermal criticals — cpuz shows live temps and throttling"
    ["OOM"]="memoryz|process killed by OOM — memoryz finds the eaters"
    ["HungTask"]="slowz|tasks blocked for minutes — slowz ranks what waits on I/O"
    ["DiskIO"]="diskz|disk I/O errors — diskz checks SMART health"
    ["Unclean"]="bootz|previous boot ended abruptly — bootz --boot -1 for the final minutes"
    ["Segfault"]="debugz|segfault/core dumps — debugz inspects crashing binaries"
    ["DesktopCrash"]="logz|desktop/display crashed — logz shows the app error stream"
    ["PkgChange"]="crashz|package updates correlate with crashes — crashz ranks the evidence"
    # server conversion — every gap these name is closed by one command
    ["HeadlessBoot"]="serverz apply|boots to a desktop — serverz switches it to multi-user headless boot"
    ["GuiRunning"]="serverz apply|display manager running — serverz stops and disables it"
    ["ssh_not_enabled"]="serverz apply|SSH won't survive a reboot — serverz enables and verifies it first"
    ["ssh_not_running"]="serverz apply|SSH is down — serverz starts it before touching the GUI"
    ["ssh_missing"]="serverz apply|no OpenSSH installed — serverz installs it as step one"
    ["NoAutoUpdates"]="serverz apply|auto security updates off — serverz arms the apt timers"
    ["PerfGovernor"]="serverz apply|CPU governor powersave — serverz pins performance at every boot"
    ["PerfSwap"]="serverz apply|swappiness too high — serverz sets it to 10 for a code/LLM box"
    ["PerfInotify"]="serverz apply|inotify watch ceiling too low — serverz raises it to 524288"
    ["PerfBacklog"]="serverz apply|connection backlog tiny — serverz raises somaxconn to 4096"
    ["PerfFileHandles"]="serverz apply|file-handle ceiling too low — serverz raises nofile to 65535"
    ["DesktopServices"]="serverz apply|desktop daemons wasting RAM — serverz stops and disables them"
    ["GpuPersistence"]="serverz apply|GPU persistence off — serverz turns it on for faster inference spin-up"
    ["Storage"]="cleanupz|root filesystem filling up — cleanupz reclaims space safely"
)

# manual push from any tool: suggest_tool firewallz "no firewall rules found"
declare -a _SUGGEST_EXTRA=()
suggest_tool() { [[ $# -ge 1 ]] && _SUGGEST_EXTRA+=("$1|$2"); return 0; }

emit_next_steps() {
    [[ "${JSON_OUT:-0}" -eq 1 ]] && return 0
    local -A want=()          # tool|reason → score
    local entry cat tool reason key
    for entry in "${CRITICAL_ISSUES[@]:-}"; do
        [[ -z "$entry" ]] && continue
        cat="${entry%%|*}"
        if [[ -n "${NEXT_TOOL_MAP[$cat]:-}" ]]; then
            tool="${NEXT_TOOL_MAP[$cat]%%|*}"; reason="${NEXT_TOOL_MAP[$cat]#*|}"
            want["$tool|$reason"]=1
        fi
    done
    for entry in "${WARN_ENTRIES[@]:-}"; do
        [[ -z "$entry" ]] && continue
        cat="${entry%%|*}"
        if [[ -n "${NEXT_TOOL_MAP[$cat]:-}" ]]; then
            tool="${NEXT_TOOL_MAP[$cat]%%|*}"; reason="${NEXT_TOOL_MAP[$cat]#*|}"
            key="$tool|$reason"; [[ -z "${want[$key]:-}" ]] && want["$key"]=0
        fi
    done
    for entry in "${_SUGGEST_EXTRA[@]:-}"; do
        [[ -z "$entry" ]] && continue
        want["$entry"]=${want["$entry"]:-0}
    done
    (( ${#want[@]} == 0 )) && return 0
    printf "\n  ${C_BOLD}${C_BLUE}━━━ WHAT TO DO NEXT ━━━${C_RESET}\n"
    local shown=0
    for key in "${!want[@]}"; do
        [[ $shown -ge 6 ]] && break
        tool="${key%%|*}"; reason="${key#*|}"
        printf "    ${C_GREEN}→${C_RESET} ${C_BOLD}./%s${C_RESET} ${C_DIM}— %s${C_RESET}\n" "$tool" "$reason"
        shown=$((shown+1))
    done
    printf "  ${C_DIM}deep history: tail -40 ~/.security-logs/errors.txt · or run ./nextz anytime${C_RESET}\n"
}

# ---------- JSON & Verdict Output ----------
add_json_field() {
    local key="$1" val="$2" is_raw="${3:-0}"
    if [[ "$is_raw" -eq 1 ]]; then
        JSON_FIELDS+=("\"$key\":$val")
    else
        local escaped="${val//\\/\\\\}"
        escaped="${escaped//\"/\\\"}"
        escaped="${escaped//$'\n'/\\n}"
        JSON_FIELDS+=("\"$key\":\"$escaped\"")
    fi
}

# Emit a one-liner explanation block before the verdict
emit_critical_one_liners() {
    [[ ${#CRITICAL_ISSUES[@]} -eq 0 ]] && return 0
    [[ "${JSON_OUT:-0}" -eq 1 ]] && return 0

    section "CRITICAL ISSUES — ONE-LINER EXPLANATIONS"
    printf "${C_DIM}Each critical finding below explains the problem and the immediate fix.${C_RESET}\n"
    local i=0
    for entry in "${CRITICAL_ISSUES[@]}"; do
        i=$((i + 1))
        IFS='|' read -r cat msg fix <<< "$entry"
        printf "\n  ${C_RED}${C_BOLD}[%d]${C_RESET} ${C_BOLD}[%-22s]${C_RESET} %s\n" "$i" "$cat" "$msg"
        if [[ -n "$fix" ]]; then
            printf "      ${C_GREEN}↳ Fix:${C_RESET} %s\n" "$fix"
        fi
    done

    # Group by category and show detailed remediation once per category
    printf "\n${C_DIM}── Detailed remediation by category ──${C_RESET}\n"
    local seen_categories=""
    for entry in "${CRITICAL_ISSUES[@]}"; do
        IFS='|' read -r cat msg fix <<< "$entry"
        # Skip category "General" — no specific guidance
        [[ "$cat" == "General" || -z "$cat" ]] && continue
        # Skip duplicates
        [[ " $seen_categories " == *" $cat "* ]] && continue
        seen_categories="$seen_categories $cat"

        local detailed
        detailed=$(get_suggestion "$cat")
        printf "\n  ${C_CYAN}${C_BOLD}[%s]${C_RESET}\n" "$cat"
        while IFS= read -r line; do
            printf "    ${C_DIM}•${C_RESET} %s\n" "$line"
        done <<< "$detailed"
    done
}

# Emit one-liner explanations for warnings (less verbose than critical)
emit_warning_one_liners() {
    [[ ${#WARN_ENTRIES[@]} -eq 0 ]] && return 0
    [[ "${JSON_OUT:-0}" -eq 1 ]] && return 0

    section "WARNING DETAILS — SUGGESTIONS"
    printf "${C_DIM}Review each warning below; the suggestion column describes next steps.${C_RESET}\n"
    local i=0
    for entry in "${WARN_ENTRIES[@]}"; do
        i=$((i + 1))
        IFS='|' read -r cat msg sug <<< "$entry"
        printf "\n  ${C_YELLOW}${C_BOLD}[%d]${C_RESET} ${C_BOLD}[%-22s]${C_RESET} %s\n" "$i" "$cat" "$msg"
        if [[ -n "$sug" ]]; then
            printf "      ${C_GREEN}↳ Suggestion:${C_RESET} %s\n" "$sug"
        fi
    done
}

# ---------- findings chart ----------
# Every tool that logs findings through critf/warnf ends up with the same
# two arrays. Drawing the breakdown here means all 20+ tools get a chart of
# their own results for free, and they all look identical.
chart_findings() {
    chart_suppressed && return 0
    local n_crit=0 n_warn=0
    (( ${#CRITICAL_ISSUES[@]} )) && n_crit=${#CRITICAL_ISSUES[@]}
    (( ${#WARN_ENTRIES[@]} )) && n_warn=${#WARN_ENTRIES[@]}
    (( n_crit + n_warn == 0 )) && return 0

    # Group by category.
    local -A cats=()
    local e cat
    for e in "${CRITICAL_ISSUES[@]:-}"; do
        [[ -z "$e" ]] && continue
        cat="${e%%|*}"
        cats["$cat"]=$(( ${cats[$cat]:-0} + 1 ))
    done
    for e in "${WARN_ENTRIES[@]:-}"; do
        [[ -z "$e" ]] && continue
        cat="${e%%|*}"
        cats["$cat"]=$(( ${cats[$cat]:-0} + 1 ))
    done
    (( ${#cats[@]} == 0 )) && return 0

    section "FINDINGS BREAKDOWN"
    local -a pairs=()
    for cat in "${!cats[@]}"; do pairs+=("$cat"$'\t'"${cats[$cat]}"); done
    printf '%s\n' "${pairs[@]}" | sort -t$'\t' -k2 -gr | chart_hbars

    # A severity split ring — but only when there is a critical share to show.
    # An empty ring at 0% is just four blank lines, so say it in words instead.
    local total=$(( n_crit + n_warn ))
    if (( n_crit > 0 )); then
        local pct=$(( n_crit * 100 / total ))
        printf "\n"
        chart_donut "$pct" "critical share"
        printf "  %s%d critical%s  ·  %s%d warning%s  ·  %s%d total%s\n" \
            "$C_RED" "$n_crit" "$C_RESET" "$C_YELLOW" "$n_warn" "$C_RESET" \
            "$C_DIM" "$total" "$C_RESET"
    else
        printf "\n  %s%d warning%s  ·  %s%d total%s  ·  %sno critical findings%s\n" \
            "$C_YELLOW" "$n_warn" "$C_RESET" "$C_DIM" "$total" "$C_RESET" \
            "$C_GREEN" "$C_RESET"
    fi
}

# ============================================================================
# AUTO-PROVISION — a missing dependency gets installed, not reported
# ----------------------------------------------------------------------------
# The suite's rule: a tool must never die with "command not found" halfway
# through a report, and must never stop to ask about a gap that has only one
# answer. Declare what the tool cannot run without; this maps the gap to a
# package, installs it on whatever package manager the box has, and re-checks.
#
#   ensure_cmds gawk                  # command and package share a name
#   ensure_cmds "convert=imagemagick" # command=package when they differ
#
# Returns 0 when everything is present (before or after the install) and 1
# when it could not be provided — no known package manager, or sudo with no
# TTY to type a password — after printing the exact line to run. It reports
# nothing beyond that: severity is the CALLER's decision, because a missing
# tool that degrades one section is a warning and one that stops everything
# is a critical.
# ============================================================================
ensure_cmds() {
    local spec cmd pkg run="" mgr="" out="" line rc=0
    local -a missing=() still=()
    (( $# )) || return 0
    for spec in "$@"; do
        cmd="${spec%%=*}"
        pkg="$cmd"; [[ "$spec" == *=* ]] && pkg="${spec#*=}"
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$pkg")
    done
    (( ${#missing[@]} == 0 )) && return 0

    if   command -v apt-get >/dev/null 2>&1; then mgr=apt-get
    elif command -v dnf      >/dev/null 2>&1; then mgr=dnf
    elif command -v pacman   >/dev/null 2>&1; then mgr=pacman
    fi
    [[ $EUID -ne 0 ]] && command -v sudo >/dev/null 2>&1 && run="sudo"

    info "missing tool(s): ${missing[*]} — installing them now"
    case "$mgr" in
        apt-get) out=$($run apt-get install -y "${missing[@]}" 2>&1) ;;
        dnf)     out=$($run dnf install -y "${missing[@]}" 2>&1) ;;
        pacman)  out=$($run pacman -S --noconfirm "${missing[@]}" 2>&1) ;;
    esac
    rc=$?

    for spec in "$@"; do
        cmd="${spec%%=*}"
        command -v "$cmd" >/dev/null 2>&1 || still+=("$cmd")
    done
    if (( ${#still[@]} == 0 )); then
        ok "installed: ${missing[*]}"
        return 0
    fi
    # Hand the caller the exact line and the manager's own last words — it
    # decides how loud to be about it.
    case "$mgr" in
        apt-get) line="${run:+$run }apt-get install -y ${still[*]}" ;;
        dnf)     line="${run:+$run }dnf install -y ${still[*]}" ;;
        pacman)  line="${run:+$run }pacman -S --noconfirm ${still[*]}" ;;
        *)       line="install them with your package manager: ${still[*]}" ;;
    esac
    (( rc != 0 )) && [[ -n "$out" ]] && printf '%s\n' "$out" | tail -3 | sed 's/^/  /'
    printf "  ${C_DIM}↳ could not install — run it yourself: %s${C_RESET}\n" "$line"
    return 1
}

emit_verdict() {
    # if a run-comparison capture is still open, drain it NOW so the tee
    # coprocess can never paint bytes after the shell prompt (fd-order race)
    if declare -F run_comparison_finalize >/dev/null 2>&1 && [[ -n "${COMPARISON_TEMP_FILE:-}" && -z "${COMPARISON_FINALIZED:-}" ]]; then
        COMPARISON_FINALIZED=1
        exec 1>&3 3>&- 2>/dev/null || true
        sleep 0.15
    fi
    local end_ts elapsed exit_code=0
    end_ts=$(date +%s)
    elapsed=$((end_ts - START_TS))

    # Append JSON fields for logged issues (so JSON consumers can see what was found)
    if [[ ${#CRITICAL_ISSUES[@]} -gt 0 ]]; then
        local crit_json
        crit_json=$(printf '%s\n' "${CRITICAL_ISSUES[@]}" | jq -R . | jq -s . 2>/dev/null) || crit_json='[]'
        add_json_field "critical_issues" "$crit_json" 1
    else
        add_json_field "critical_issues" "[]" 1
    fi
    if [[ ${#WARN_ENTRIES[@]} -gt 0 ]]; then
        local warn_json
        warn_json=$(printf '%s\n' "${WARN_ENTRIES[@]}" | jq -R . | jq -s . 2>/dev/null) || warn_json='[]'
        add_json_field "warning_entries" "$warn_json" 1
    else
        add_json_field "warning_entries" "[]" 1
    fi
    add_json_field "error_log" "$ERROR_LOG" 0
    add_json_field "warning_log" "$WARNING_LOG" 0

    if [[ "${JSON_OUT:-0}" -eq 1 ]]; then
        _j='{"timestamp":"'"$TIMESTAMP"'","hostname":"'"$HOSTNAME_SHORT"'"'
        for f in "${JSON_FIELDS[@]}"; do
            _j+=','"$f"
        done
        _j+=',"warnings":'"$WARNINGS"',"critical":'"$CRITICAL"',"duration_s":'"$elapsed"'}'
        json_out_line "$_j"
    else
        section "VERDICT"
        if (( CRITICAL > 0 )); then
            printf "  ${C_RED}${C_BOLD}CRITICAL${C_RESET}: %d critical, %d warning%s found\n" "$CRITICAL" "$WARNINGS" "$( [[ $WARNINGS -eq 1 ]] && echo "" || echo "s" )"
            exit_code=2
        elif (( WARNINGS > 0 )); then
            printf "  ${C_YELLOW}${C_BOLD}WARNING${C_RESET}: %d warning%s, no critical issues\n" "$WARNINGS" "$( [[ $WARNINGS -eq 1 ]] && echo "" || echo "s" )"
            exit_code=1
        else
            printf "  ${C_GREEN}${C_BOLD}HEALTHY${C_RESET}: no issues detected\n"
            exit_code=0
        fi
        printf "  ${C_DIM}Scan completed in %ds at %s${C_RESET}\n\n" "$elapsed" "$(date '+%H:%M:%S')"

        # Findings chart — every tool that logs findings gets one.
        chart_findings

        # Pointer to logs
        if (( CRITICAL > 0 )) || (( WARNINGS > 0 )); then
            printf "  ${C_DIM}Full logs (append-only): ${C_RESET}${C_CYAN}%s${C_RESET}\n" "$ERROR_LOG"
            printf "  ${C_DIM}Warnings log:            ${C_RESET}${C_CYAN}%s${C_RESET}\n\n" "$WARNING_LOG"
        fi

        # Detailed one-liner explanations BEFORE the verdict
        emit_critical_one_liners
        emit_warning_one_liners
        emit_next_steps
        printf "\n"
    fi

    if [[ "${WATCH_INTERVAL:-0}" -gt 0 ]] && [[ "${JSON_OUT:-0}" -eq 0 ]]; then
        trap 'exit 0' INT TERM
        while true; do
            sleep "$WATCH_INTERVAL"
            printf "\n${C_DIM}── refresh ──${C_RESET}\n"
            START_TS=$(date +%s)
            exec "$0" "${ARGS[@]}"
        done
    fi

    # ONE-PAGE MODE: draw the single screen and open the letter menu instead
    # of dumping the report. No-op unless this run was paged (lib/page.sh).
    if declare -F pg_finish >/dev/null 2>&1; then pg_finish "$exit_code" || true; fi

    exit "$exit_code"
}

# ============================================================================
# UPDATE CHECK — is the local copy older than the published one?
# ----------------------------------------------------------------------------
# The suite is a git clone. A clone that has fallen behind runs OLD code: a
# bug that was already fixed upstream still misbehaves, and a new tool is
# simply missing. Nobody notices until something breaks in a confusing way.
#
# So before a tool does its work, compare the local HEAD with the upstream
# one and say so. The check is RATE LIMITED — at most one network round trip
# per HELPZ_UPDATE_INTERVAL hours (default 24) — so it costs one cheap
# `git ls-remote` a day, not one per command.
#
# Everything here is best-effort and silent on failure: no network, no git,
# a detached HEAD, a non-repo directory or a machine with no clone at all
# means the check is skipped. A tool must never fail because a version
# check could not run.
#
# With HELPZ_UPDATE_AUTO=1 (the default) the pull is DONE for the user:
# fast-forward only, and only on a clean tree, so local work is never
# overwritten and no merge commit is ever created. Under sudo the pull is
# deliberately NOT attempted — root-owned files in the user's .git are a
# trap that breaks the next `git pull` — so the warning is printed instead.
#
# Escape hatches:
#   HELPZ_NO_UPDATE_CHECK=1     never check
#   HELPZ_UPDATE_INTERVAL=6     check every 6 hours instead of 24
#   HELPZ_UPDATE_AUTO=0         warn, but never pull
#   HELPZ_FORCE_UPDATE_CHECK=1  check now, ignoring the rate limit
# ============================================================================
_SUITE_REPO_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd 2>/dev/null)"

suite_update_check() {
    [[ "${HELPZ_NO_UPDATE_CHECK:-0}" -eq 1 ]] && return 0
    [[ "${JSON_OUT:-0}" -eq 1 ]] && return 0

    local repo="$_SUITE_REPO_DIR"
    [[ -n "$repo" && -d "$repo/.git" ]] || return 0
    command -v git >/dev/null 2>&1 || return 0

    # Is the clone dirty? Asked BEFORE anything is written, so our own
    # bookkeeping can never be mistaken for the user's local work.
    # Only TRACKED changes count: a fast-forward never clobbers an untracked
    # file, and the suite's own reports/history live untracked in the repo.
    local dirty=0
    [[ -n "$(git -C "$repo" status --porcelain --untracked-files=no 2>/dev/null)" ]] && dirty=1

    local interval="${HELPZ_UPDATE_INTERVAL:-24}"
    [[ "$interval" =~ ^[0-9]+$ ]] || interval=24
    # The bookkeeping file lives inside .git, so `git status` can never see
    # it and mistake our own bookkeeping for the user's local work.
    local stamp_file
    if [[ -d "$repo/.git" ]]; then
        stamp_file="$repo/.git/helpz-update-check"
    else
        stamp_file="${LOG_DIR:-$HOME/.security-logs}/.update-check"
    fi
    local now; now=$(date +%s)

    # Rate limit: one network round trip per interval, not per command.
    if [[ "${HELPZ_FORCE_UPDATE_CHECK:-0}" -ne 1 && -r "$stamp_file" ]]; then
        local last; last=$(cat "$stamp_file" 2>/dev/null || echo 0)
        [[ "$last" =~ ^[0-9]+$ ]] || last=0
        (( now - last < interval * 3600 )) && return 0
    fi
    # Record the attempt up front: a machine with no network must not turn
    # every single command into a timeout.
    mkdir -p "$(dirname "$stamp_file")" 2>/dev/null
    printf '%s' "$now" > "$stamp_file" 2>/dev/null
    local remote branch
    remote=$(git -C "$repo" remote 2>/dev/null | head -1)
    [[ -n "$remote" ]] || return 0
    branch=$(git -C "$repo" rev-parse --abbrev-ref HEAD 2>/dev/null)
    [[ -n "$branch" && "$branch" != "HEAD" ]] || return 0

    # Cheap check first: `ls-remote` transfers a few hundred bytes and tells
    # us whether upstream HEAD differs from ours at all.
    # GIT_TERMINAL_PROMPT / BatchMode keep a missing key or an SSH passphrase
    # from turning this into a HANG — a tool that waits for a password is
    # worse than a tool that says nothing.
    local remote_sha local_sha
    remote_sha=$(GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/true \
                 timeout 20 git -c core.askPass=true -c credential.helper= \
                 -C "$repo" ls-remote "$remote" HEAD 2>/dev/null | awk 'NR==1{print $1}')
    local_sha=$(git -C "$repo" rev-parse HEAD 2>/dev/null)
    [[ -n "$remote_sha" && -n "$local_sha" ]] || return 0
    [[ "$remote_sha" != "$local_sha" ]] || return 0

    # It differs — now work out HOW MUCH, which needs the objects.
    GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/true \
        timeout 180 git -c core.askPass=true -c credential.helper= \
        -C "$repo" fetch --quiet --no-tags "$remote" 2>/dev/null || true
    local behind
    behind=$(git -C "$repo" rev-list --count "HEAD..$remote/$branch" 2>/dev/null)
    [[ "$behind" =~ ^[0-9]+$ ]] || behind=0
    (( behind > 0 )) || return 0

    local b='' y='' g='' r=''
    if [[ -t 2 ]]; then b=$'\033[1m'; y=$'\033[33m'; g=$'\033[32m'; r=$'\033[0m'; fi

    if [[ "${HELPZ_UPDATE_AUTO:-1}" -eq 1 && $dirty -eq 0 && $EUID -ne 0 ]]; then
        if GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/true \
           timeout 300 git -c core.askPass=true -c credential.helper= \
           -C "$repo" pull --ff-only "$remote" "$branch" >/dev/null 2>&1; then
            printf "  %s%s✓%s  suite updated: %s new commit(s) from %s%s\n" \
                "$g" "$b" "$r" "$behind" "$remote" >&2
            printf "  %s(the running tool still uses the old code — run it again for the new behaviour)%s\n" \
                "$b" "$r" >&2
        else
            printf "  %s%s!%s  the suite is %s commit(s) behind %s/%s — the pull failed\n" \
                "$y" "$b" "$r" "$behind" "$remote" "$branch" >&2
            printf "  %s%srun it by hand:  git -C %s pull --ff-only%s\n" "$b" "$r" "$repo" >&2
        fi
    else
        local why=""
        [[ $dirty -eq 1 ]] && why=" (your clone has local changes)"
        [[ $EUID -eq 0 ]] && why=" (running as root — pull it yourself)"
        printf "  %s%s!%s  the suite is %s commit(s) behind %s/%s%s\n" \
            "$y" "$b" "$r" "$behind" "$remote" "$branch" "$why" >&2
        printf "  %s%sget the latest:  git -C %s pull --ff-only%s\n" "$b" "$r" "$repo" >&2
    fi
    return 0
}

# ============================================================================
# SELF-BOOTSTRAP — run at source time so EVERY tool is runnable from
# anywhere and visible to sudo, without the user having to remember
# installz. Skipped for --json (the notes would interleave with the report)
# and for anything non-interactive that cannot answer a prompt.
# ============================================================================
case " $* " in
    *" --json "*|*" --json="*) _SUITE_BOOTSTRAP_SKIP=1 ;;
esac
if [[ "${_SUITE_BOOTSTRAP_SKIP:-0}" -eq 0 && "${JSON_OUT:-0}" -eq 0 ]]; then
    suite_update_check
    suite_bootstrap
fi

# ONE-PAGE MODE starts here: everything the tool prints from now on is
# captured and shown as a single screen at exit (lib/page.sh).
if declare -F pg_init >/dev/null 2>&1; then pg_init "$@" || true; fi
