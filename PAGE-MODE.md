# One-page mode — the suite answers in one screen

Every diagnostic tool now has two faces:

```bash
./cpuz              # one page + a letter menu   (interactive terminal)
./cpuz --all        # the whole report           (also: -a, -v, --verbose)
./cpuz --page       # the one page, then exit    (pipes, AI, scripts)
./cpuz --json | jq  # untouched — page mode never touches JSON
PAGE_MODE=0 ./cpuz  # old behaviour, for tests and orchestrators
```

Non-interactive runs (pipes, `> file`, CI, `testz`, `allz`) get the **full
report**, unchanged — an AI reading a command's output wants everything, and
it cannot press keys. Only a real terminal gets the page.

## What the page shows

| block | source | who fills it |
|---|---|---|
| header + rule | tool name, host, uptime, clock | automatic |
| verdict badge | `CRITICAL` / `WARNING` / `HEALTHY` + counts + seconds | automatic (`emit_verdict` state) |
| 🎯 what matters | 2-column KPI grid with bars | **the tool, via `pg_kpi`** |
| findings | first lines of `CRITICAL_ISSUES[]` / `WARN_ENTRIES[]` | automatic |
| ⚡ do this next | `NEXT_TOOL_MAP` | automatic |
| 📂 detail menu | section headers found in the full report | automatic |

The page is **auto-fitted**: rows are budgeted from `tput lines` (a 24-row
terminal gets 24 rows, a 50-row terminal gets more), and blocks are dropped
lowest-priority-first so it never scrolls.

## Adding KPIs to a tool

`pg_kpi` is a no-op unless the run is paged, so it is safe everywhere.

```bash
pg_kpi <emoji> <label> <value> [pct]
```

* **≤ 6 KPIs**, ideally 4 (2 rows of 2). Each cell is ~36 columns wide:
  `🧠 ram 28% of 31GB ███░░░░ 28%` — keep `value` short (≤ 16 chars).
* `pct` is `0..100` for anything where higher is worse (load, swap, temp,
  usage), or `-1` for a plain fact (model, cores, DDR type). It is normalised
  inside `pg_kpi`, so pass `"5.36"` or `"97.4"` freely — never do the maths
  in bash arithmetic (a decimal load average will blow up `$(( ))`).
* Put the block **next to the tool's own `section "… HEADLINE"`** — every
  tool that has one already decided what matters; the KPIs are that box,
  compressed. Otherwise put it just before `section "VERDICT"`.
* Use `pg_note "…"` for one full-width line that does not fit a cell
  (a CPU model string, a part number).

### Where a tool's headline lives

Tools with their own summary box (best starting point):
`aiz bootz cpuz diskz gpuz memoryz networkz pciz powerz specz sqlz usbz`

## Testing a change

```bash
bash -n <tool>                                   # syntax
# page mode: must fit, must not hang
printf 'q' | timeout 30 script -qec 'stty -echo; ./<tool>' /dev/null > /tmp/p.raw 2>&1
python3 /tmp/opencode/helpz-study/render.py /tmp/p.raw /tmp/p.png
#   → prints "N rows x M cols": rows <= terminal height, cols <= 80
# full report: must be byte-identical in size to before the change
./<tool> 2>&1 | wc -l
./<tool> --json >/dev/null && echo json-ok
```

`render.py` is a small terminal emulator → PNG, so the page can be *looked*
at instead of guessed at.

## The menu keys

```
[b] [c] [d] …   the report's own sections, in order — a, then back to the menu
[a] / [A]        the whole report, exactly as a pipe would get it
[j]             JSON (built in the background while you read the page)
[?]             what the keys do
[q]             quit
```

Section letters start at **b** because **a** is the one key everybody presses
first: it means "show me everything". The menu always spells out which letter
opens which section, so nothing has to be remembered.

## Two more blocks

```bash
pg_suggest <tool> <reason>   # a green "→ tool — reason" line, after the findings
pg_table  <col> ...          # set a table's header row
pg_trow   <cell> ...         # add a row (max 4 are drawn)
```

`pg_table` renders a compact box table — the right shape for "top 3 of
something" (the three busiest disks, the five loudest services). It is only
drawn when the budget still has room for it, so it can never push the page
past one screen.

## A page never blocks on input

Everything a tool asks the reader must be answerable **on the terminal**:
in one-page mode stdout *and* stderr are the report file, so a normal
`read -p` prompt lands somewhere nobody can see it and the tool hangs
silently behind the "scanning…" line. Either write the prompt to
`/dev/tty` (what `trustz` now does) or skip it while `PG_ACTIVE=1` — but
never wait for an answer the reader cannot see. The only input the page
itself waits for is its own menu.

## If your tool has its own `EXIT` trap

`pg_finish` is normally reached two ways: the `pg_finish` call at the end of
`emit_verdict`, and the `EXIT` trap `pg_init` installs. **A tool that installs
its own `EXIT` trap replaces ours** — and a tool that does that *and* never
calls `emit_verdict` will never draw its page (the reader sees only the
"scanning…" line, and the report stays in a temp file).

Chain it, which is what `filez`, `networkz` and `securityz` now do:

```bash
trap 'rc=$?; pg_finish "$rc"; rm -rf "$MY_TMP"; exit $rc' EXIT
```

QA catches this: a tool whose page never renders reports `EMPTY(n rows)`.

## Rules

1. Never edit `lib/page.sh` or `lib/common.sh` to make one tool work — if the
   framework is wrong, say so instead of working around it.
2. Never change what `--all`, `--json`, or a pipe produces.
3. No tool may block on the menu when stdin is not a tty (page mode is off
   then anyway — do not re-enable it).
4. Action tools (`pushz pullz clonez installz setupz cleanupz bootablez runz
   allz timingz testz livez checkz chartz searchz studyz aiz kernelz hardenz
   abusez helpz`) are listed in `PG_ACTION_TOOLS` and stay as they are.
