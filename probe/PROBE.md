# XsvProbe — in-app validation plan (NOT yet run)

Written by the offline port agent; the orchestrator runs this serially in the real app.
`probe/XsvProbe.dylib` is compiled (universal) but has never been installed.

## Setup

1. App fully quit; live plugins dir holds only `Config`.
2. Install the plugin: `cmake --install build` (→ `plugins/xsvViewer/xsvViewer.dylib`).
3. Install the probe: `probe/XsvProbe.dylib` → `plugins/XsvProbe/XsvProbe.dylib`
   (compile line in the XsvProbe.mm header, already built).
4. Fresh state: remove `plugins/Config/xsvViewer.ini` and
   `plugins/Config/xsvViewer.layouts.ini` if present; clear `/tmp/claude-502/xsv-probe/`.
5. Launch with a KEEPER tab: `open -a "Nextpad++" <keeper>`; wait ~25 s for
   `/tmp/claude-502/xsv-probe/xsv-probe-done`; read `xsv-probe.log`.

The probe creates its own fixtures under `/tmp/claude-502/xsv-probe/` (sample.csv,
tabs.tsv), closes every tab it opens (SCI_SETSAVEPOINT before IDM_FILE_CLOSE so no
Save prompt can appear), and ends with the panel hidden.

## What it proves (19 checks)

- Auto-open: opening a `.csv` presents the docked table panel (default `autoOpen`).
- 4 data rows, gutter + 3 columns, header titles from the file.
- Quoted cell `"Delta, Inc"` collapses; missing token `NA` shown.
- Header click sorts numerically ascending (Beta first, missing last), second click
  descending (Delta, Inc first), third click clears (file order back).
- Global filter `>2` leaves 3 rows; the toolbar's Clear filters restores 4.
- Export View as CSV lands in a new tab **byte-identical** to the frozen export.
- Copy puts the selected row on the clipboard as TSV (`Alpha\t3.5\t10\n`).
- The panel follows a newly activated `.tsv` buffer; the status bar names the detected
  Tab delimiter.
- Table Panel menu toggle hides the panel.
- A manual column width (222) set on the open file persists to
  `Config/xsvViewer.layouts.ini` when the file closes.

## Frozen expectations

Computed offline against the core library (scratch tool, 2026-12-27) for
`sample.csv = name,score,size / Alpha,3.5,10 / Beta,1.25,2 / Gamma,NA,30 / "Delta, Inc",10,7`:

- detect: delimiter `,`, header yes; 4 rows × 3 columns
- score asc: Beta, Alpha, "Delta, Inc", Gamma(NA last) · desc: "Delta, Inc", Alpha, Beta, Gamma
- global filter `>2`: 3 rows (Alpha, Gamma, Delta)
- export CSV with header: 76 bytes, quotes only around `"Delta, Inc"`
- row-0 TSV: `Alpha\t3.5\t10\n` (14 bytes)
- tabs.tsv: delimiter TAB, 2 rows

## Cleanup after the run

Remove `plugins/XsvProbe/`, `plugins/Config/xsvViewer.ini`,
`plugins/Config/xsvViewer.layouts.ini`, `/tmp/claude-502/xsv-probe/`; park the plugin.

## Manual checks for the visual pass

Header context menu (sort, Filter this column… popover, alignment, decimals, fit,
set width, hide/show, Columns…), cell context menu (copy variants, show/hide this
value, Show in text), Enter/double-click jumping the caret to the cell in the text
(1.1.5 host also refocuses the editor via NPPM_FOCUSEDITOR), Columns dialog (search,
reorder, check/uncheck, double-click reveal), Options window (5 pages, live preview,
Reset/Cancel/OK, colour wells light+dark, font family/size), heatmap colour scale
(Values → Colour numbers by value), zebra/grid-line/row-number toggles, dark mode
(Theme: Follow Nextpad++), decimal-comma file, a 1M-row CSV (open stays interactive;
offline perf: 2M rows index in ~0.5 s), panel restore at relaunch (visible at quit →
reopens via SETPANELINFO invoking the Table Panel toggle).

## Deliberate divergences (also in README.md)

Panel-mode-first: no in-tab overlay (and with it no read-only lock), row selection
instead of cell rectangles, no frozen columns in 1.0.0 (layout field persists), filter
row → header-menu popover, Ctrl+wheel zoom → Options font size, "Column filters"
toolbar button → "Clear filters".
