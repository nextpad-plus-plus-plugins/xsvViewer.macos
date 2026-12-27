# xsvViewer++ for Nextpad++ (macOS)

macOS port of [xsvViewer](https://github.com/mgalhu/xsvViewer) 1.0.1 by Markus Galhuber
(GPL-3.0): shows CSV/TSV/delimited files as a sortable, filterable table — delimiter /
header / comment / decimal-comma detection, regex and numeric filters, per-file column
layouts, value heatmaps, CSV/TSV/Markdown export, light + dark palettes. The core
engine (`src/core/`) is upstream code verbatim; 1M-row files stay cheap because only
row offsets are indexed and only visible cells are parsed.

macOS port Copyright (C) 2026 Andrew Letov. GPL-3.0.

## Build

```sh
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j8          # xsvViewer.dylib (universal, minOS 11) + xsvtests
./build/xsvtests                 # 127 tests; --perf for the 2M-row timing pass
cmake --install build            # → ~/Library/Application Support/Nextpad++/plugins/xsvViewer/
```

## Deliberate divergences from the Windows plugin

**Panel-mode-first.** The Windows build can replace the text of the active tab with
the table (a sibling HWND over the Scintilla rect, a wndproc subclass and a
WH_GETMESSAGE keyboard hook). On macOS editor views are per tab and not visible to
plugins, so the **docked panel is the table view**: "Table / Text" (⌃⌥T) shows the
active buffer as a table in the panel, "Table Panel" (⌃⌥⇧T) toggles the panel, and the
panel always mirrors the active buffer — exactly the Windows *panel mode*. With the
overlay went its read-only text lock. An in-tab table remains a possible future mode.

Smaller adaptations:

- Selection is per **row** (native table behavior), not a cell rectangle; Enter /
  double-click uses the clicked column. Status-bar stats cover the selected rows ×
  visible columns.
- Frozen columns are not in 1.0.0 (NSTableView cannot express them); the layout field
  still round-trips so Windows-saved layouts survive.
- The in-grid per-column filter row became a **header context-menu popover**
  ("Filter this column…"); the "Column filters" toolbar button became "Clear filters".
- Ctrl+wheel zoom became the font settings in Options (live preview).
- `std::from_chars`/`to_chars` for doubles are unavailable at minOS 11; the port uses
  locale-pinned `strtod_l` and a shortest-fixed formatter with the same semantics
  (tests `mac_*` in `tests/test_core.cpp` pin them).
- Scintilla is always UTF-8 on macOS, so the Windows code-page layer is gone.

Host compatibility: works on Nextpad++ 1.1.3+. The only 1.1.5-gated call is
NPPM_FOCUSEDITOR after "Show in text" (older hosts simply keep focus where it was).
NPPN_FILERENAMED path updates arrive on 1.1.5+; earlier hosts catch up at the next save.

## Layout on disk

- `src/core/` — upstream engine, portable C++20 (verbatim apart from Text.cpp above)
- `src/plugin/` — macOS plugin layer (Document model port, NSTableView grid, panel
  host, dialogs, Nextpad++ shell)
- `tests/` — upstream unit tests + macOS-port additions
- `probe/` — in-app validation probe and its plan/run record (PROBE.md)
