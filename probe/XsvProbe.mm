// XsvProbe — in-app validation probe for xsvViewer.macos. NOT part of the plugin.
//
// Installed by the orchestrator as plugins/XsvProbe/XsvProbe.dylib next to the plugin,
// it drives the real app from NPPN_READY and writes [PASS]/[FAIL] lines plus a final
// "RESULT: ALL PASS" to /tmp/claude-502/xsv-probe/xsv-probe.log, then touches
// /tmp/claude-502/xsv-probe/xsv-probe-done.
//
// Driver pattern (host bead nppmac-c3e.19): a REPEATING NSTimer pump with a due-time
// ledger; every wait that spans plugin- or probe-initiated tab churn (DOOPEN, the
// export's IDM_FILE_NEW, closes) is a pure wait — the pump makes no host calls while
// one is pending. Expectations were frozen offline against the core library
// (probe/PROBE.md has the freeze run).
//
// Compile (from the repo root):
//   clang++ -std=c++17 -fobjc-arc -ObjC++ -dynamiclib -O2 -arch arm64 -arch x86_64 \
//     -I ../../notepad-plus-plus-macos/src -I ../../notepad-plus-plus-macos/scintilla/include \
//     -framework Cocoa -o probe/XsvProbe.dylib probe/XsvProbe.mm

#import <Cocoa/Cocoa.h>

#include <sys/stat.h>

#include <cstdio>
#include <cstring>
#include <string>

#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"

#define IDM_FILE_CLOSE 41003

static NppData g_npp;
static FuncItem g_item[1];
static FILE* g_log = nullptr;
static int g_pass = 0, g_fail = 0;
static NSTimer* g_pump = nil;
static int g_warmup = 0;
static int g_pendingStep = -1;
static CFAbsoluteTime g_due = 0;
static bool g_inPump = false;

static const char* kDir = "/tmp/claude-502/xsv-probe";
static NSString* const kCsvPath = @"/tmp/claude-502/xsv-probe/sample.csv";
static NSString* const kTsvPath = @"/tmp/claude-502/xsv-probe/tabs.tsv";

// Frozen offline against the core (see PROBE.md):
static const char* kExportCsv =
    "name,score,size\nAlpha,3.5,10\nBeta,1.25,2\nGamma,NA,30\n\"Delta, Inc\",10,7\n";
static const char* kRow0Tsv = "Alpha\t3.5\t10\n";

static intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return g_npp._sendMessage(g_npp._nppHandle, msg, w, l);
}
static uintptr_t sciHandle() {
    int view = 0;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&view);
    return view == 1 ? g_npp._scintillaSecondHandle : g_npp._scintillaMainHandle;
}
static intptr_t sci(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return g_npp._sendMessage(sciHandle(), msg, w, l);
}

static void logLine(const char* fmt, ...) {
    if (!g_log) return;
    va_list args;
    va_start(args, fmt);
    vfprintf(g_log, fmt, args);
    va_end(args);
    fputc('\n', g_log);
    fflush(g_log);
}

static void check(bool ok, const char* what) {
    (ok ? g_pass : g_fail)++;
    logLine("[%s] %s", ok ? "PASS" : "FAIL", what);
}

static void next(int step, double delaySeconds) {
    g_pendingStep = step;
    g_due = CFAbsoluteTimeGetCurrent() + delaySeconds;
}

// ---- AppKit ground truth -------------------------------------------------------------------------

static NSTableView* findTable() {
    Class tableClass = NSClassFromString(@"XsvTableView");
    if (!tableClass) return nil;
    for (NSWindow* window in [NSApp windows]) {
        NSMutableArray<NSView*>* queue = [NSMutableArray arrayWithObject:window.contentView];
        while (queue.count) {
            NSView* view = queue.firstObject;
            [queue removeObjectAtIndex:0];
            if ([view isKindOfClass:tableClass]) return (NSTableView*)view;
            [queue addObjectsFromArray:view.subviews];
        }
    }
    return nil;
}

static NSView* panelRoot(NSTableView* table) {
    // scrollView -> clip -> table; the panel root is the scroll view's superview chain top
    NSView* view = table.enclosingScrollView;
    return view.superview ?: view;
}

static NSView* findInPanel(NSTableView* table, Class cls, NSString* title) {
    NSView* root = panelRoot(table);
    NSMutableArray<NSView*>* queue = [NSMutableArray arrayWithObject:root];
    while (queue.count) {
        NSView* view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([view isKindOfClass:cls]) {
            if (!title) return view;
            if ([view isKindOfClass:[NSButton class]] && [((NSButton*)view).title isEqualToString:title])
                return view;
        }
        [queue addObjectsFromArray:view.subviews];
    }
    return nil;
}

static NSString* cellString(NSTableView* table, NSInteger row, NSString* identifier) {
    for (NSUInteger i = 0; i < table.tableColumns.count; ++i) {
        NSTableColumn* column = table.tableColumns[i];
        if (![column.identifier isEqualToString:identifier]) continue;
        id<NSTableViewDataSource> dataSource = table.dataSource;
        if (![dataSource respondsToSelector:@selector(tableView:viewForTableColumn:row:)]) return nil;
        id view = [(id)dataSource tableView:table viewForTableColumn:column row:row];
        if ([view isKindOfClass:[NSTableCellView class]]) return ((NSTableCellView*)view).textField.stringValue;
        return nil;
    }
    return nil;
}

static NSTableColumn* columnWithIdentifier(NSTableView* table, NSString* identifier) {
    for (NSTableColumn* column in table.tableColumns) {
        if ([column.identifier isEqualToString:identifier]) return column;
    }
    return nil;
}

static void clickHeader(NSTableView* table, NSString* identifier) {
    NSTableColumn* column = columnWithIdentifier(table, identifier);
    id<NSTableViewDelegate> delegate = table.delegate;
    if (column && [delegate respondsToSelector:@selector(tableView:didClickTableColumn:)])
        [delegate tableView:table didClickTableColumn:column];
}

static bool invokePluginCommand(const char* itemTitle) {
    NSMenu* mainMenu = [NSApp mainMenu];
    for (NSMenuItem* top in mainMenu.itemArray) {
        if (![top.submenu.title isEqualToString:@"Plugins"]) continue;
        for (NSMenuItem* pluginItem in top.submenu.itemArray) {
            if (![pluginItem.title isEqualToString:@"xsvViewer++"]) continue;
            NSMenu* submenu = pluginItem.submenu;
            for (NSInteger i = 0; i < (NSInteger)submenu.itemArray.count; ++i) {
                if ([submenu.itemArray[(NSUInteger)i].title isEqualToString:@(itemTitle)]) {
                    [submenu performActionForItemAtIndex:i];
                    return true;
                }
            }
        }
    }
    return false;
}

static void closeActiveTab() {  // probe-created fixtures only; savepoint avoids any Save prompt
    sci(SCI_SETSAVEPOINT);
    npp(NPPM_MENUCOMMAND, 0, IDM_FILE_CLOSE);
}

static NSString* statusLeftText(NSTableView* table) {
    NSView* root = panelRoot(table);
    NSMutableArray<NSView*>* queue = [NSMutableArray arrayWithObject:root];
    while (queue.count) {
        NSView* view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([view isKindOfClass:[NSTextField class]]) {
            NSString* value = ((NSTextField*)view).stringValue;
            if ([value containsString:@"rows"]) return value;
        }
        [queue addObjectsFromArray:view.subviews];
    }
    return @"";
}

// ---- Steps ----------------------------------------------------------------------------------------

static void finish() {
    logLine("RESULT: %s (%d/%d)", g_fail == 0 ? "ALL PASS" : "FAILURES", g_pass, g_pass + g_fail);
    fclose(g_log);
    g_log = nullptr;
    [g_pump invalidate];
    g_pump = nil;
    FILE* done = fopen("/tmp/claude-502/xsv-probe/xsv-probe-done", "w");
    if (done) fclose(done);
}

static void runStep(int step) {
    @try {
        NSTableView* table = findTable();
        switch (step) {
            case 0: {
                [[NSFileManager defaultManager] createDirectoryAtPath:@(kDir)
                                          withIntermediateDirectories:YES
                                                           attributes:nil
                                                                error:nil];
                NSString* csv = @"name,score,size\nAlpha,3.5,10\nBeta,1.25,2\nGamma,NA,30\n\"Delta, Inc\",10,7\n";
                [csv writeToFile:kCsvPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
                [@"a\tb\n1\tx\n2\ty\n" writeToFile:kTsvPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
                npp(NPPM_DOOPEN, 0, (intptr_t)kCsvPath.UTF8String);
                next(1, 1.5);  // pure wait across the open churn
                break;
            }
            case 1: {
                const bool visible = table && table.window && !table.hiddenOrHasHiddenAncestor;
                check(visible, "auto-open presented the table panel for a .csv");
                if (!table) { finish(); return; }
                check(table.numberOfRows == 4, "4 data rows");
                check(table.numberOfColumns == 4, "gutter + 3 columns");
                check(columnWithIdentifier(table, @"0") && columnWithIdentifier(table, @"1") &&
                          columnWithIdentifier(table, @"2") &&
                          [columnWithIdentifier(table, @"1").title isEqualToString:@"score"],
                      "columns map to file columns; score header title");
                check([cellString(table, 0, @"0") isEqualToString:@"Alpha"], "cell(0,name) == Alpha");
                check([cellString(table, 3, @"0") isEqualToString:@"Delta, Inc"],
                      "quoted cell collapses to 'Delta, Inc'");
                check([cellString(table, 2, @"1") isEqualToString:@"NA"], "missing token shown as NA");
                next(2, 0.3);
                break;
            }
            case 2:
                clickHeader(table, @"1");  // sort score ascending
                next(3, 0.5);
                break;
            case 3:
                check([cellString(table, 0, @"0") isEqualToString:@"Beta"], "numeric sort asc: Beta first");
                check([cellString(table, 3, @"0") isEqualToString:@"Gamma"], "missing value sorts last");
                clickHeader(table, @"1");  // descending
                next(4, 0.5);
                break;
            case 4:
                check([cellString(table, 0, @"0") isEqualToString:@"Delta, Inc"],
                      "numeric sort desc: Delta, Inc first");
                clickHeader(table, @"1");  // third click clears the sort
                next(5, 0.5);
                break;
            case 5: {
                check([cellString(table, 0, @"0") isEqualToString:@"Alpha"], "third header click clears sort");
                NSSearchField* filter = (NSSearchField*)findInPanel(table, [NSSearchField class], nil);
                check(filter != nil, "global filter field present in the toolbar");
                if (filter) {
                    filter.stringValue = @">2";
                    [filter sendAction:filter.action to:filter.target];
                }
                next(6, 1.0);  // 250 ms debounce
                break;
            }
            case 6: {
                check(table.numberOfRows == 3, "global filter >2 leaves 3 rows");
                NSButton* clear = (NSButton*)findInPanel(table, [NSButton class], @"Clear filters");
                check(clear != nil, "Clear filters button present");
                [clear performClick:nil];
                next(7, 0.8);
                break;
            }
            case 7: {
                check(table.numberOfRows == 4, "Clear filters restores 4 rows");
                columnWithIdentifier(table, @"1").width = 222;  // manual width -> remembered layout
                next(8, 0.5);
                break;
            }
            case 8:
                check(invokePluginCommand("Export View as CSV"), "Export View as CSV menu item invoked");
                next(9, 1.5);  // pure wait: the export runs IDM_FILE_NEW (tab churn)
                break;
            case 9: {
                const size_t length = (size_t)sci(SCI_GETLENGTH);
                const char* text = (const char*)sci(SCI_GETCHARACTERPOINTER);
                const bool match = text && length == strlen(kExportCsv) && memcmp(text, kExportCsv, length) == 0;
                check(match, "exported CSV tab is byte-identical to the frozen export");
                if (!match && text) logLine("  got %zu bytes: %.120s", length, text);
                closeActiveTab();
                // The close activates a neighbor tab; make sample.csv current again for the
                // copy test (same-stack churn, then one pure wait covers both).
                npp(NPPM_DOOPEN, 0, (intptr_t)kCsvPath.UTF8String);
                next(10, 1.8);  // pure wait across the close + reactivate churn
                break;
            }
            case 10: {
                [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
                if ([table respondsToSelector:@selector(copy:)])
                    [(id)table copy:nil];
                NSString* clip = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
                check([clip isEqualToString:@(kRow0Tsv)], "Copy puts the selected row on the clipboard as TSV");
                npp(NPPM_DOOPEN, 0, (intptr_t)kTsvPath.UTF8String);
                next(11, 1.5);  // pure wait across the open churn
                break;
            }
            case 11: {
                check(table.numberOfRows == 2, "panel follows the newly opened .tsv (2 rows)");
                NSString* status = statusLeftText(table);
                check([status containsString:@"Tab"], "status bar names the detected Tab delimiter");
                check(invokePluginCommand("Table Panel"), "Table Panel menu item invoked (hide)");
                next(12, 0.8);
                break;
            }
            case 12:
                check(!table || !table.window || table.hiddenOrHasHiddenAncestor,
                      "panel hidden after the toggle");
                closeActiveTab();  // tabs.tsv
                next(13, 1.5);
                break;
            case 13:
                closeActiveTab();  // sample.csv -> rememberLayout writes the layouts ini
                next(14, 1.5);
                break;
            case 14: {
                char config[1024] = {};
                npp(NPPM_GETPLUGINSCONFIGDIR, sizeof config, (intptr_t)config);
                NSString* layouts = [NSString stringWithFormat:@"%s/xsvViewer.layouts.ini", config];
                NSString* content = [NSString stringWithContentsOfFile:layouts
                                                              encoding:NSUTF8StringEncoding
                                                                 error:nil] ?: @"";
                check([content containsString:@"sample.csv"] && [content containsString:@"222"],
                      "closed file's layout (width 222) persisted to xsvViewer.layouts.ini");
                finish();
                break;
            }
            default:
                break;
        }
    } @catch (NSException* e) {
        logLine("[FAIL] exception in step %d: %s", step, e.reason.UTF8String);
        ++g_fail;
        finish();
    }
}

static void pump() {
    if (g_inPump || !g_log) return;
    g_inPump = true;
    if (g_warmup < 3) {
        if (++g_warmup == 3) next(0, 0.1);
    } else if (g_pendingStep >= 0 && CFAbsoluteTimeGetCurrent() >= g_due) {
        const int step = g_pendingStep;
        g_pendingStep = -1;
        runStep(step);
    }
    g_inPump = false;
}

// ---- Plugin exports -------------------------------------------------------------------------------

static void probeNoop() {}

extern "C" __attribute__((visibility("default"))) void setInfo(NppData data) {
    g_npp = data;
    strlcpy(g_item[0]._itemName, "XsvProbe (no-op)", sizeof g_item[0]._itemName);
    g_item[0]._pFunc = probeNoop;
    g_item[0]._pShKey = nullptr;
}

extern "C" __attribute__((visibility("default"))) const char* getName() { return "XsvProbe"; }

extern "C" __attribute__((visibility("default"))) FuncItem* getFuncsArray(int* count) {
    *count = 1;
    return g_item;
}

extern "C" __attribute__((visibility("default"))) void beNotified(SCNotification* notification) {
    if (notification->nmhdr.code == NPPN_READY && !g_pump) {
        mkdir("/tmp/claude-502", 0755);
        mkdir(kDir, 0755);
        g_log = fopen("/tmp/claude-502/xsv-probe/xsv-probe.log", "w");
        logLine("XsvProbe starting");
        g_pump = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer*) { pump(); }];
    }
    if (g_log) pump();
}

extern "C" __attribute__((visibility("default"))) intptr_t messageProc(uint32_t, uintptr_t, intptr_t) {
    return 1;
}

extern "C" __attribute__((visibility("default"))) BOOL isUnicode() { return TRUE; }
