// The plugin as the rest of the UI sees it — macOS port of the upstream plugin:: API.
//
// Differences from Windows (xsvViewer 1.0.1, GPL-3.0):
//   - no HWNDs: dialogs attach to the key window, the grid lives in the docked panel
//   - no widen()/narrow(): everything is UTF-8 end to end
//   - no registerEdit()/message hook: AppKit's responder chain routes keys natively
//   - the in-tab overlay is gone (panel-mode-first port) — see README.md
#pragma once

#include <cstdint>
#include <string>

#include "Export.h"
#include "Options.h"

class Document;

namespace plugin {

xsv::Options& options();
const xsv::Palette& palette();
bool darkMode();

void optionsChanged();   // options() was modified: repaint everything, keep it for next time
void saveOptions();

void toggleTable();      // show the active buffer as a table in the docked panel
void showCellInText(Document& document, size_t row, size_t column);
void exportView(Document& document, xsv::ExportFormat format);
void resetLayout();

void showOptionsDialog();
void showColumnsDialog(Document& document);
bool promptNumber(const char* label, int& value);

// Host access for the UI layer (implemented by PluginMain.mm).
intptr_t nppSend(uint32_t msg, uintptr_t wParam = 0, intptr_t lParam = 0);
intptr_t sciActive(uint32_t msg, uintptr_t wParam = 0, intptr_t lParam = 0);

// The grid asks for these when the user interacts with the panel.
Document* panelDocument();

}  // namespace plugin
