#!/usr/bin/env bash
# ============================================================================
# lib/page.sh — ONE-PAGE mode: a tool answers in ONE screen, then waits for
# a letter.
# ----------------------------------------------------------------------------
# WHY: a report300 lines deep is a great archive and a bad answer. A human
# wants the verdict, the four numbers that matter, and what to do next — on
# one screen, in colour, without scrolling. An AI or a script wants ALL of it
# and cannot press keys. So the suite does both:
#
#   ./cpuz                one page, then a letter menu (interactive tty)
#   ./cpuz --all          the whole report, no menu      (-a / -v / --verbose)
#   ./cpuz --page         the one page only, then exit   (pipes, AI, scripts)
#   ./cpuz --json | jq    untouched — page mode never touches JSON
#   PAGE_MODE=0 ./cpuz    old behaviour, for tests and orchestrators
#
# HOW it stays fast:
#   * stdout+stderr are captured to a temp file WHILE the tool runs, so the
#     report is complete the moment the page is drawn — pressing [A] (all)
#     is instant, never a re-run.
#   * the page is rendered from state the tool ALREADY collects: the verdict
#     counts, CRITICAL_ISSUES[] / WARN_ENTRIES[] and the "what to do next"
#     map. No second scan, no extra cost.
#   * the JSON view is re-run in the BACKGROUND while the reader is still
#     looking at the page, so [j] is instant too. Tools can queue more work
#     the same way with pg_bg.
#
# WIRING: lib/common.sh sources this and calls pg_finish right before a tool
# exits; a trap EXIT catches the tools that never reach emit_verdict.
# ============================================================================

[[ -n "${_PAGE_SH_LOADED:-}" ]] && return 0
_PAGE_SH_LOADED=1

# ---------------------------------------------------------------------------
# TOOLS THAT MUST NOT BE PAGED — they are actions, not reports: they change
# the system, take over the terminal, or ask questions. Everything else gets
# the one-page treatment by default, so a new *z tool is born paged.
# (Escape hatch for any individual run: PAGE_MODE=0)
# ---------------------------------------------------------------------------
PG_ACTION_TOOLS=" pushz pullz clonez installz setupz cleanupz bootablez runz
                  allz timingz benchmarkz testz livez checkz chartz searchz
                  studyz aiz kernelz hardenz abusez serverz temperaturez
                  syncz mergez "

# ---------- state ----------------------------------------------------------
PG_ACTIVE=0        # 1 = this run is paged
PG_RENDERED=0      # 1 = the page has been drawn (guard against re-entry)
PG_CAPTURED=0      # 1 = stdout/stderr are redirected into the report file
PG_FORCE="${PG_FORCE:-0}"   # 1 = --page was passed (a tool may set it before sourcing us)
PG_TOOL="${0##*/}"
PG_TMP=""
PG_REPORT=""
PG_JSON=""
PG_COLS=80
PG_ROWS=24
PG_W=76
PG_BUDGET=20
PG_LEFT=0
PG_RC=0
PG_STARTED=0
declare -a PG_KPIS=()        # "emoji<TAB>label<TAB>value<TAB>pct(-1 = no bar)"
declare -a PG_NOTES=()       # extra one-liners for the page
declare -a PG_SUGGEST=()    # "tool|reason" — the do-this-next list
declare -a PG_EXTRAS=()      # pre-rendered chart blocks, shown if room
declare -a PG_BG_JOBS=()     # "file<TAB>label<TAB>cmd..." background jobs
declare -a PG_SEC_TITLE=()   # sections parsed out of the report
declare -a PG_SEC_START=()
declare -a PG_SEC_END=()
declare -a PG_ORIG_ARGS=()

# ---------- palette --------------------------------------------------------
# Vivid on purpose: this is the suite's face. 256-colour when the terminal
# says it can take it, plain 8-colour otherwise, nothing when NO_COLOR or a
# pipe. Colour is decided ONCE, before stdout is redirected.
PG_RESET="" PG_BOLD="" PG_DIM="" PG_MUTED=""
PG_OK="" PG_WARN="" PG_CRIT="" PG_ACC="" PG_HOT="" PG_ORANGE="" PG_PURPLE=""
PG_BG_OK="" PG_BG_WARN="" PG_BG_CRIT="" PG_FG_OK="" PG_FG_WARN="" PG_FG_CRIT=""

pg_colors() {
    PG_RESET="" PG_BOLD="" PG_DIM="" PG_MUTED=""
    PG_OK="" PG_WARN="" PG_CRIT="" PG_ACC="" PG_HOT="" PG_ORANGE="" PG_PURPLE=""
    PG_BG_OK="" PG_BG_WARN="" PG_BG_CRIT="" PG_FG_OK="" PG_FG_WARN="" PG_FG_CRIT=""
    [[ "${NO_COLOR:-0}" == "1" || "${JSON_OUT:-0}" == "1" ]] && return 0
    [[ "${CHART_FORCE_COLOR:-0}" == "1" || -t 1 ]] || return 0

    if [[ "${TERM:-}" == *-256color* || "${COLORTERM:-}" == *truecolor* ]]; then
        PG_RESET=$'\033[0m'; PG_BOLD=$'\033[1m'; PG_DIM=$'\033[2;38;5;245m'
        PG_MUTED=$'\033[38;5;245m'
        PG_OK=$'\033[1;38;5;46m'        # spring green
        PG_WARN=$'\033[1;38;5;226m'     # bright yellow
        PG_CRIT=$'\033[1;38;5;196m'     # bright red
        PG_ACC=$'\033[1;38;5;51m'       # bright cyan
        PG_HOT=$'\033[1;38;5;207m'      # hot pink
        PG_ORANGE=$'\033[1;38;5;208m'   # orange
        PG_PURPLE=$'\033[1;38;5;141m'   # lavender
        PG_BG_OK=$'\033[48;5;22m';   PG_FG_OK=$'\033[38;5;15m'
        PG_BG_WARN=$'\033[48;5;226m'; PG_FG_WARN=$'\033[38;5;16m'
        PG_BG_CRIT=$'\033[48;5;196m'; PG_FG_CRIT=$'\033[38;5;15m'
    else
        PG_RESET=$'\033[0m'; PG_BOLD=$'\033[1m'; PG_DIM=$'\033[2m'
        PG_MUTED=$'\033[2m'
        PG_OK=$'\033[1;32m'; PG_WARN=$'\033[1;33m'; PG_CRIT=$'\033[1;31m'
        PG_ACC=$'\033[1;36m'; PG_HOT=$'\033[1;35m'; PG_ORANGE=$'\033[1;33m'
        PG_PURPLE=$'\033[1;35m'
        PG_BG_OK=$'\033[42m';   PG_FG_OK=$'\033[30m'
        PG_BG_WARN=$'\033[43m'; PG_FG_WARN=$'\033[30m'
        PG_BG_CRIT=$'\033[41m'; PG_FG_CRIT=$'\033[37m'
    fi
    return 0
}

# ---------- width maths ----------------------------------------------------
# Display width of a string: ANSI stripped, CJK/emoji counted as two columns.
# printf -v avoids a subshell per character, so a line costs one fork (sed),
# not one per glyph.
pg_strip() {   # pg_strip <text> → REPLY, with ANSI escapes removed and NOT a
    # single fork: pg_vlen/pg_fit used to shell out to sed for every line, and
    # a page is ~30 lines, which cost ~150ms of pure process creation.
    local s="$1" pre rest seq ch i
    REPLY="$s"
    while [[ "$REPLY" == *$'\033['* ]]; do
        pre="${REPLY%%$'\033['*}"
        rest="${REPLY#*$'\033['}"
        seq=""
        for (( i = 0; i < ${#rest}; i++ )); do
            ch="${rest:i:1}"
            seq+="$ch"
            case "$ch" in [A-Za-z]) break ;; esac
        done
        REPLY="$pre${rest:${#seq}}"
    done
    return 0
}

pg_vlen() {
    local s w=0 ch cp
    pg_strip "$1"; s="$REPLY"
    while [[ -n "$s" ]]; do
        ch="${s:0:1}"; s="${s:1}"
        printf -v cp '%d' "'$ch" 2>/dev/null || cp=32
        if (( cp >= 0x1F000 && cp <= 0x1FAFF )) \
        || (( cp >= 0x2600 && cp <= 0x27BF )) \
        || (( cp >= 0x2B00 && cp <= 0x2BFF )) \
        || (( cp >= 0x2300 && cp <= 0x23FF )) \
        || (( cp >= 0x2B50 && cp <= 0x2B55 )); then
            w=$((w + 2))
        else
            w=$((w + 1))
        fi
    done
    printf '%d' "$w"
}

# pg_fit <text> <width> — cut to a display width, adding … when trimmed.
pg_fit() {
    local s="$1" want="$2" w ch out="" cp
    w=$(pg_vlen "$s")
    (( w <= want )) && { printf '%s' "$s"; return 0; }
    while [[ -n "$s" ]]; do
        ch="${s:0:1}"; s="${s:1}"
        printf -v cp '%d' "'$ch" 2>/dev/null || cp=32
        local cw=1
        if (( cp >= 0x1F000 && cp <= 0x1FAFF )) || (( cp >= 0x2600 && cp <= 0x27BF )) \
        || (( cp >= 0x2B00 && cp <= 0x2BFF )) || (( cp >= 0x2300 && cp <= 0x23FF )); then
            cw=2
        fi
        (( ${#out} + cw > want - 1 )) && break
        out+="$ch"
    done
    printf '%s…' "$out"
}

pg_pad() {      # pg_pad <text> <width> — spaces needed to reach the width
    local w n
    w=$(pg_vlen "$1")
    n=$(( $2 - w )); (( n < 0 )) && n=0
    pg_repeat ' ' "$n"
}

pg_repeat() {   # pg_repeat <char> <count>
    local n="${2:-0}" out=""
    (( n <= 0 )) && { printf ''; return 0; }
    printf -v out '%*s' "$n" ''
    printf '%s' "${out// /$1}"
}

# ---------- small facts ----------------------------------------------------
pg_uptime() {
    local up s d h
    [[ -r /proc/uptime ]] || { printf '-'; return 0; }
    up=$(cut -d. -f1 /proc/uptime 2>/dev/null) || { printf '-'; return 0; }
    (( up < 60 )) && { printf '%ss' "$up"; return 0; }
    d=$((up / 86400)); s=$((up % 86400)); h=$((s / 3600)); s=$((s % 3600))
    local m=$((s / 60))
    if (( d > 0 )); then printf '%dd%dh' "$d" "$h"
    elif (( h > 0 )); then printf '%dh%dm' "$h" "$m"
    else printf '%dm' "$m"; fi
}

pg_sev_color() {   # pg_sev_color <pct> — green/yellow/red for "higher is worse"
    case "$1" in
        ''|-1) printf '%s' "$PG_MUTED" ;;
        *) if (( $1 < 60 )); then printf '%s' "$PG_OK"
           elif (( $1 < 85 )); then printf '%s' "$PG_WARN"
           else printf '%s' "$PG_CRIT"; fi ;;
    esac
}

# ============================================================================
# MODE DECISION — called once, at source time, before anything is redirected
# ============================================================================
pg_init() {
    PG_TOOL="${0##*/}"
    PG_ORIG_ARGS=("$@")
    [[ "${PAGE_MODE:-1}" == "0" ]] && return 1
    # -a/--all/-v/--verbose were already normalised away when this file was
    # sourced: that run is a plain full-report run, never a paged one.
    [[ "${PG_ARGS_STRIPPED:-0}" == "1" ]] && return 1

    # never page: help, version, machine output
    local a
    for a in "$@"; do
        case "$a" in
            -h|--help|-help|--version) return 1 ;;
            -a|--all|-v|--verbose|--no-page|--plain|--json|-j|--machine|--no-color) return 1 ;;
            # --fix MUTATES and then asks a y/N question. Page mode redirects
            # stdout AND stderr into the report file, so both the plan and the
            # prompt would be written where nobody can see them while `read`
            # blocks forever for an answer that was never shown. Flag-scoped
            # twin of PG_ACTION_TOOLS: actions don't page.
            --fix) return 1 ;;
            --page|--brief) PG_FORCE=1 ;;
        esac
    done

    # actions and live monitors keep their normal flow
    case "$PG_ACTION_TOOLS" in
        *" $PG_TOOL "*) return 1 ;;
    esac

    # geometry must be read BEFORE stdout becomes a file
    if [[ -t 1 ]]; then
        PG_COLS=$(tput cols 2>/dev/null || echo 80)
        PG_ROWS=$(tput lines 2>/dev/null || echo 24)
    else
        PG_COLS="${COLUMNS:-80}"; PG_ROWS="${LINES:-24}"
    fi
    [[ "$PG_COLS" =~ ^[0-9]+$ ]] || PG_COLS=80
    [[ "$PG_ROWS" =~ ^[0-9]+$ ]] || PG_ROWS=24
    (( PG_COLS < 40 )) && PG_COLS=40
    (( PG_ROWS < 12 )) && PG_ROWS=12
    PG_W=$(( PG_COLS > 104 ? 100 : PG_COLS - 4 ))
    # Rows kept in hand: header+rule+verdict (3), the blank after them (1),
    # and the menu block (3: up to two wrapped section lines + actions).
    # Whatever is left is the budget for KPIs, findings and charts.
    PG_BUDGET=$(( PG_ROWS - 8 ))

    # stdout is a terminal? then the menu can wait for a key. Otherwise the
    # caller is a pipe or a script — print the page and get out of the way,
    # unless --page asked for the page in a pipeline too.
    if [[ ! -t 1 && "${PG_FORCE}" != "1" ]]; then
        return 1
    fi

    pg_colors
    PG_ACTIVE=1
    PG_STARTED=$(date +%s)
    trap 'pg_finish $?' EXIT
    trap 'pg_abort' INT TERM
    pg_begin
    return 0
}

# ============================================================================
# CAPTURE — the report streams into a file instead of the terminal
# ============================================================================
pg_begin() {
    (( PG_ACTIVE )) || return 0
    (( PG_CAPTURED )) && return 0
    PG_TMP=$(mktemp -d "${TMPDIR:-/tmp}/helpz-page.XXXXXX" 2>/dev/null) || {
        PG_ACTIVE=0; return 1
    }
    PG_REPORT="$PG_TMP/report.txt"
    : > "$PG_REPORT"
    exec 9>&1 8>&2
    exec > "$PG_REPORT" 2>&1
    PG_CAPTURED=1
    # tell the reader something is happening; it is erased when the page is
    # drawn, since nothing else is allowed to write to the terminal now.
    if [[ -t 9 ]]; then
        printf '\r\033[2K  %s⏳ %s — scanning…%s' "$PG_MUTED" "$PG_TOOL" "$PG_RESET" >&9
    fi
    return 0
}

pg_ensure_capture() {
    # Tools that do `source lib/common.sh  2>/dev/null` (31 of them) make bash
    # SAVE fd2 before the source and RESTORE it afterwards — silently undoing
    # pg_begin's `exec 2>&1`. stdout survives, because only fd2 was saved.
    # Re-apply it once, on the first output, before anything else can reach
    # the real stderr and land above the page.
    (( ${PG_CAPTURED:-0} )) || return 0
    [[ "${PG_FD2_FIXED:-0}" == "1" ]] && return 0
    PG_FD2_FIXED=1
    exec 2>&1
    return 0
}

pg_restore() {
    (( PG_CAPTURED )) || return 0
    PG_CAPTURED=0
    if [[ -t 9 ]]; then printf '\r\033[2K' >&9; fi
    exec 1>&9 2>&8 9>&- 8>&-
    return 0
}

# pg_prompt <text> — ask an interactive question where the reader can see it.
# If stdout was captured (page mode) or redirected to a file, a prompt printed
# normally lands in that file and the `read` after it waits forever for an
# answer to a question nobody was shown. Ask on the controlling terminal
# whenever we are about to read the answer from it. trustz already did this
# inline; this is the shared form, so a new tool cannot get it wrong.
pg_prompt() {
    if [[ -t 0 ]]; then
        { printf '%s' "$1" > /dev/tty; } 2>/dev/null || printf '%s' "$1"
    else
        printf '%s' "$1"
    fi
}

# ============================================================================
# REGISTRATION — tools add the numbers a reader actually needs
# ============================================================================
# pg_kpi <emoji> <label> <value> [pct]
#   pct -1 (or omitted) = no bar. Anything else is normalised HERE: tools
#   pass whatever they have ("5.36", "97.4", an empty string) and get a
#   clamped integer back, so no tool ever has to do arithmetic that could
#   blow up on a decimal load average.
pg_kpi() {
    (( PG_ACTIVE )) || return 0
    local pct="${4:--1}"
    if [[ -n "$pct" && "$pct" != "-1" ]]; then
        pct=$(awk -v p="$pct" 'BEGIN{ if (p != p) p = -1; if (p < 0) p = 0; if (p > 100) p = 100; printf "%d", p + 0.5 }' 2>/dev/null) || pct=-1
        [[ "$pct" =~ ^[0-9]+$ ]] || pct=-1
    else
        pct=-1
    fi
    PG_KPIS+=("$1"$'\t'"$2"$'\t'"$3"$'\t'"$pct")
}

# pg_note <text> — a single extra line under the verdict (keep it short)
pg_note() {
    (( PG_ACTIVE )) || return 0
    PG_NOTES+=("$1")
}

# pg_suggest <tool> <reason> — a concrete "run this" line. Ranked in the
# order tools register them; drawn right after the findings.
pg_suggest() {
    (( PG_ACTIVE )) || return 0
    PG_SUGGEST+=("$1|$2")
}

# pg_menu_item <key> <label> <cmd...> — an extra key on the menu whose work
# starts in the BACKGROUND the moment the page is drawn, so pressing it is
# instant. This is the "something keeps running while you read" switch:
# helpz registers its usage analytics and symptom index this way.
declare -a PG_MENU_KEYS=() PG_MENU_LABELS=() PG_MENU_CMDS=()
pg_menu_item() {
    (( PG_ACTIVE )) || return 0
    [[ -n "${1:-}" && -n "${2:-}" ]] || return 0
    # one letter per item, and never a letter the menu already owns
    case "${1,,}" in
        a|j|q|\?) return 0 ;;
    esac
    PG_MENU_KEYS+=("${1,,}")
    PG_MENU_LABELS+=("$2")
    PG_MENU_CMDS+=("${*:3}")
}

# pg_chart <line>... — a pre-rendered visual block, drawn only if room remains
pg_chart() {
    (( PG_ACTIVE )) || return 0
    local l
    for l in "$@"; do PG_EXTRAS+=("$l"); done
}

# ---------- a small table, for "top 3 of something" ----------------------
# pg_table <col> ...        set the header row
# pg_trow   <cell> ...      add a row (replaces the previous set of rows)
# Drawn only if the budget still has room; caps at 4 rows so a table can
# never eat the page.
declare -a PG_TBL_COLS=() PG_TBL_ROWS=()
pg_table() {
    (( PG_ACTIVE )) || return 0
    PG_TBL_COLS=("$@"); PG_TBL_ROWS=()
}
pg_trow() {
    (( PG_ACTIVE )) || return 0
    (( ${#PG_TBL_COLS[@]} )) || return 0
    local r="" c
    for c in "$@"; do r+="${c}"$'\t'; done
    PG_TBL_ROWS+=("${r%$'\t'}")
}

# pg_bg <filename-suffix> <label> <cmd...> — work to start WHILE the reader
# reads the page, so the matching key is instant when they press it.
pg_bg() {
    (( PG_ACTIVE )) || return 0
    PG_BG_JOBS+=("$1"$'\t'"$2"$'\t'"${*:3}")
}

# ============================================================================
# RENDER — the one page
# ============================================================================
pg_line() {   # pg_line <text> — emit one row if the budget allows
    (( PG_LEFT > 0 )) || return 1
    printf '%s\n' "$1"
    PG_LEFT=$((PG_LEFT - 1))
    return 0
}

pg_rule() {
    local n=$((PG_W - 2)); (( n < 10 )) && n=10
    printf '  %s%s%s\n' "$PG_DIM" "$(pg_repeat '─' "$n")" "$PG_RESET"
}

pg_header() {
    local host now left right lw rw gap
    host=$(hostname -s 2>/dev/null || echo localhost)
    now=$(date '+%H:%M:%S')
    left="  ${PG_BOLD}${PG_ACC}🧰 ${PG_TOOL}${PG_RESET}"
    right="${PG_MUTED}${host} · up $(pg_uptime) · ${now}${PG_RESET}"
    lw=$(pg_vlen "$left"); rw=$(pg_vlen "$right")
    gap=$((PG_W - lw - rw))
    if (( gap < 3 )); then
        # not enough room for both sides: the tool name wins
        printf '%s\n' "$(pg_fit "$left" $((PG_W - 1)))"
    else
        printf '%s%s%s\n' "$left" "$(pg_repeat ' ' "$gap")" "$right"
    fi
    pg_rule
}

pg_verdict_line() {
    local icon text bg fg extra
    if (( ${CRITICAL:-0} > 0 )); then
        icon="🔴"; text="CRITICAL"; bg="$PG_BG_CRIT"; fg="$PG_FG_CRIT"
        extra="${PG_CRIT}${CRITICAL} critical${PG_RESET}"
        [[ ${WARNINGS:-0} -gt 0 ]] && extra+=" ${PG_MUTED}·${PG_RESET} ${PG_WARN}${WARNINGS} warning${PG_RESET}"
    elif (( ${WARNINGS:-0} > 0 )); then
        icon="🟡"; text="WARNING"; bg="$PG_BG_WARN"; fg="$PG_FG_WARN"
        extra="${PG_WARN}${WARNINGS} warning${PG_RESET}${PG_MUTED} · no critical${PG_RESET}"
    else
        icon="✅"; text="HEALTHY"; bg="$PG_BG_OK"; fg="$PG_FG_OK"
        extra="${PG_OK}nothing needs you${PG_RESET}"
    fi
    local secs=$(( $(date +%s) - ${PG_STARTED:-$(date +%s)} ))
    local badge=" ${icon} ${text} "
    printf '  %b%s%b %s %s· scanned in %ss%s\n' \
        "$bg$fg$PG_BOLD" "$badge" "$PG_RESET" "$extra" \
        "$PG_MUTED" "$secs" "$PG_RESET"
}

pg_kpi_cell() {
    IFS=$'\t' read -r emoji label value pct <<< "$1"
    local cell="  ${emoji} ${PG_BOLD}${label}${PG_RESET} ${PG_ACC}${value}${PG_RESET}"
    if [[ "$pct" != "-1" && -n "$pct" ]]; then
        local p=${pct%%%*}; p=${p:-0}
        local fill=$(( p * 7 / 100 )); (( fill > 7 )) && fill=7
        local col; col=$(pg_sev_color "$p")
        cell+=" ${col}$(pg_repeat '█' "$fill")$(pg_repeat '░' $((7 - fill)))${PG_RESET} ${col}${p}%${PG_RESET}"
    fi
    printf '%s' "$cell"
}

pg_kpi_block() {
    (( ${#PG_KPIS[@]} )) || return 0
    local n=${#PG_KPIS[@]} i=0 cell_w a b aw
    pg_line "  ${PG_HOT}🎯 what matters${PG_RESET}"
    cell_w=$(( (PG_W - 4) / 2 ))
    local width=$((PG_W - 2))
    while (( i < n && PG_LEFT > 0 )); do
        a=$(pg_kpi_cell "${PG_KPIS[i]}")
        if (( i + 1 < n )); then
            b=$(pg_kpi_cell "${PG_KPIS[i+1]}")
            aw=$(pg_vlen "$a")
            local gap=$(( cell_w - aw )); (( gap < 2 )) && gap=2
            local two="$a$(pg_repeat ' ' "$gap")$b"
            # a row that would wrap is worse than a row with one cell: keep
            # the left cell, drop the right one rather than break the line
            if (( $(pg_vlen "$two") > width )); then
                pg_line "$(pg_fit "$a" "$width")" || return 0
            else
                pg_line "$two" || return 0
            fi
        else
            pg_line "$(pg_fit "$a" "$width")" || return 0
        fi
        i=$((i + 2))
    done
    return 0
}

pg_findings_block() {
    local entry cat msg fix sev icon color shown=0 max
    max=$PG_LEFT
    (( max > 6 )) && max=6
    local -a rows=()
    for entry in "${CRITICAL_ISSUES[@]:-}"; do
        [[ -z "$entry" ]] && continue
        (( shown >= max )) && break
        IFS='|' read -r cat msg fix <<< "$entry"
        rows+=("${PG_CRIT}🔴${PG_RESET} ${msg}${PG_MUTED}${fix:+  →  $fix}${PG_RESET}")
        shown=$((shown + 1))
    done
    for entry in "${WARN_ENTRIES[@]:-}"; do
        [[ -z "$entry" ]] && continue
        (( shown >= max )) && break
        IFS='|' read -r cat msg fix <<< "$entry"
        rows+=("${PG_WARN}🟡${PG_RESET} ${msg}${PG_MUTED}${fix:+  →  $fix}${PG_RESET}")
        shown=$((shown + 1))
    done
    (( ${#rows[@]} )) || return 0
    local r
    for r in "${rows[@]}"; do
        pg_line "    $(pg_fit "$r" $((PG_W - 4)))" || return 0
    done
    return 0
}

pg_suggest_block() {
    (( ${#PG_SUGGEST[@]} )) || return 0
    local e tool reason txt n=${#PG_SUGGEST[@]} shown=0
    (( n > 4 )) && n=4
    for e in "${PG_SUGGEST[@]}"; do
        (( shown >= n )) && break
        tool="${e%%|*}"; reason="${e#*|}"
        txt=$(printf '  %s→%s %s%s%s %s— %s%s' "$PG_OK" "$PG_RESET" "$PG_BOLD" "$tool" "$PG_RESET" "$PG_MUTED" "$reason" "$PG_RESET")
        pg_line "$(pg_fit "$txt" $((PG_W - 2)))" || return 0
        shown=$((shown + 1))
    done
    return 0
}

pg_next_line() {
    # reuse the suite's "what tool answers this" map
    declare -p NEXT_TOOL_MAP >/dev/null 2>&1 || return 0
    local entry cat tool reason
    for entry in "${CRITICAL_ISSUES[@]:-}" "${WARN_ENTRIES[@]:-}"; do
        [[ -z "$entry" ]] && continue
        cat="${entry%%|*}"
        if [[ -n "${NEXT_TOOL_MAP[$cat]:-}" ]]; then
            tool="${NEXT_TOOL_MAP[$cat]%%|*}"; reason="${NEXT_TOOL_MAP[$cat]#*|}"
            local txt
            txt=$(printf '  %s⚡%s do this next: %s./%s%s %s— %s%s' \
                "$PG_OK" "$PG_RESET" "$PG_BOLD" "$tool" "$PG_RESET" \
                "$PG_MUTED" "$reason" "$PG_RESET")
            pg_line "$(pg_fit "$txt" $((PG_W - 2)))"
            return 0
        fi
    done
    return 0
}

pg_notes_block() {
    local n
    for n in ${PG_NOTES[@]+"${PG_NOTES[@]}"}; do
        pg_line "  ${PG_MUTED}·${PG_RESET} $(pg_fit "$n" $((PG_W - 4)))" || return 0
    done
    return 0
}

pg_table_block() {
    (( ${#PG_TBL_COLS[@]} > 0 && ${#PG_TBL_ROWS[@]} > 0 )) || return 0
    local n=${#PG_TBL_ROWS[@]}
    (( n > 4 )) && n=4
    # header + 2 rules + the rows themselves
    (( PG_LEFT >= n + 3 )) || return 0
    local i c w maxw=$(( (PG_W - 6) / ${#PG_TBL_COLS[@]} ))
    (( maxw < 8 )) && maxw=8
    local -a W=() cells=()
    for ((i = 0; i < ${#PG_TBL_COLS[@]}; i++)); do
        w=$(pg_vlen "${PG_TBL_COLS[i]}"); (( w > maxw )) && w=$maxw; W[i]=$w
    done
    for ((i = 0; i < n; i++)); do
        IFS=$'\t' read -r -a cells <<< "${PG_TBL_ROWS[i]}"
        for ((c = 0; c < ${#cells[@]} && c < ${#W[@]}; c++)); do
            w=$(pg_vlen "${cells[c]}"); (( w > W[c] )) && W[c]=$w
        done
    done
    local top="  ${PG_MUTED}┌"
    for ((i = 0; i < ${#W[@]}; i++)); do
        top+="$(pg_repeat '─' $((W[i] + 2)))"
        (( i < ${#W[@]} - 1 )) && top+="┬" || top+="┐${PG_RESET}"
    done
    pg_line "$top" || return 0
    local hdr="  ${PG_MUTED}│${PG_RESET}"
    for ((i = 0; i < ${#PG_TBL_COLS[@]}; i++)); do
        hdr+=" ${PG_BOLD}$(pg_fit "${PG_TBL_COLS[i]}" "${W[i]}")$(pg_pad "${PG_TBL_COLS[i]}" "${W[i]}")${PG_RESET}${PG_MUTED} │${PG_RESET}"
    done
    pg_line "$hdr" || return 0
    local row j
    for ((i = 0; i < n; i++)); do
        IFS=$'\t' read -r -a cells <<< "${PG_TBL_ROWS[i]}"
        row="  ${PG_MUTED}│${PG_RESET}"
        for ((j = 0; j < ${#W[@]}; j++)); do
            local v="${cells[j]:-}"
            row+=" ${PG_ACC}$(pg_fit "$v" "${W[j]}")${PG_RESET}$(pg_pad "$v" "${W[j]}")${PG_MUTED} │${PG_RESET}"
        done
        pg_line "$row" || return 0
    done
    local bot="  ${PG_MUTED}└"
    for ((i = 0; i < ${#W[@]}; i++)); do
        bot+="$(pg_repeat '─' $((W[i] + 2)))"
        (( i < ${#W[@]} - 1 )) && bot+="┴" || bot+="┘${PG_RESET}"
    done
    pg_line "$bot" || return 0
    return 0
}

pg_extras_block() {
    local l
    for l in ${PG_EXTRAS[@]+"${PG_EXTRAS[@]}"}; do
        pg_line "$l" || return 0
    done
    return 0
}

# ---- sections: everything the report's headers named -----------------------
pg_parse_sections() {
    PG_SEC_TITLE=(); PG_SEC_START=(); PG_SEC_END=()
    [[ -s "$PG_REPORT" ]] || return 0
    local plain="$PG_REPORT.plain"
    sed $'s/\033\\[[0-9;]*m//g' "$PG_REPORT" > "$plain" 2>/dev/null || return 0
    local parsed
    parsed=$(awk '
        function is_sec(l) {
            if (l ~ /^[[:space:]]*━+[[:space:]]*.+?[[:space:]]+━+[[:space:]]*$/) return 1
            if (l ~ /^[[:space:]]*╭─[[:space:]]/) return 1
            return 0
        }
        function title(l) {
            if (l ~ /╭─/) { sub(/^[[:space:]]*╭─[[:space:]]*/,"",l); return l }
            sub(/^[[:space:]]*━+[[:space:]]*/,"",l)
            sub(/[[:space:]]+━+[[:space:]]*$/,"",l)
            return l
        }
        is_sec($0) {
            if (pend) print t "\t" start "\t" NR-1
            t=title($0); start=NR; pend=1; next
        }
        { }
        END { if (pend) print t "\t" start "\t" NR }
    ' "$plain")
    [[ -z "$parsed" ]] && return 0
    local line title s e
    while IFS=$'\t' read -r title s e; do
        [[ -z "$title" ]] && continue
        # skip the verdict/next-steps headers: they are already on the page
        case "$title" in
            VERDICT|WHAT\ TO\ DO\ NEXT*|FINDINGS\ BREAKDOWN*|CRITICAL\ ISSUES*|WARNING\ DETAILS*) continue ;;
        esac
        # one entry per title
        local dup=0 t2
        for t2 in "${PG_SEC_TITLE[@]:-}"; do [[ "$t2" == "$title" ]] && dup=1 && break; done
        (( dup )) && continue
        PG_SEC_TITLE+=("$title"); PG_SEC_START+=("$s"); PG_SEC_END+=("$e")
    done <<< "$parsed"
    return 0
}

# Section letters run b…i on purpose: 'a' and 'A' both open the whole
# report, which is the key people actually reach for first.
PG_ALPHA=abcdefghijklmnopqrstuvwxyz

# ============================================================================
# MENU — the loop that makes the page interactive
# ============================================================================
# The menu is BUILT into PG_MENU_LINES first and printed from there, so
# pg_finish can count its rows before it spends the page budget — the page
# must never be allowed to grow past the terminal because the menu wrapped
# an extra line.
declare -a PG_MENU_LINES=()
pg_menu_build() {
    PG_MENU_LINES=()
    local i n=${#PG_SEC_TITLE[@]} line="" ltr width=$((PG_W - 2)) used=0
    (( n > 6 )) && n=6
    if (( n > 0 )); then
        line="  ${PG_ACC}📂${PG_RESET} detail:"
        used=$(pg_vlen "$line")
        for ((i = 0; i < n; i++)); do
            ltr=${PG_ALPHA:i+1:1}   # index 0 → 'b': 'a' is reserved for "all"
            local piece=" ${PG_BOLD}[${ltr}]${PG_RESET} $(pg_fit "${PG_SEC_TITLE[i]}" 15)"
            local pw=$(pg_vlen "$piece")
            if (( used + pw > width )); then
                PG_MENU_LINES+=("$line")
                line="      $(pg_repeat ' ' 4)"
                used=$(pg_vlen "$line")
            fi
            line+="$piece"
            used=$((used + pw))
        done
        PG_MENU_LINES+=("$line")
    fi
    # extra keys whose work is already running in the background
    if (( ${#PG_MENU_KEYS[@]} > 0 )); then
        local k l extra=""
        for ((i = 0; i < ${#PG_MENU_KEYS[@]}; i++)); do
            k=${PG_MENU_KEYS[i]}; l=${PG_MENU_LABELS[i]}
            extra+=" ${PG_MUTED}·${PG_RESET} ${PG_BOLD}[${k}]${PG_RESET} ${l}"
        done
        PG_MENU_LINES+=("  ${PG_ACC}⚙${PG_RESET}${extra}")
    fi
    local tail="  ${PG_MUTED}·${PG_RESET} ${PG_BOLD}[A]${PG_RESET} full report"
    tail+=" ${PG_MUTED}·${PG_RESET} ${PG_BOLD}[j]${PG_RESET} json"
    tail+=" ${PG_MUTED}·${PG_RESET} ${PG_BOLD}[?]${PG_RESET} keys"
    tail+=" ${PG_MUTED}·${PG_RESET} ${PG_BOLD}[q]${PG_RESET} quit"
    PG_MENU_LINES+=("$tail")
    return 0
}

pg_menu_line() {
    local l
    for l in "${PG_MENU_LINES[@]}"; do printf '%s\n' "$l"; done
}

pg_bg_status_line() {
    local i out="" pending=0
    for ((i = 0; i < ${#PG_BG_JOBS[@]}; i++)); do
        IFS=$'\t' read -r f label cmd <<< "${PG_BG_JOBS[i]}"
        if [[ -s "$PG_TMP/$f" ]]; then
            out+=" ${PG_OK}✓${PG_RESET}${PG_MUTED} ${label} ready${PG_RESET}"
        else
            out+=" ${PG_WARN}⏳${PG_RESET}${PG_MUTED} ${label} building…${PG_RESET}"; pending=1
        fi
    done
    (( pending )) || return 0
    printf '  %s%s%s\n' "$PG_MUTED" "$out" "$PG_RESET"
}

pg_show_section() {   # pg_show_section <index>
    local i="$1"
    [[ -n "${PG_SEC_START[$i]:-}" ]] || return 1
    printf '\n  %s━━ %s ━━%s\n' "$PG_ACC" "${PG_SEC_TITLE[$i]}" "$PG_RESET"
    sed -n "${PG_SEC_START[$i]},${PG_SEC_END[$i]}p" "$PG_REPORT"
    printf '\n'
    return 0
}

pg_show_menu_item() {   # pg_show_menu_item <index>
    # Two separate local statements on purpose: in one statement bash
    # expands every word BEFORE assigning any of them, so a single
    # local i=... f=... line would build f from the OLD value of i -
    # every key past the first would open the first item's file.
    local i="$1"
    local f="menu-${PG_MENU_KEYS[i]}.txt"
    printf '\n  %s━━ %s ━━%s\n' "$PG_ACC" "${PG_MENU_LABELS[i]}" "$PG_RESET"
    if [[ -s "$PG_TMP/$f" ]]; then cat "$PG_TMP/$f"; printf '\n'; return 0; fi
    # it was launched when the page was drawn — give it a moment, then say so
    if pg_wait_file "$f" 25; then
        cat "$PG_TMP/$f"
        printf '\n'
    else
        printf '  %s⏳ that view is still building — try again in a moment%s\n' "$PG_MUTED" "$PG_RESET"
    fi
    return 0
}

pg_wait_file() {   # pg_wait_file <suffix> [timeout-seconds]
    local f="$PG_TMP/$1" t="${2:-10}" waited=0
    while [[ ! -s "$f" && $waited -lt $t ]]; do sleep 0.2; waited=$((waited + 1)); done
    [[ -s "$f" ]]
}

pg_json_view() {
    if [[ -s "$PG_JSON" ]]; then cat "$PG_JSON"; return 0; fi
    printf '  %s⏳ building the json view…%s\n' "$PG_MUTED" "$PG_RESET"
    pg_wait_file "report.json" 10 || { printf '  %s(no json view for this tool)%s\n' "$PG_MUTED" "$PG_RESET"; return 1; }
    cat "$PG_JSON"
}

pg_menu_help() {
    printf '  %s-keys:%s\n' "$PG_BOLD" "$PG_RESET"
    printf '    %sletters%s  open that section of the full report\n' "$PG_BOLD" "$PG_RESET"
    printf '    %sA%s        the complete report, as the tool prints it today\n' "$PG_BOLD" "$PG_RESET"
    printf '    %sj%s        machine-readable JSON (built in the background)\n' "$PG_BOLD" "$PG_RESET"
    printf '    %sq%s        done — hand the terminal back\n' "$PG_BOLD" "$PG_RESET"
}

pg_menu() {
    local rc="${1:-0}" key i handled
    # background work starts NOW — while the reader is reading the page
    pg_start_bg
    # Draw the menu ONCE, before waiting. After that it is redrawn only once
    # per ACTION: an unknown key (a stray Enter, a cat on the keyboard) is
    # swallowed instead of reprinting, which would scroll the page away.
    printf '\n'
    pg_menu_line
    pg_bg_status_line
    while true; do
        if ! IFS= read -rsn1 key; then
            printf '\n'
            return "$rc"
        fi
        handled=1
        case "$key" in
            q|Q)
                printf '\n'
                return "$rc" ;;
            a|A)   # both cases open the whole report — 'a' is the easiest
                    # key to hit, and a section starts at 'b' instead
                printf '\n'
                cat "$PG_REPORT"
                printf '\n' ;;
            j|J)
                printf '\n'
                pg_json_view
                printf '\n' ;;
            '?')
                pg_menu_help ;;
            *)
                local idx=-1
                # sections start at 'b': 'a' and 'A' both mean "everything".
                # Upper-case section letters work too — people hold Shift.
                if [[ "$key" =~ ^[b-iB-I]$ ]]; then
                    key=${key,,}
                    idx=$(( $(printf '%d' "'$key") - 98 ))
                fi
                if (( idx >= 0 && idx < ${#PG_SEC_TITLE[@]} )); then
                    pg_show_section "$idx"
                else
                    local j shown=0
                    # an extra key (usage, symptoms, …) whose output is
                    # already being built in the background
                    for ((j = 0; j < ${#PG_MENU_KEYS[@]}; j++)); do
                        if [[ "$key" == "${PG_MENU_KEYS[j]}" ]]; then
                            pg_show_menu_item "$j"
                            shown=1
                            break
                        fi
                    done
                    (( shown )) || handled=0
                fi
                ;;
        esac
        (( handled )) || continue
        printf '\n'
        pg_menu_line
        pg_bg_status_line
    done
}

pg_start_bg() {
    local i f label cmd
    # The JSON view, always. stdin is /dev/null on purpose: these children
    # must never compete with the menu's `read` for keystrokes, or the
    # reader's next letter could be eaten by a background run.
    if [[ -n "${PG_JSON:-}" ]]; then
        ( HELPZ_PAGE=0 PAGE_MODE=0 timeout 30 "$0" "${PG_ORIG_ARGS[@]}" --json \
              > "$PG_JSON" 2>/dev/null </dev/null ) &
    fi
    # extra menu keys: their work starts NOW, while the page is on screen
    for ((i = 0; i < ${#PG_MENU_KEYS[@]}; i++)); do
        ( eval "timeout 60 ${PG_MENU_CMDS[i]}" > "$PG_TMP/menu-${PG_MENU_KEYS[i]}.txt" \
              2>/dev/null </dev/null ) &
    done
    for ((i = 0; i < ${#PG_BG_JOBS[@]}; i++)); do
        IFS=$'\t' read -r f label cmd <<< "${PG_BG_JOBS[i]}"
        ( eval "timeout 60 $cmd" > "$PG_TMP/$f" 2>/dev/null </dev/null ) &
    done
    return 0
}

# ============================================================================
# FINISH — draw the page, hand over to the menu, clean up
# ============================================================================
pg_finish() {
    local rc="${1:-0}"
    (( PG_ACTIVE )) || return 0
    (( PG_RENDERED )) && return 0
    PG_RENDERED=1
    PG_ACTIVE=0

    pg_parse_sections
    pg_menu_build
    # Re-price the page budget now that the menu's real height is known:
    # rows - header/rule/verdict(3) - blank - menu - blank. Budgeting before
    # the menu exists is how a page quietly grows past the terminal.
    PG_BUDGET=$(( PG_ROWS - ${#PG_MENU_LINES[@]} - 5 ))
    (( PG_BUDGET < 3 )) && PG_BUDGET=3
    pg_restore

    # a report that already fits is a one-page report — show it as it is
    local lines=0
    [[ -s "$PG_REPORT" ]] && lines=$(wc -l < "$PG_REPORT")
    if (( lines > 0 && lines <= PG_BUDGET )) && (( ${#PG_KPIS[@]} == 0 )); then
        cat "$PG_REPORT"
        printf '\n'
        PG_JSON="$PG_TMP/report.json"
        pg_menu "$rc"
        rm -rf "$PG_TMP"
        return 0
    fi

    PG_LEFT=$PG_BUDGET
    pg_header
    pg_verdict_line
    pg_kpi_block
    pg_notes_block
    pg_findings_block
    pg_suggest_block
    pg_next_line
    pg_table_block
    pg_extras_block
    (( ${#PG_SEC_TITLE[@]} > 0 )) && printf '\n'
    PG_JSON="$PG_TMP/report.json"
    pg_menu "$rc"
    rm -rf "$PG_TMP"
    return 0
}

pg_abort() {
    (( PG_ACTIVE )) || exit 130
    PG_ACTIVE=0
    pg_restore
    printf '\n  %s⚠ interrupted — partial report so far:%s\n\n' "$PG_WARN" "$PG_RESET"
    [[ -s "$PG_REPORT" ]] && cat "$PG_REPORT"
    rm -rf "$PG_TMP"
    trap - EXIT
    exit 130
}

# ---------------------------------------------------------------------------
# ARG NORMALISATION — `-a/--all/-v/--verbose` mean "give me everything" to
# this suite, but 39 tools' own parsers reject an unknown flag with
# "Unknown option: --all". Page mode is OFF whenever one of them is present,
# so dropping it is exactly equivalent to the tool's own default behaviour —
# except the run no longer dies. Tools that implement a flag of their own
# (sniffz --all) and action tools keep their arguments untouched.
#
# This MUST sit at top level: inside a function, `set --` would only touch
# that function's positional parameters and the tool would still see the flag.
# ---------------------------------------------------------------------------
# Tools that implement -a/--all THEMSELVES (sniffz --all = every connection)
# must keep it; everything else is normalised. helpz used to be here too — it
# does not need to be: stripping --all sets PG_ARGS_STRIPPED, which is exactly
# the "no page, show everything" answer helpz wants anyway.
PG_KEEP_FLAGS_TOOLS=" sniffz "
if [[ -n "${1:-}" ]]; then
    case "$PG_ACTION_TOOLS" in
        *" ${0##*/} "*) ;;                      # action tools: untouched
        *)
            _pg_keep=() _pg_all=0 _pg_force=0
            for _pg_a in "$@"; do
                case "$_pg_a" in
                    # page-mode controls: every tool may have these stripped,
                    # including ones that own a flag of the same name.
                    --page|--brief) _pg_force=1 ;;
                    -a|--all|-v|--verbose)
                        case "$PG_KEEP_FLAGS_TOOLS" in
                            *" ${0##*/} "*) _pg_keep+=("$_pg_a") ;;  # the tool owns it
                            *) _pg_all=1 ;;
                        esac
                        ;;
                    *) _pg_keep+=("$_pg_a") ;;
                esac
            done
            # --all/-v mean "everything": never page. --page means the
            # opposite — force the page even down a pipe — so it must NOT
            # set the no-page flag.
            (( _pg_all )) && PG_ARGS_STRIPPED=1
            (( _pg_force )) && PG_FORCE=1
            if (( ${#_pg_keep[@]} != $# )); then set -- "${_pg_keep[@]}"; fi
            unset _pg_keep _pg_a _pg_all _pg_force
            ;;
    esac
fi

# ---------- go -------------------------------------------------------------
# NO auto-init at source time: lib/common.sh calls pg_init AFTER its
# self-bootstrap (which may prompt on the tty). Sourcing this file only
# defines the machinery — helpz and standalone scripts call pg_init themselves.
