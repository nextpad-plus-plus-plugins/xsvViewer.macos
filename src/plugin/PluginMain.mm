// Nextpad++ integration — macOS port of the upstream PluginMain.cpp (xsvViewer 1.0.1, GPL-3.0).
//
// Panel-mode-first port: the Windows in-tab overlay (a sibling HWND covering the Scintilla
// rect, driven by a wndproc subclass and a WH_GETMESSAGE hook) has no macOS equivalent —
// editor views are per tab and not plugin-visible — so the docked panel IS the table view.
// "Table / Text" shows the active buffer as a table in the panel (and toggles it away);
// the panel mirrors whichever buffer is active, exactly like the Windows panel mode.
// Because nothing covers the text, the Windows read-only lock went with the overlay.
#import <Cocoa/Cocoa.h>

#include <algorithm>
#include <cctype>
#include <fstream>
#include <map>
#include <memory>
#include <set>
#include <sstream>
#include <string>

#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"

#include "Document.h"
#include "Ini.h"
#include "Options.h"
#include "Plugin.h"
#include "TableHostMac.h"

using namespace xsv;

namespace {

constexpr char kPluginName[] = "xsvViewer++";
constexpr char kModuleName[] = "xsvViewer";
constexpr char kGuideUrl[] = "https://github.com/mgalhu/xsvViewer/blob/main/docs/USER_GUIDE.md";
constexpr size_t kMaxRememberedFiles = 500;
constexpr double kRefreshDelaySec = 0.3;
constexpr double kRefreshDelayLargeSec = 2.0;
constexpr size_t kLargeDocument = 32 * 1024 * 1024;

#define IDM_FILE_NEW 41001  // menuCmdID.h value, dispatched by the host's NPPM_MENUCOMMAND

// Nextpad++ stores CmdPanel's index to reopen the panel, so that one must keep its position.
enum CommandIndex {
    CmdToggle, CmdPanel, CmdSeparator1, CmdColumns, CmdOptions, CmdSeparator2,
    CmdExportCsv, CmdExportTsv, CmdExportMarkdown, CmdSeparator3, CmdReset, CmdGuide, CmdAbout, CmdCount
};

NppData g_npp;
FuncItem g_items[CmdCount];
// Control+Option chords, matching the Windows Ctrl+Alt ones (⌘ chords are the host's).
ShortcutKey g_toggleKey{true, true, false, false, 'T'};
ShortcutKey g_panelKey{true, true, true, false, 'T'};

Options g_options;
Ini g_layouts;
std::string g_parsingKey;
std::string g_configDir;
bool g_dark = false;
bool g_ready = false;
bool g_initialized = false;
bool g_shuttingDown = false;

std::map<uintptr_t, std::unique_ptr<Document>> g_documents;
std::set<uintptr_t> g_autoShown;  // buffers whose auto-open already presented the panel once
std::unique_ptr<TableHost> g_panel;
uintptr_t g_panelHandle = 0;
bool g_panelVisible = false;
NSTimer* g_refreshTimer = nil;

intptr_t npp(uint32_t msg, uintptr_t wParam = 0, intptr_t lParam = 0) {
    return g_npp._sendMessage ? g_npp._sendMessage(g_npp._nppHandle, msg, wParam, lParam) : 0;
}

uintptr_t activeSciHandle() {
    int view = 0;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&view);
    return view == 1 ? g_npp._scintillaSecondHandle : g_npp._scintillaMainHandle;
}

intptr_t sci(uint32_t msg, uintptr_t wParam = 0, intptr_t lParam = 0) {
    return g_npp._sendMessage ? g_npp._sendMessage(activeSciHandle(), msg, wParam, lParam) : 0;
}

uintptr_t currentBuffer() { return (uintptr_t)npp(NPPM_GETCURRENTBUFFERID); }

std::string pathOf(uintptr_t buffer) {
    char path[1024] = {};
    if (npp(NPPM_GETFULLPATHFROMBUFFERID, buffer, (intptr_t)path) <= 0) return {};
    return path;
}

// ---- Settings on disk ------------------------------------------------------------------------

std::string readFile(const std::string& path) {
    std::ifstream file(path, std::ios::binary);
    std::stringstream content;
    content << file.rdbuf();
    return content.str();
}

void writeFile(const std::string& path, const std::string& content) {
    std::ofstream file(path, std::ios::binary | std::ios::trunc);
    file.write(content.data(), (std::streamsize)content.size());
}

std::string optionsPath() { return g_configDir + "/xsvViewer.ini"; }
std::string layoutsPath() { return g_configDir + "/xsvViewer.layouts.ini"; }

std::string sectionFor(const Document& document) {
    std::string path = document.path();
    std::transform(path.begin(), path.end(), path.begin(),
                   [](unsigned char c) { return (char)std::tolower(c); });
    return path;
}

bool isFileOnDisk(const Document& document) { return document.path().find('/') != std::string::npos; }

void rememberLayout(Document& document) {
    if (!g_options.rememberLayout || !document.layoutDirty() || !isFileOnDisk(document) || !document.loaded())
        return;
    const std::string section = sectionFor(document);
    g_layouts.removeSection(section);  // re-adding moves it to the end, the most recent place
    saveLayout(document.layout(), g_layouts, section);
    document.markLayoutSaved();

    const std::vector<std::string> sections = g_layouts.sections();
    for (size_t i = 0; i + kMaxRememberedFiles < sections.size(); ++i) g_layouts.removeSection(sections[i]);
}

// ---- Which documents exist -------------------------------------------------------------------

bool matchesAutoOpen(const Document& document) {
    if (!g_options.autoOpen || !isFileOnDisk(document)) return false;
    const std::string extension = document.extension();
    if (extension.empty()) return false;
    std::string_view list = g_options.extensions;
    while (!list.empty()) {
        const size_t split = list.find(';');
        std::string entry(list.substr(0, split));
        std::transform(entry.begin(), entry.end(), entry.begin(),
                       [](unsigned char c) { return (char)std::tolower(c); });
        if (entry == extension) return true;
        if (split == std::string_view::npos) break;
        list.remove_prefix(split + 1);
    }
    return false;
}

// create == false still creates the entry for a file that opens as a table by itself.
Document* documentFor(uintptr_t buffer, bool create) {
    const auto found = g_documents.find(buffer);
    if (found != g_documents.end()) return found->second.get();

    auto document = std::make_unique<Document>(buffer);
    document->setPath(pathOf(buffer));
    const bool automatic = matchesAutoOpen(*document);
    if (!automatic && !create) return nullptr;

    document->tableMode = automatic;
    DocLayout layout;
    if (g_options.rememberLayout && isFileOnDisk(*document) && loadLayout(g_layouts, sectionFor(*document), layout))
        document->layout() = std::move(layout);
    return g_documents.emplace(buffer, std::move(document)).first->second.get();
}

// ---- Panel -----------------------------------------------------------------------------------

void updateMenuChecks() {
    const auto found = g_documents.find(currentBuffer());
    npp(NPPM_SETMENUITEMCHECK, (uintptr_t)g_items[CmdToggle]._cmdID,
        found != g_documents.end() && found->second->tableMode && g_panelVisible);
    npp(NPPM_SETMENUITEMCHECK, (uintptr_t)g_items[CmdPanel]._cmdID, g_panelVisible);
}

void readIntoDocument(Document& document) {
    const size_t length = (size_t)sci(SCI_GETLENGTH);
    const char* text = (const char*)sci(SCI_GETCHARACTERPOINTER);
    document.readFrom(text, text ? length : 0);
}

void syncPanel() {
    if (!g_panel || !g_panelVisible) return;
    const uintptr_t buffer = currentBuffer();
    Document* document = buffer ? documentFor(buffer, true) : nullptr;
    if (document) readIntoDocument(*document);
    g_panel->attach(document);
}

void syncAll() {
    if (!g_ready || g_shuttingDown) return;
    syncPanel();
    updateMenuChecks();
}

void ensurePanel() {
    if (g_panel) return;
    g_panel = std::make_unique<TableHost>();
    g_panel->create();
    g_panelHandle = (uintptr_t)npp(NPPM_DMM_REGISTERPANEL, (uintptr_t)g_panel->view(), (intptr_t)kPluginName);
    if (g_panelHandle) {
        // Restore metadata: the host re-opens a visible-at-quit panel by invoking CmdPanel,
        // and only when the panel is still hidden — a plain toggle is exactly right here
        // because this plugin never self-restores the panel at startup.
        NppPanelInfo info{kModuleName, CmdPanel};
        npp(NPPM_DMM_SETPANELINFO, g_panelHandle, (intptr_t)&info);
    }
}

void showPanel(bool show) {
    ensurePanel();
    if (!g_panelHandle) return;  // registration failed (no main window yet?)
    npp(show ? NPPM_DMM_SHOWPANEL : NPPM_DMM_HIDEPANEL, g_panelHandle);
    g_panelVisible = show;
    if (!show && g_panel) g_panel->attach(nullptr);
    syncAll();
}

// ---- Theme -----------------------------------------------------------------------------------

void applyTheme() {
    g_dark = g_options.theme == Theme::Dark ||
             (g_options.theme == Theme::FollowNotepad && npp(NPPM_ISDARKMODEENABLED) != 0);
}

// ---- Plugin lifetime -------------------------------------------------------------------------

void initialize() {
    if (g_initialized) return;
    g_initialized = true;

    char directory[1024] = {};
    npp(NPPM_GETPLUGINSCONFIGDIR, sizeof directory, (intptr_t)directory);
    g_configDir = directory;
    if (!g_configDir.empty())
        [[NSFileManager defaultManager] createDirectoryAtPath:@(g_configDir.c_str())
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];

    Ini ini;
    ini.parse(readFile(optionsPath()));
    loadOptions(ini, g_options);
    // One-time macOS migration: the upstream default font is Windows'. 9 pt Segoe maps
    // to the system font at a readable size; a user-chosen font is left alone.
    if (g_options.fontFace == "Segoe UI") {
        g_options.fontFace = "System";
        g_options.fontSize = std::max(g_options.fontSize, 11);
    }
    g_layouts.parse(readFile(layoutsPath()));
    applyTheme();
}

void shutdown() {
    g_shuttingDown = true;
    [g_refreshTimer invalidate];
    g_refreshTimer = nil;

    for (auto& [buffer, document] : g_documents) rememberLayout(*document);
    plugin::saveOptions();
    if (!g_configDir.empty()) writeFile(layoutsPath(), g_layouts.serialize());

    if (g_panel) {
        g_panel->attach(nullptr);
        if (g_panelHandle) npp(NPPM_DMM_UNREGISTERPANEL, g_panelHandle);
    }
}

void refreshTables() {
    if (g_shuttingDown) return;
    if (g_options.autoRefresh) syncPanel();
}

void scheduleRefresh() {
    const size_t length = (size_t)sci(SCI_GETLENGTH);
    [g_refreshTimer invalidate];
    // Repeating timer invalidated in the handler — one-shots can be silently lost around
    // plugin-initiated tab churn (host bead nppmac-c3e.19); repeating timers never are.
    g_refreshTimer = [NSTimer scheduledTimerWithTimeInterval:length > kLargeDocument ? kRefreshDelayLargeSec
                                                            : kRefreshDelaySec
                                                     repeats:YES
                                                       block:^(NSTimer* timer) {
        [timer invalidate];
        if (g_refreshTimer == timer) g_refreshTimer = nil;
        refreshTables();
    }];
}

void forgetDocument(uintptr_t buffer) {
    const auto found = g_documents.find(buffer);
    if (found == g_documents.end()) return;
    rememberLayout(*found->second);
    if (!g_configDir.empty()) writeFile(layoutsPath(), g_layouts.serialize());
    if (g_panel && g_panel->document() == found->second.get()) g_panel->attach(nullptr);
    g_autoShown.erase(buffer);
    g_documents.erase(found);
}

size_t offsetOfCell(const Document& document, size_t row, size_t column) {
    const Table& table = document.table();
    if (row >= table.rowCount()) return 0;
    std::vector<Cell> cells;
    table.readRow(row, cells);
    return column < cells.size() ? cells[column].offset : table.rowOffset(row);
}

void selectCaretCell(Document& document) {
    size_t row = 0, column = 0;
    const size_t caret = (size_t)sci(SCI_GETCURRENTPOS);
    if (document.table().locate(caret, row, column) && document.revealRow(row))
        document.requestRevealColumn(column);
}

// ---- Menu commands ---------------------------------------------------------------------------

void commandToggle() { plugin::toggleTable(); }

void commandPanel() {
    initialize();
    showPanel(!g_panelVisible);
}

Document* activeDocument() {
    const uintptr_t buffer = currentBuffer();
    Document* document = buffer ? documentFor(buffer, true) : nullptr;
    if (document) readIntoDocument(*document);
    return document;
}

void commandColumns() {
    initialize();
    if (Document* document = activeDocument()) plugin::showColumnsDialog(*document);
}

void commandOptions() {
    initialize();
    plugin::showOptionsDialog();
}

void commandExport(ExportFormat format) {
    initialize();
    if (Document* document = activeDocument()) plugin::exportView(*document, format);
}
void commandExportCsv() { commandExport(ExportFormat::Csv); }
void commandExportTsv() { commandExport(ExportFormat::Tsv); }
void commandExportMarkdown() { commandExport(ExportFormat::Markdown); }
void commandReset() { plugin::resetLayout(); }

void commandGuide() {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@(kGuideUrl)]];
}

void commandAbout() {
    NSAlert* alert = [[NSAlert alloc] init];
    alert.messageText = @"xsvViewer++ 1.0.0";
    alert.informativeText =
        @"Shows delimited text files as an adjustable table in a docked panel.\n\n"
        @"⌃⌥T\tshow the file as a table\n"
        @"⌃⌥⇧T\ttable panel on / off\n"
        @"Return\tshow the cell in the text\n"
        @"Esc\tclear the filters\n"
        @"⌘C copy, ⇧⌘C with header\n\n"
        @"Right-click a column header for sorting, filters and column settings.\n"
        @"Plugins → xsvViewer++ → User Guide has everything else.\n\n"
        @"Copyright © 2026 Markus Galhuber. GPL-3.0.\n"
        @"macOS port © 2026 Andrew Letov.";
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

void addCommand(CommandIndex index, const char* name, PFUNCPLUGINCMD function, ShortcutKey* key = nullptr) {
    FuncItem& item = g_items[index];
    strlcpy(item._itemName, name, sizeof item._itemName);
    item._pFunc = function;
    item._pShKey = key;
}

}  // namespace

// ---- plugin:: API ----------------------------------------------------------------------------

namespace plugin {

Options& options() { return g_options; }
const Palette& palette() { return g_dark ? g_options.dark : g_options.light; }
bool darkMode() { return g_dark; }

intptr_t nppSend(uint32_t msg, uintptr_t wParam, intptr_t lParam) { return npp(msg, wParam, lParam); }
intptr_t sciActive(uint32_t msg, uintptr_t wParam, intptr_t lParam) { return sci(msg, wParam, lParam); }

Document* panelDocument() { return g_panel ? g_panel->document() : nullptr; }

void optionsChanged() {
    applyTheme();

    // Most options only change how things are drawn. Font changes must not re-read every open file.
    Ini parsing;
    xsv::Options comparable;
    comparable.parse = g_options.parse;
    comparable.missingTokens = g_options.missingTokens;
    comparable.naturalSort = g_options.naturalSort;
    comparable.caseSensitiveFilter = g_options.caseSensitiveFilter;
    xsv::saveOptions(comparable, parsing);
    std::string key = parsing.serialize();
    if (key != g_parsingKey) {
        g_parsingKey = std::move(key);
        for (auto& [buffer, document] : g_documents) document->refreshForOptions();
    }

    if (g_panel) g_panel->optionsChanged();
}

void saveOptions() {
    if (g_configDir.empty()) return;
    Ini ini;
    xsv::saveOptions(g_options, ini);
    writeFile(optionsPath(), ini.serialize());
}

void toggleTable() {
    initialize();
    const uintptr_t buffer = currentBuffer();
    if (!buffer) return;
    Document* document = documentFor(buffer, true);

    const bool showing = g_panelVisible && g_panel && g_panel->document() == document;
    if (showing) {
        document->tableMode = false;
        showPanel(false);
    } else {
        document->tableMode = true;
        readIntoDocument(*document);
        showPanel(true);
        selectCaretCell(*document);
        g_panel->grid().focusGrid();
    }
    syncAll();
}

void showCellInText(Document& document, size_t row, size_t column) {
    if (document.buffer() != currentBuffer()) return;  // the panel always mirrors the active buffer
    const size_t offset = offsetOfCell(document, row, column);
    sci(SCI_GOTOPOS, offset);
    sci(SCI_SCROLLCARET);
    // Put the caret to work in the editor (host 1.1.5+; older hosts return 0 and the
    // click focus stays where it is — graceful).
    npp(NPPM_FOCUSEDITOR);
}

void exportView(Document& document, ExportFormat format) {
    const size_t rows = document.viewRows();
    std::string text = exportTable(document.table(), document.viewOrNull(), 0, rows ? rows - 1 : 0,
                                         document.visibleList(), format, true);
    // Core (verbatim upstream) emits CRLF; new tabs on this host are LF.
    size_t pos = 0;
    while ((pos = text.find("\r\n", pos)) != std::string::npos)
        text.erase(pos, 1);
    npp(NPPM_MENUCOMMAND, 0, IDM_FILE_NEW);  // runs inline on the main thread on this host
    sci(SCI_ADDTEXT, text.size(), (intptr_t)text.data());
    sci(SCI_GOTOPOS, 0);
}

void resetLayout() {
    initialize();
    Document* document = activeDocument();
    if (!document) return;
    g_layouts.removeSection(sectionFor(*document));
    document->resetLayout();
    document->markLayoutSaved();
}

}  // namespace plugin

// ---- Nextpad++ exports -----------------------------------------------------------------------

extern "C" __attribute__((visibility("default"))) void setInfo(NppData data) {
    g_npp = data;
    addCommand(CmdToggle, "Table / Text", commandToggle, &g_toggleKey);
    addCommand(CmdPanel, "Table Panel", commandPanel, &g_panelKey);
    addCommand(CmdSeparator1, "", nullptr);
    addCommand(CmdColumns, "Columns...", commandColumns);
    addCommand(CmdOptions, "Options...", commandOptions);
    addCommand(CmdSeparator2, "", nullptr);
    addCommand(CmdExportCsv, "Export View as CSV", commandExportCsv);
    addCommand(CmdExportTsv, "Export View as TSV", commandExportTsv);
    addCommand(CmdExportMarkdown, "Export View as Markdown", commandExportMarkdown);
    addCommand(CmdSeparator3, "", nullptr);
    addCommand(CmdReset, "Reset Layout of This File", commandReset);
    addCommand(CmdGuide, "User Guide", commandGuide);
    addCommand(CmdAbout, "About", commandAbout);
}

extern "C" __attribute__((visibility("default"))) const char* getName() { return kPluginName; }

extern "C" __attribute__((visibility("default"))) FuncItem* getFuncsArray(int* count) {
    *count = CmdCount;
    return g_items;
}

extern "C" __attribute__((visibility("default"))) void beNotified(SCNotification* notification) {
    const auto& header = notification->nmhdr;
    switch (header.code) {
        case NPPN_READY:
            initialize();
            g_ready = true;
            syncAll();
            break;
        case NPPN_BUFFERACTIVATED: {
            if (!g_ready) break;
            // Auto-open: the first time a matching file is seen, present the panel once.
            const uintptr_t buffer = (uintptr_t)header.idFrom;
            Document* document = buffer ? documentFor(buffer, false) : nullptr;
            if (document && document->tableMode && g_options.autoOpen && !g_panelVisible &&
                !g_autoShown.count(buffer)) {
                g_autoShown.insert(buffer);
                showPanel(true);
            }
            syncAll();
            break;
        }
        case NPPN_FILERENAMED:   // 1.1.5+ emission; on 1.1.4 the path updates at the next save
        case NPPN_FILESAVED: {   // Save As changes the path too
            const auto found = g_documents.find((uintptr_t)header.idFrom);
            if (found != g_documents.end()) found->second->setPath(pathOf((uintptr_t)header.idFrom));
            break;
        }
        case NPPN_FILEBEFORECLOSE:
            forgetDocument((uintptr_t)header.idFrom);
            break;
        case NPPN_DARKMODECHANGED:
            plugin::optionsChanged();
            break;
        case NPPN_SHUTDOWN:
            shutdown();
            break;
        case SCN_MODIFIED:
            if (g_ready && !g_shuttingDown && g_panelVisible &&
                (notification->modificationType & (SC_MOD_INSERTTEXT | SC_MOD_DELETETEXT)))
                scheduleRefresh();
            break;
        case SCN_UPDATEUI:
            if (g_ready && g_panel && g_panelVisible && g_options.followCaret &&
                (notification->updated & SC_UPDATE_SELECTION)) {
                Document* document = g_panel->document();
                if (document && document->buffer() == currentBuffer()) selectCaretCell(*document);
            }
            break;
        default:
            break;
    }
}

extern "C" __attribute__((visibility("default"))) intptr_t messageProc(uint32_t, uintptr_t, intptr_t) {
    return 1;
}

extern "C" __attribute__((visibility("default"))) BOOL isUnicode() { return TRUE; }
