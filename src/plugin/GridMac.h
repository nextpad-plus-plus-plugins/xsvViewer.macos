// The table itself — macOS port of the upstream owner-drawn Grid (xsvViewer 1.0.1, GPL-3.0).
//
// The Windows Grid is a fully custom virtual owner-draw control. On macOS the same model/view
// code drives a view-based NSTableView, which is natively virtualized (only visible rows get
// views), so 1M-row files stay cheap. Deliberate divergences from the Windows grid:
//   - selection is per ROW (native NSTableView selection), not a cell rectangle; the "current
//     cell" for Enter / double-click is the clicked column
//   - frozen columns are not in 1.0.0 (NSTableView cannot express them; the layout field is
//     kept and persisted so Windows-saved layouts round-trip)
//   - the per-column filter row under the header became a header context-menu popover
//   - Ctrl+wheel zoom became the font settings in Options
#pragma once

#import <Cocoa/Cocoa.h>

#include "Document.h"
#include "Export.h"

@class XsvGridController;
class TableHost;

class GridMac {
public:
    void create(TableHost* host);
    NSView* view() const;                 // the scroll view, for layout in the panel
    void setDocument(Document* document);
    void refresh(bool structure);         // data or layout changed
    void optionsChanged();                // fonts, sizes or colours changed
    void fitColumns();                    // back to content width for every column
    void focusGrid();

    // Rows currently selected, as source-row indices in display order (for copy and stats).
    std::vector<size_t> selectedSourceRows() const;
    void copySelection(xsv::ExportFormat format, bool header);

private:
    XsvGridController* controller_ = nil;
};
