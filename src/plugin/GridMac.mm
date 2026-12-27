// macOS grid — view-based NSTableView over the upstream Document model.
// See GridMac.h for the deliberate divergences from the Windows owner-draw grid.
#import "GridMac.h"

#import "TableHostMac.h"

#include <algorithm>
#include <cmath>
#include <string>
#include <vector>

#include "Plugin.h"
#include "Text.h"

using namespace xsv;

// ---- Shared helpers ----------------------------------------------------------------------------

NSColor* xsvNSColor(Color c) {  // Color is 0x00BBGGRR (COLORREF layout); convert via sRGB
    return [NSColor colorWithSRGBRed:(c & 0xFF) / 255.0
                               green:((c >> 8) & 0xFF) / 255.0
                                blue:((c >> 16) & 0xFF) / 255.0
                               alpha:1.0];
}

static Color mixColor(Color a, Color b, double t) {
    const auto channel = [&](int shift) {
        const double from = (a >> shift) & 0xFF, to = (b >> shift) & 0xFF;
        return static_cast<Color>(std::lround(from + (to - from) * t)) << shift;
    };
    return channel(0) | channel(8) | channel(16);
}

static double luminance(Color c) {
    return 0.299 * (c & 0xFF) + 0.587 * ((c >> 8) & 0xFF) + 0.114 * ((c >> 16) & 0xFF);
}

static Color scaleColor(const Options& o, double position) {
    return position < 0.5 ? mixColor(o.scaleLow, o.scaleMid, position * 2)
                          : mixColor(o.scaleMid, o.scaleHigh, (position - 0.5) * 2);
}

NSFont* xsvGridFont(bool header) {
    const Options& o = plugin::options();
    const CGFloat size = std::max(o.fontSize, 6);
    const bool bold = header && o.headerBold;
    if (o.fontFace.empty() || o.fontFace == "System" || o.fontFace == "Segoe UI")
        return [NSFont systemFontOfSize:size weight:bold ? NSFontWeightSemibold : NSFontWeightRegular];
    NSFont* font = [NSFont fontWithName:@(o.fontFace.c_str()) size:size];
    if (!font) return [NSFont systemFontOfSize:size weight:bold ? NSFontWeightSemibold : NSFontWeightRegular];
    if (bold) font = [[NSFontManager sharedFontManager] convertFont:font toHaveTrait:NSBoldFontMask];
    return font;
}

// Single-line display: cap pathological cells, keep UTF-8 boundaries, show breaks as ↵.
static NSString* xsvCellString(std::string_view text) {
    constexpr size_t kMaxCellBytes = 1024;
    size_t length = std::min(text.size(), kMaxCellBytes);
    while (length && length < text.size() && (static_cast<unsigned char>(text[length]) & 0xC0) == 0x80) --length;
    NSString* s = [[NSString alloc] initWithBytes:text.data() length:length encoding:NSUTF8StringEncoding];
    if (!s) s = @"";
    if ([s rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]].location != NSNotFound) {
        s = [[s componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]
            componentsJoinedByString:@"↵"];
    }
    return s;
}

// ---- Row view: palette background, zebra, selection --------------------------------------------

@interface XsvRowView : NSTableRowView
@property(nonatomic) BOOL zebraRow;
@end

@implementation XsvRowView
- (void)drawBackgroundInRect:(NSRect)dirtyRect {
    const Palette& p = plugin::palette();
    const Options& o = plugin::options();
    [xsvNSColor(o.zebra && self.zebraRow ? p.zebra : p.background) setFill];
    NSRectFill(dirtyRect);
    if (o.showGridH) {
        [xsvNSColor(p.grid) setFill];
        NSRectFill(NSMakeRect(dirtyRect.origin.x, NSMaxY(self.bounds) - 1, dirtyRect.size.width, 1));
    }
}
- (void)drawSelectionInRect:(NSRect)dirtyRect {
    const Palette& p = plugin::palette();
    const bool focused = self.emphasized;
    [xsvNSColor(focused ? p.selection : mixColor(p.selection, p.background, 0.45)) setFill];
    NSRectFill(dirtyRect);
}
- (BOOL)isOpaque { return NO; }
@end

// ---- Cell view: optional own background (heatmap), palette text colours -------------------------

@interface XsvCellView : NSTableCellView
@property(nonatomic, strong) NSColor* cellBackground;  // nil = row background shows through
@property(nonatomic, strong) NSColor* normalText;
@property(nonatomic, strong) NSColor* selectedText;
@property(nonatomic) BOOL gridV;
@end

@implementation XsvCellView
- (void)drawRect:(NSRect)dirtyRect {
    if (self.cellBackground && self.backgroundStyle != NSBackgroundStyleEmphasized) {
        [self.cellBackground setFill];
        NSRectFill(self.bounds);
    }
    if (self.gridV) {
        [xsvNSColor(plugin::palette().grid) setFill];
        NSRectFill(NSMakeRect(NSMaxX(self.bounds) - 1, 0, 1, self.bounds.size.height));
    }
    [super drawRect:dirtyRect];
}
- (void)setBackgroundStyle:(NSBackgroundStyle)style {
    [super setBackgroundStyle:style];
    self.textField.textColor = style == NSBackgroundStyleEmphasized ? self.selectedText : self.normalText;
    [self setNeedsDisplay:YES];
}
@end

// ---- Header cell: accent underline when the column has a filter --------------------------------

@interface XsvHeaderCell : NSTableHeaderCell
@property(nonatomic) BOOL filteredColumn;
@end

@implementation XsvHeaderCell
- (void)drawWithFrame:(NSRect)cellFrame inView:(NSView*)controlView {
    [super drawWithFrame:cellFrame inView:controlView];
    if (self.filteredColumn) {
        [xsvNSColor(plugin::palette().accent) setFill];
        NSRectFill(NSMakeRect(cellFrame.origin.x, NSMaxY(cellFrame) - 3, cellFrame.size.width - 1, 3));
    }
}
@end

// ---- Controller interface ----------------------------------------------------------------------

@interface XsvGridController : NSObject <NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate> {
  @public
    Document* doc_;
    TableHost* host_;
    std::vector<size_t> visibleCache_;        // signature for column rebuilds
    std::vector<int> autoWidths_;             // by file column, points
    size_t autoWidthsFor_;
    std::vector<Cell> rowCells_;              // one-row cache
    size_t cachedRow_, cachedView_, cachedContent_;
    std::string scratch_, format_;
    size_t menuSourceRow_, menuFileColumn_;   // cell menu context
    size_t popoverFileColumn_;
    CGFloat asciiWidths_[128];
    CGFloat wideCharWidth_;
}
@property(nonatomic, strong) NSScrollView* scrollView;
@property(nonatomic, strong) NSTableView* tableView;
@property(nonatomic) BOOL rebuilding;
@property(nonatomic) BOOL gutter;
@property(nonatomic, strong) NSPopover* filterPopover;
@property(nonatomic, strong) NSTextField* filterPopoverField;
@property(nonatomic, strong) NSTimer* popoverTimer;

- (void)build:(TableHost*)host;
- (void)setDocument:(Document*)document;
- (void)refreshStructure:(BOOL)structure;
- (void)applyOptions;
- (void)copyFormat:(ExportFormat)format withHeader:(BOOL)header;
- (std::vector<size_t>)selectedSourceRows;
- (NSMenu*)headerMenuForColumn:(NSInteger)columnIndex;
- (NSMenu*)cellMenuForRow:(NSInteger)row column:(NSInteger)columnIndex;
- (void)showInTextCurrent;
- (void)clearFiltersKey;
@end

// ---- Header view: per-column context menu -------------------------------------------------------

@interface XsvHeaderView : NSTableHeaderView
@property(nonatomic, weak) XsvGridController* controller;
@end

@implementation XsvHeaderView
- (NSMenu*)menuForEvent:(NSEvent*)event {
    const NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    const NSInteger column = [self columnAtPoint:p];
    if (column < 0) return nil;
    return [self.controller headerMenuForColumn:column];
}
@end

// ---- Table view: keys, copy, cell context menu --------------------------------------------------

@interface XsvTableView : NSTableView
@property(nonatomic, weak) XsvGridController* controller;
@end

@implementation XsvTableView
- (NSMenu*)menuForEvent:(NSEvent*)event {
    const NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    const NSInteger row = [self rowAtPoint:p];
    const NSInteger column = [self columnAtPoint:p];
    if (row < 0 || column < 0) return nil;
    if (![self.selectedRowIndexes containsIndex:(NSUInteger)row])
        [self selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
    return [self.controller cellMenuForRow:row column:column];
}
- (void)keyDown:(NSEvent*)event {
    const unichar key = event.charactersIgnoringModifiers.length ? [event.charactersIgnoringModifiers characterAtIndex:0] : 0;
    const NSEventModifierFlags mods = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    if ((key == NSCarriageReturnCharacter || key == NSEnterCharacter) && !(mods & ~NSEventModifierFlagNumericPad)) {
        [self.controller showInTextCurrent];
        return;
    }
    if (key == 0x1B) {  // Esc clears the filters, like the Windows grid
        [self.controller clearFiltersKey];
        return;
    }
    if ((mods & (NSEventModifierFlagCommand | NSEventModifierFlagShift)) ==
            (NSEventModifierFlagCommand | NSEventModifierFlagShift) &&
        (key == 'c' || key == 'C')) {
        [self.controller copyFormat:ExportFormat::Tsv withHeader:YES];
        return;
    }
    [super keyDown:event];
}
- (void)copy:(id)sender {
    [self.controller copyFormat:ExportFormat::Tsv withHeader:NO];
}
- (BOOL)validateUserInterfaceItem:(id<NSValidatedUserInterfaceItem>)item {
    if (item.action == @selector(copy:)) return self.numberOfRows > 0;
    return [super validateUserInterfaceItem:item];
}
@end

// ---- Controller ---------------------------------------------------------------------------------

namespace {
constexpr NSUserInterfaceItemIdentifier kGutterId = @"#gutter";

enum MenuTag {
    TagSortAsc = 1, TagSortDesc, TagSortClear, TagFilterColumn, TagFitColumn, TagFitAll, TagSetWidth,
    TagHide, TagShowAll, TagColumns,
    TagCopy, TagCopyHeader, TagCopyCsv, TagCopyMarkdown, TagFilterValue, TagExcludeValue, TagClearFilters,
    TagShowText,
    TagAlignBase = 100,     // + Align
    TagDecimalsBase = 200,  // + 2 + decimals: 200 inherit, 201 raw, 202 = 0 decimals ...
};
}  // namespace

@implementation XsvGridController

- (instancetype)init {
    if ((self = [super init])) {
        doc_ = nullptr;
        host_ = nullptr;
        autoWidthsFor_ = SIZE_MAX;
        cachedRow_ = cachedView_ = cachedContent_ = SIZE_MAX;
        menuSourceRow_ = menuFileColumn_ = 0;
        popoverFileColumn_ = SIZE_MAX;
        wideCharWidth_ = 16;
    }
    return self;
}

- (void)build:(TableHost*)host {
    host_ = host;

    XsvTableView* table = [[XsvTableView alloc] initWithFrame:NSMakeRect(0, 0, 400, 300)];
    table.controller = self;
    if (@available(macOS 11.0, *)) table.style = NSTableViewStylePlain;
    table.allowsColumnReordering = YES;
    table.allowsColumnResizing = YES;
    table.allowsMultipleSelection = YES;
    table.allowsEmptySelection = YES;
    table.columnAutoresizingStyle = NSTableViewNoColumnAutoresizing;
    table.usesAlternatingRowBackgroundColors = NO;
    table.intercellSpacing = NSMakeSize(0, 0);
    table.dataSource = self;
    table.delegate = self;
    table.target = self;
    table.doubleAction = @selector(onDoubleClick:);
    XsvHeaderView* headerView = [[XsvHeaderView alloc] initWithFrame:NSMakeRect(0, 0, 400, 24)];
    headerView.controller = self;
    table.headerView = headerView;
    self.tableView = table;

    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 400, 300)];
    scroll.hasVerticalScroller = YES;
    scroll.hasHorizontalScroller = YES;
    // No scrollers (and no corner-fill square between them) while the
    // content fits — e.g. the empty panel before a table is attached.
    scroll.autohidesScrollers = YES;
    scroll.borderType = NSNoBorder;
    scroll.documentView = table;
    self.scrollView = scroll;

    [self applyOptions];
}

// ---- Fonts and measuring (upstream rebuildFonts/measure/measureWidth) --------------------------

- (void)rebuildMetrics {
    NSFont* font = xsvGridFont(false);
    NSDictionary* attrs = @{NSFontAttributeName : font};
    unichar c;
    for (c = 0; c < 128; ++c) {
        NSString* s = (c >= 32) ? [NSString stringWithCharacters:&c length:1] : @" ";
        asciiWidths_[c] = [s sizeWithAttributes:attrs].width;
    }
    wideCharWidth_ = std::min([@"一" sizeWithAttributes:attrs].width, font.pointSize * 1.6);

    const Options& o = plugin::options();
    const CGFloat lineHeight = std::ceil(font.ascender - font.descender + font.leading);
    self.tableView.rowHeight = lineHeight * std::max(o.linesPerRow, 1) + 2 * o.rowPadding;
}

- (CGFloat)measureWidth:(std::string_view)text {
    CGFloat width = 0;
    for (size_t i = 0; i < text.size(); ++i) {
        const unsigned char c = static_cast<unsigned char>(text[i]);
        if (c < 128) width += asciiWidths_[c];
        else if ((c & 0xC0) != 0x80) width += wideCharWidth_;  // lead byte of a multi-byte character
    }
    return width;
}

- (void)computeAutoWidths {
    if (!doc_ || autoWidthsFor_ == doc_->contentVersion()) return;
    autoWidthsFor_ = doc_->contentVersion();

    const Table& table = doc_->table();
    const size_t columns = table.columnCount();
    const Options& o = plugin::options();
    autoWidths_.assign(columns, 0);
    if (!columns) return;

    constexpr size_t kMaxFitCells = 2000000;
    const CGFloat padding = 2 * o.cellPadding;
    const CGFloat sortRoom = 16;
    std::vector<CGFloat> widths(columns, 0);
    for (size_t c = 0; c < columns; ++c)
        widths[c] = [self measureWidth:table.columnNames()[c]] * 9 / 8 + padding + sortRoom;
    const size_t rows = std::min({static_cast<size_t>(o.autoFitRows), table.rowCount(), kMaxFitCells / columns});
    std::vector<Cell> cells;
    std::string scratch, format;
    for (size_t r = 0; r < rows; ++r) {
        table.readRow(r, cells);
        for (size_t c = 0; c < cells.size(); ++c) {
            const CellText cell = doc_->present(c, table.cellText(cells[c], scratch), format);
            widths[c] = std::max(widths[c], [self measureWidth:cell.text] + padding);
        }
    }
    for (size_t c = 0; c < columns; ++c)
        autoWidths_[c] = std::clamp(static_cast<int>(std::ceil(widths[c])), o.minColumnWidth,
                                    std::max(o.minColumnWidth, o.maxAutoColumnWidth));
}

- (int)columnWidth:(size_t)fileColumn {
    const int manual = doc_->layout().columns[fileColumn].width;
    return manual > 0 ? manual : autoWidths_[fileColumn];
}

// ---- Column (re)building -----------------------------------------------------------------------

- (CGFloat)gutterWidth {
    if (!doc_) return 40;
    const std::string digits = std::to_string(std::max<size_t>(doc_->table().rowCount(), 999));
    return [self measureWidth:digits] + 2 * plugin::options().cellPadding;
}

- (void)rebuildColumns {
    self.rebuilding = YES;
    NSTableView* table = self.tableView;
    while (table.tableColumns.count) [table removeTableColumn:table.tableColumns.lastObject];

    const Options& o = plugin::options();
    self.gutter = o.showRowNumbers;
    if (doc_ && doc_->loaded()) {
        if (self.gutter) {
            NSTableColumn* col = [[NSTableColumn alloc] initWithIdentifier:kGutterId];
            col.title = @"";
            col.width = [self gutterWidth];
            col.minWidth = 20;
            XsvHeaderCell* cell = [[XsvHeaderCell alloc] initTextCell:@""];
            col.headerCell = cell;
            col.resizingMask = NSTableColumnNoResizing;
            [table addTableColumn:col];
        }
        const auto& names = doc_->table().columnNames();
        for (size_t position = 0; position < doc_->visibleColumns(); ++position) {
            const size_t fileColumn = doc_->fileColumn(position);
            NSTableColumn* col = [[NSTableColumn alloc]
                initWithIdentifier:[NSString stringWithFormat:@"%zu", fileColumn]];
            XsvHeaderCell* cell = [[XsvHeaderCell alloc] initTextCell:xsvCellString(names[fileColumn])];
            cell.filteredColumn = !doc_->columnFilter(fileColumn).empty();
            cell.font = xsvGridFont(true);
            col.headerCell = cell;
            col.width = [self columnWidth:fileColumn];
            col.minWidth = std::max(o.minColumnWidth / 2, 10);
            col.maxWidth = 100000;
            [table addTableColumn:col];
        }
        visibleCache_ = doc_->visibleList();
    } else {
        visibleCache_.clear();
    }
    [self refreshSortIndicators];
    self.rebuilding = NO;
}

- (void)refreshSortIndicators {
    if (!doc_) return;
    const auto& sort = doc_->sort();
    for (NSTableColumn* col in self.tableView.tableColumns) {
        if ([col.identifier isEqualToString:kGutterId]) continue;
        const size_t fileColumn = static_cast<size_t>(col.identifier.longLongValue);
        const auto key = std::find_if(sort.begin(), sort.end(),
                                      [&](const SortKey& k) { return k.column == fileColumn; });
        NSImage* image = nil;
        if (key != sort.end())
            image = [NSImage imageNamed:key->descending ? @"NSDescendingSortIndicator" : @"NSAscendingSortIndicator"];
        [self.tableView setIndicatorImage:image inTableColumn:col];
        XsvHeaderCell* cell = (XsvHeaderCell*)col.headerCell;
        if ([cell isKindOfClass:[XsvHeaderCell class]])
            cell.filteredColumn = !doc_->columnFilter(fileColumn).empty();
    }
    [self.tableView.headerView setNeedsDisplay:YES];
}

- (BOOL)columnsMatchDocument {
    if (!doc_ || !doc_->loaded()) return self.tableView.tableColumns.count == 0;
    if (self.gutter != plugin::options().showRowNumbers) return NO;
    return visibleCache_ == doc_->visibleList();
}

- (void)syncColumnWidths {
    if (!doc_) return;
    self.rebuilding = YES;
    for (NSTableColumn* col in self.tableView.tableColumns) {
        if ([col.identifier isEqualToString:kGutterId]) {
            col.width = [self gutterWidth];
            continue;
        }
        const size_t fileColumn = static_cast<size_t>(col.identifier.longLongValue);
        if (fileColumn >= doc_->layout().columns.size()) continue;
        const CGFloat wanted = [self columnWidth:fileColumn];
        if (std::fabs(col.width - wanted) > 0.5) col.width = wanted;
    }
    self.rebuilding = NO;
}

// ---- Refresh (upstream Grid::refresh) ----------------------------------------------------------

- (void)setDocument:(Document*)document {
    [self closeFilterPopover];
    doc_ = document;
    autoWidthsFor_ = SIZE_MAX;
    cachedRow_ = SIZE_MAX;
    [self refreshStructure:YES];
}

- (void)refreshStructure:(BOOL)structure {
    // A width or order change that ORIGINATED in the table view (live column drag/resize)
    // notifies the model, which notifies back here mid-NSTableView-callout. The view already
    // shows the change; rebuilding or reloading inside the callout would fight the drag.
    if (self.rebuilding) return;
    NSTableView* table = self.tableView;
    if (structure) {
        cachedRow_ = SIZE_MAX;
        if (doc_) [self computeAutoWidths];
        if (![self columnsMatchDocument]) [self rebuildColumns];
        else {
            [self syncColumnWidths];
            [self refreshSortIndicators];
        }
        self.rebuilding = YES;
        [table reloadData];
        // Keep the model's cursor row selected across sorts and filters.
        if (doc_ && doc_->viewRows() && doc_->selection.cursorRow < doc_->viewRows()) {
            [table selectRowIndexes:[NSIndexSet indexSetWithIndex:doc_->selection.cursorRow]
               byExtendingSelection:NO];
        }
        self.rebuilding = NO;
    }
    size_t reveal;
    if (doc_ && doc_->takeRevealColumn(reveal)) {
        doc_->selection.cursorColumn = doc_->selection.anchorColumn = reveal;
        [self revealCursor:reveal];
    } else if (!structure && doc_ && doc_->viewRows()) {
        // Selection-only change (e.g. follow-caret): reflect the model cursor.
        const NSInteger row = (NSInteger)std::min(doc_->selection.cursorRow, doc_->viewRows() - 1);
        if (table.selectedRow != row) {
            self.rebuilding = YES;
            [table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
            self.rebuilding = NO;
        }
        [table scrollRowToVisible:row];
    }
}

- (void)revealCursor:(size_t)position {
    if (!doc_ || !doc_->viewRows()) return;
    const NSInteger row = (NSInteger)std::min(doc_->selection.cursorRow, doc_->viewRows() - 1);
    self.rebuilding = YES;
    [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
    self.rebuilding = NO;
    [self.tableView scrollRowToVisible:row];
    const NSInteger columnIndex = (NSInteger)position + (self.gutter ? 1 : 0);
    if (columnIndex < (NSInteger)self.tableView.tableColumns.count)
        [self.tableView scrollColumnToVisible:columnIndex];
}

- (void)applyOptions {
    [self rebuildMetrics];
    autoWidthsFor_ = SIZE_MAX;
    const Options& o = plugin::options();
    self.tableView.backgroundColor = xsvNSColor(plugin::palette().background);
    self.tableView.gridStyleMask = NSTableViewGridNone;  // we draw our own grid lines
    self.scrollView.drawsBackground = YES;
    self.scrollView.backgroundColor = xsvNSColor(plugin::palette().background);
    (void)o;
    [self refreshStructure:YES];
}

// ---- Row cache ---------------------------------------------------------------------------------

- (const std::vector<Cell>&)cellsForSourceRow:(size_t)sourceRow {
    if (cachedRow_ != sourceRow || cachedView_ != doc_->viewVersion() || cachedContent_ != doc_->contentVersion()) {
        doc_->table().readRow(sourceRow, rowCells_);
        cachedRow_ = sourceRow;
        cachedView_ = doc_->viewVersion();
        cachedContent_ = doc_->contentVersion();
    }
    return rowCells_;
}

// ---- NSTableViewDataSource / Delegate ----------------------------------------------------------

- (NSInteger)numberOfRowsInTableView:(NSTableView*)tableView {
    return doc_ && doc_->loaded() ? (NSInteger)doc_->viewRows() : 0;
}

- (NSTableRowView*)tableView:(NSTableView*)tableView rowViewForRow:(NSInteger)row {
    XsvRowView* rowView = [tableView makeViewWithIdentifier:@"row" owner:self];
    if (!rowView) {
        rowView = [[XsvRowView alloc] initWithFrame:NSZeroRect];
        rowView.identifier = @"row";
    }
    rowView.zebraRow = (row % 2) != 0;
    return rowView;
}

- (NSView*)tableView:(NSTableView*)tableView viewForTableColumn:(NSTableColumn*)column row:(NSInteger)row {
    if (!doc_ || (size_t)row >= doc_->viewRows()) return nil;
    const Options& o = plugin::options();
    const Palette& p = plugin::palette();

    XsvCellView* cell = [tableView makeViewWithIdentifier:@"cell" owner:self];
    if (!cell) {
        cell = [[XsvCellView alloc] initWithFrame:NSMakeRect(0, 0, 100, 20)];
        cell.identifier = @"cell";
        NSTextField* tf = [[NSTextField alloc] initWithFrame:cell.bounds];
        tf.bezeled = NO;
        tf.bordered = NO;
        tf.drawsBackground = NO;
        tf.editable = NO;
        tf.selectable = NO;
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        tf.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        cell.textField = tf;
        [cell addSubview:tf];
    }
    NSTextField* tf = cell.textField;
    tf.font = xsvGridFont(false);
    tf.allowsExpansionToolTips = o.tooltips;
    tf.maximumNumberOfLines = std::max(o.linesPerRow, 1);
    tf.lineBreakMode = o.linesPerRow > 1 ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
    const CGFloat pad = o.cellPadding;
    tf.frame = NSMakeRect(pad, 0, std::max<CGFloat>(cell.bounds.size.width - 2 * pad, 1), cell.bounds.size.height);

    const size_t sourceRow = doc_->sourceRow((size_t)row);
    if ([column.identifier isEqualToString:kGutterId]) {
        tf.stringValue = [NSString stringWithFormat:@"%zu", sourceRow + 1];
        tf.alignment = NSTextAlignmentRight;
        cell.cellBackground = xsvNSColor(p.gutterBackground);
        cell.normalText = xsvNSColor(p.gutterText);
        cell.selectedText = xsvNSColor(p.gutterText);
        cell.gridV = YES;
        tf.textColor = cell.normalText;
        return cell;
    }

    const size_t fileColumn = static_cast<size_t>(column.identifier.longLongValue);
    const auto& cells = [self cellsForSourceRow:sourceRow];
    CellText shown;
    if (fileColumn < cells.size())
        shown = doc_->present(fileColumn, doc_->table().cellText(cells[fileColumn], scratch_), format_);
    else
        shown.missing = true;

    tf.stringValue = xsvCellString(shown.text);
    switch (doc_->alignOf(fileColumn)) {
        case Align::Right: tf.alignment = NSTextAlignmentRight; break;
        case Align::Center: tf.alignment = NSTextAlignmentCenter; break;
        default: tf.alignment = NSTextAlignmentLeft; break;
    }

    Color textColor = shown.missing && o.dimMissing ? p.missingText : p.text;
    cell.cellBackground = nil;
    double position01;
    if (shown.numeric && doc_->scalePosition(fileColumn, shown.value, position01)) {
        const Color background = scaleColor(o, position01);
        cell.cellBackground = xsvNSColor(background);
        textColor = luminance(background) < 140 ? 0x00FFFFFF : 0x00000000;
    }
    cell.normalText = xsvNSColor(textColor);
    cell.selectedText = xsvNSColor(p.selectionText);
    cell.gridV = o.showGridV;
    tf.textColor = cell.normalText;
    [cell setNeedsDisplay:YES];
    return cell;
}

- (void)tableViewSelectionDidChange:(NSNotification*)note {
    if (self.rebuilding || !doc_) return;
    const NSInteger row = self.tableView.selectedRow;
    if (row >= 0) {
        doc_->selection.cursorRow = doc_->selection.anchorRow = (size_t)row;
        doc_->selection.wholeRows = true;
        doc_->selection.wholeColumns = false;
    }
    if (host_) host_->selectionChangedFromGrid();
}

- (void)tableView:(NSTableView*)tableView didClickTableColumn:(NSTableColumn*)column {
    if (!doc_) return;
    if ([column.identifier isEqualToString:kGutterId]) {  // corner click = select everything
        [tableView selectAll:nil];
        return;
    }
    const size_t fileColumn = static_cast<size_t>(column.identifier.longLongValue);
    const bool additive = ([NSEvent modifierFlags] & NSEventModifierFlagShift) != 0;
    doc_->toggleSort(fileColumn, additive);
}

- (BOOL)tableView:(NSTableView*)tableView shouldReorderColumn:(NSInteger)columnIndex toColumn:(NSInteger)newColumnIndex {
    if (!self.gutter) return YES;
    return columnIndex != 0 && newColumnIndex != 0;  // the row-number gutter stays put
}

- (void)tableViewColumnDidMove:(NSNotification*)note {
    if (self.rebuilding || !doc_) return;
    const NSInteger oldIndex = [note.userInfo[@"NSOldColumn"] integerValue];
    const NSInteger newIndex = [note.userInfo[@"NSNewColumn"] integerValue];
    const NSInteger offset = self.gutter ? 1 : 0;
    const size_t from = (size_t)(oldIndex - offset);
    // Document::moveColumn inserts BEFORE the target position of the ORIGINAL arrangement.
    const size_t to = newIndex > oldIndex ? (size_t)(newIndex - offset) + 1 : (size_t)(newIndex - offset);
    if (from < doc_->visibleColumns()) {
        self.rebuilding = YES;  // the view already moved; the model notify must not re-enter
        doc_->moveColumn(from, to);
        self.rebuilding = NO;
        visibleCache_ = doc_->visibleList();  // the view already matches the new model order
        [self refreshSortIndicators];
    }
}

- (void)tableViewColumnDidResize:(NSNotification*)note {
    if (self.rebuilding || !doc_) return;
    NSTableColumn* column = note.userInfo[@"NSTableColumn"];
    if (!column || [column.identifier isEqualToString:kGutterId]) return;
    const size_t fileColumn = static_cast<size_t>(column.identifier.longLongValue);
    self.rebuilding = YES;
    doc_->setWidth(fileColumn, (int)std::lround(column.width));
    self.rebuilding = NO;
}

- (void)onDoubleClick:(id)sender {
    const NSInteger row = self.tableView.clickedRow;
    const NSInteger column = self.tableView.clickedColumn;
    if (!doc_ || row < 0) return;
    size_t fileColumn = 0;
    if (column >= 0) {
        NSTableColumn* col = self.tableView.tableColumns[(NSUInteger)column];
        if (![col.identifier isEqualToString:kGutterId])
            fileColumn = static_cast<size_t>(col.identifier.longLongValue);
        else if (doc_->visibleColumns())
            fileColumn = doc_->fileColumn(0);
    }
    plugin::showCellInText(*doc_, doc_->sourceRow((size_t)row), fileColumn);
}

- (void)showInTextCurrent {
    if (!doc_ || !doc_->viewRows() || !doc_->visibleColumns()) return;
    const NSInteger row = self.tableView.selectedRow;
    if (row < 0) return;
    plugin::showCellInText(*doc_, doc_->sourceRow((size_t)row),
                           doc_->fileColumn(std::min(doc_->selection.cursorColumn, doc_->visibleColumns() - 1)));
}

- (void)clearFiltersKey {
    if (doc_ && doc_->filtered()) doc_->clearFilters();
}

// ---- Selection export --------------------------------------------------------------------------

- (std::vector<size_t>)selectedSourceRows {
    std::vector<size_t> rows;
    if (!doc_) return rows;
    NSIndexSet* selected = self.tableView.selectedRowIndexes;
    if (selected.count == 0 && doc_->viewRows()) {
        rows.push_back(doc_->sourceRow(std::min(doc_->selection.cursorRow, doc_->viewRows() - 1)));
        return rows;
    }
    rows.reserve(selected.count);
    for (NSUInteger i = selected.firstIndex; i != NSNotFound; i = [selected indexGreaterThanIndex:i]) {
        if (i < doc_->viewRows()) rows.push_back(doc_->sourceRow(i));
    }
    return rows;
}

- (void)copyFormat:(ExportFormat)format withHeader:(BOOL)header {
    if (!doc_ || !doc_->visibleColumns()) return;
    const std::vector<size_t> rows = [self selectedSourceRows];
    if (rows.empty()) return;
    std::string text = exportTable(doc_->table(), &rows, 0, rows.size() - 1, doc_->visibleList(),
                                         format, header);
    // Core (verbatim upstream) emits CRLF; the Mac clipboard speaks LF.
    size_t pos = 0;
    while ((pos = text.find("\r\n", pos)) != std::string::npos)
        text.erase(pos, 1);
    NSString* payload = [[NSString alloc] initWithBytes:text.data()
                                                 length:text.size()
                                               encoding:NSUTF8StringEncoding] ?: @"";
    NSPasteboard* pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
    [pasteboard setString:payload forType:NSPasteboardTypeString];
}

// ---- Menus -------------------------------------------------------------------------------------

- (NSMenuItem*)item:(NSString*)title tag:(NSInteger)tag enabled:(BOOL)enabled checked:(BOOL)checked {
    NSMenuItem* item = [[NSMenuItem alloc] initWithTitle:title action:@selector(onMenu:) keyEquivalent:@""];
    item.target = self;
    item.tag = tag;
    item.enabled = enabled;
    item.state = checked ? NSControlStateValueOn : NSControlStateValueOff;
    return item;
}

- (NSMenu*)headerMenuForColumn:(NSInteger)columnIndex {
    if (!doc_) return nil;
    NSTableColumn* column = self.tableView.tableColumns[(NSUInteger)columnIndex];
    if ([column.identifier isEqualToString:kGutterId]) return nil;
    const size_t fileColumn = static_cast<size_t>(column.identifier.longLongValue);
    if (fileColumn >= doc_->layout().columns.size()) return nil;
    menuFileColumn_ = fileColumn;
    const ColumnLayout layout = doc_->layout().columns[fileColumn];

    NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = NO;
    [menu addItem:[self item:@"Sort ascending" tag:TagSortAsc enabled:YES checked:NO]];
    [menu addItem:[self item:@"Sort descending" tag:TagSortDesc enabled:YES checked:NO]];
    [menu addItem:[self item:@"Clear sort" tag:TagSortClear enabled:!doc_->sort().empty() checked:NO]];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:[self item:@"Filter this column…" tag:TagFilterColumn enabled:YES checked:NO]];
    [menu addItem:[NSMenuItem separatorItem]];

    NSMenu* align = [[NSMenu alloc] initWithTitle:@""];
    align.autoenablesItems = NO;
    const NSString* alignNames[] = {@"Automatic", @"Left", @"Center", @"Right"};
    for (int a = 0; a < 4; ++a)
        [align addItem:[self item:(NSString*)alignNames[a] tag:TagAlignBase + a enabled:YES
                          checked:layout.align == static_cast<Align>(a)]];
    NSMenuItem* alignItem = [[NSMenuItem alloc] initWithTitle:@"Alignment" action:nil keyEquivalent:@""];
    alignItem.submenu = align;
    [menu addItem:alignItem];

    NSMenu* decimals = [[NSMenu alloc] initWithTitle:@""];
    decimals.autoenablesItems = NO;
    [decimals addItem:[self item:@"Use default" tag:TagDecimalsBase enabled:YES
                         checked:layout.decimals == kDecimalsInherit]];
    [decimals addItem:[self item:@"As in the file" tag:TagDecimalsBase + 1 enabled:YES
                         checked:layout.decimals == kDecimalsRaw]];
    [decimals addItem:[NSMenuItem separatorItem]];
    for (int d = 0; d <= 8; ++d)
        [decimals addItem:[self item:[NSString stringWithFormat:@"%d", d] tag:TagDecimalsBase + 2 + d enabled:YES
                             checked:layout.decimals == d]];
    NSMenuItem* decimalsItem = [[NSMenuItem alloc] initWithTitle:@"Decimals" action:nil keyEquivalent:@""];
    decimalsItem.submenu = decimals;
    [menu addItem:decimalsItem];

    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:[self item:@"Fit width" tag:TagFitColumn enabled:YES checked:NO]];
    [menu addItem:[self item:@"Fit all columns" tag:TagFitAll enabled:YES checked:NO]];
    [menu addItem:[self item:@"Set width…" tag:TagSetWidth enabled:YES checked:NO]];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:[self item:@"Hide column" tag:TagHide enabled:doc_->visibleColumns() > 1 checked:NO]];
    [menu addItem:[self item:@"Show all columns" tag:TagShowAll enabled:YES checked:NO]];
    [menu addItem:[self item:@"Columns…" tag:TagColumns enabled:YES checked:NO]];
    return menu;
}

- (NSMenu*)cellMenuForRow:(NSInteger)row column:(NSInteger)columnIndex {
    if (!doc_ || (size_t)row >= doc_->viewRows()) return nil;
    NSTableColumn* column = self.tableView.tableColumns[(NSUInteger)columnIndex];
    menuFileColumn_ = [column.identifier isEqualToString:kGutterId]
                          ? (doc_->visibleColumns() ? doc_->fileColumn(0) : 0)
                          : static_cast<size_t>(column.identifier.longLongValue);
    menuSourceRow_ = doc_->sourceRow((size_t)row);

    NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = NO;
    [menu addItem:[self item:@"Copy" tag:TagCopy enabled:YES checked:NO]];
    [menu addItem:[self item:@"Copy with header" tag:TagCopyHeader enabled:YES checked:NO]];
    [menu addItem:[self item:@"Copy as CSV" tag:TagCopyCsv enabled:YES checked:NO]];
    [menu addItem:[self item:@"Copy as Markdown table" tag:TagCopyMarkdown enabled:YES checked:NO]];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:[self item:@"Show only this value" tag:TagFilterValue enabled:YES checked:NO]];
    [menu addItem:[self item:@"Hide this value" tag:TagExcludeValue enabled:YES checked:NO]];
    [menu addItem:[self item:@"Clear all filters" tag:TagClearFilters enabled:doc_->filtered() checked:NO]];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:[self item:@"Show in text" tag:TagShowText enabled:YES checked:NO]];
    return menu;
}

- (void)onMenu:(NSMenuItem*)item {
    if (!doc_) return;
    const size_t column = menuFileColumn_;
    const size_t source = menuSourceRow_;
    if (column >= doc_->table().columnCount()) return;
    const NSInteger tag = item.tag;

    const auto valueOfCell = [&]() -> std::string {
        std::vector<Cell> cells;
        doc_->table().readRow(source, cells);
        std::string scratch;
        return column < cells.size() ? std::string(doc_->table().cellText(cells[column], scratch)) : std::string();
    };

    if (tag >= TagDecimalsBase) {
        doc_->setDecimals(column, (int)(tag - TagDecimalsBase) + kDecimalsInherit);
        return;
    }
    if (tag >= TagAlignBase) {
        doc_->setAlign(column, static_cast<Align>(tag - TagAlignBase));
        return;
    }
    switch (tag) {
        case TagSortAsc: doc_->setSort(column, false); break;
        case TagSortDesc: doc_->setSort(column, true); break;
        case TagSortClear: doc_->clearSort(); break;
        case TagFilterColumn: [self showFilterPopoverForFileColumn:column]; break;
        case TagFitColumn: doc_->setWidth(column, 0); break;
        case TagFitAll: doc_->fitAllColumns(); break;
        case TagSetWidth: {
            int width = doc_->layout().columns[column].width;
            if (width <= 0) width = column < autoWidths_.size() ? autoWidths_[column] : 120;
            if (plugin::promptNumber("Column width (points):", width)) doc_->setWidth(column, std::max(width, 1));
            break;
        }
        case TagHide: doc_->setHidden(column, true); break;
        case TagShowAll: doc_->setAllHidden(false); break;
        case TagColumns: plugin::showColumnsDialog(*doc_); break;
        case TagCopy: [self copyFormat:ExportFormat::Tsv withHeader:NO]; break;
        case TagCopyHeader: [self copyFormat:ExportFormat::Tsv withHeader:YES]; break;
        case TagCopyCsv: [self copyFormat:ExportFormat::Csv withHeader:YES]; break;
        case TagCopyMarkdown: [self copyFormat:ExportFormat::Markdown withHeader:YES]; break;
        case TagFilterValue: doc_->setColumnFilter(column, "==" + valueOfCell()); break;
        case TagExcludeValue: doc_->setColumnFilter(column, "!==" + valueOfCell()); break;
        case TagClearFilters: doc_->clearFilters(); break;
        case TagShowText: plugin::showCellInText(*doc_, source, column); break;
        default: break;
    }
}

// ---- Column filter popover (replaces the Windows in-grid filter row) ----------------------------

- (void)showFilterPopoverForFileColumn:(size_t)fileColumn {
    if (!doc_) return;
    [self closeFilterPopover];
    popoverFileColumn_ = fileColumn;

    NSInteger columnIndex = -1;
    NSArray<NSTableColumn*>* columns = self.tableView.tableColumns;
    for (NSUInteger i = 0; i < columns.count; ++i) {
        NSTableColumn* col = columns[i];
        if (![col.identifier isEqualToString:kGutterId] &&
            static_cast<size_t>(col.identifier.longLongValue) == fileColumn) {
            columnIndex = (NSInteger)i;
            break;
        }
    }
    if (columnIndex < 0) return;

    NSView* content = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 260, 56)];
    NSTextField* label = [NSTextField labelWithString:
        [NSString stringWithFormat:@"Filter: %@", xsvCellString(doc_->table().columnNames()[fileColumn])]];
    label.frame = NSMakeRect(10, 32, 240, 17);
    label.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    [content addSubview:label];
    NSTextField* field = [[NSTextField alloc] initWithFrame:NSMakeRect(10, 6, 240, 22)];
    field.placeholderString = @"abc   >0.5   /regex/   a & b";
    field.stringValue = @(doc_->columnFilter(fileColumn).c_str()) ?: @"";
    field.delegate = self;
    [content addSubview:field];
    self.filterPopoverField = field;

    NSViewController* vc = [[NSViewController alloc] init];
    vc.view = content;
    NSPopover* popover = [[NSPopover alloc] init];
    popover.contentViewController = vc;
    popover.behavior = NSPopoverBehaviorTransient;
    self.filterPopover = popover;

    NSTableHeaderView* headerView = self.tableView.headerView;
    const NSRect rect = [headerView headerRectOfColumn:columnIndex];
    [popover showRelativeToRect:rect ofView:headerView preferredEdge:NSRectEdgeMaxY];
    [field.window makeFirstResponder:field];
}

- (void)closeFilterPopover {
    [self.popoverTimer invalidate];
    self.popoverTimer = nil;
    if (self.filterPopover) [self.filterPopover close];
    self.filterPopover = nil;
    self.filterPopoverField = nil;
    popoverFileColumn_ = SIZE_MAX;
}

- (void)applyPopoverFilter {
    [self.popoverTimer invalidate];
    self.popoverTimer = nil;
    if (!doc_ || popoverFileColumn_ == SIZE_MAX || !self.filterPopoverField) return;
    doc_->setColumnFilter(popoverFileColumn_, self.filterPopoverField.stringValue.UTF8String ?: "");
}

- (void)controlTextDidChange:(NSNotification*)note {
    if (note.object != self.filterPopoverField) return;
    [self.popoverTimer invalidate];
    __weak XsvGridController* weakSelf = self;
    // Repeating timer that invalidates itself in the handler — the resilient idiom from
    // nppmac-c3e.19 (a one-shot can be silently lost around plugin-initiated tab churn).
    self.popoverTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer* timer) {
        [timer invalidate];
        [weakSelf applyPopoverFilter];
    }];
}

- (void)controlTextDidEndEditing:(NSNotification*)note {
    if (note.object != self.filterPopoverField) return;
    [self applyPopoverFilter];
    const NSInteger movement = [note.userInfo[@"NSTextMovement"] integerValue];
    if (movement == NSTextMovementReturn) [self closeFilterPopover];
}

@end

// ---- C++ wrapper --------------------------------------------------------------------------------

void GridMac::create(TableHost* host) {
    controller_ = [[XsvGridController alloc] init];
    [controller_ build:host];
}

NSView* GridMac::view() const { return controller_.scrollView; }

void GridMac::setDocument(Document* document) { [controller_ setDocument:document]; }

void GridMac::refresh(bool structure) { [controller_ refreshStructure:structure]; }

void GridMac::optionsChanged() { [controller_ applyOptions]; }

void GridMac::fitColumns() {
    Document* doc = controller_ ? controller_->doc_ : nullptr;
    if (doc) doc->fitAllColumns();
}

void GridMac::focusGrid() {
    NSTableView* table = controller_.tableView;
    [table.window makeFirstResponder:table];
}

std::vector<size_t> GridMac::selectedSourceRows() const { return [controller_ selectedSourceRows]; }

void GridMac::copySelection(xsv::ExportFormat format, bool header) {
    [controller_ copyFormat:format withHeader:header];
}
