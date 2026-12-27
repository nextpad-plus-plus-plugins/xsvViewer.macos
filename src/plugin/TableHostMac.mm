// macOS port of the upstream TableHost (xsvViewer 1.0.1, GPL-3.0): the docked panel's
// toolbar (delimiter / quote / header / global filter / buttons), the grid and the
// status bar, wired with Auto Layout. The Windows "Column filters" toolbar button
// (which toggled the in-grid filter row) became "Clear filters": per-column filters
// live in the header context menu on macOS.
#import "TableHostMac.h"

#include <algorithm>
#include <cinttypes>
#include <cstdio>
#include <string>

#include "Plugin.h"
#include "Text.h"

using namespace xsv;

// From GridMac.mm
NSColor* xsvNSColor(xsv::Color c);
NSFont* xsvGridFont(bool header);

namespace {

constexpr size_t kMaxStatCells = 4000000;

struct Named {
    const char* name;
    const char* delimiter;
};
constexpr Named kDelimiters[] = {{"Tab", "\t"}, {"Comma", ","}, {"Semicolon", ";"}, {"Pipe", "|"}, {"Space", " "}};

std::string delimiterName(const std::string& delimiter) {
    for (const Named& entry : kDelimiters) {
        if (delimiter == entry.delimiter) return entry.name;
    }
    return delimiter;
}

std::string grouped(size_t value) {
    const std::string digits = std::to_string(value);
    std::string out;
    for (size_t i = 0; i < digits.size(); ++i) {
        if (i && (digits.size() - i) % 3 == 0) out.push_back(',');
        out.push_back(digits[i]);
    }
    return out;
}

std::string compact(double value) {
    char buffer[48];
    std::snprintf(buffer, sizeof buffer, "%.15g", value);
    return buffer;
}

NSTextField* makeStatusLabel() {
    NSTextField* label = [NSTextField labelWithString:@""];
    label.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [label setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                    forOrientation:NSLayoutConstraintOrientationHorizontal];
    return label;
}

}  // namespace

// ---- Toolbar action trampoline -------------------------------------------------------------------

@interface XsvToolbarTarget : NSObject <NSComboBoxDelegate, NSSearchFieldDelegate> {
  @public
    TableHost* host_;
}
@end

@implementation XsvToolbarTarget
- (void)onDelimiter:(NSComboBox*)sender {
    const NSInteger index = sender.indexOfSelectedItem;
    if (index >= 0 && host_) host_->onDelimiterPicked(index);
}
- (void)onQuote:(NSPopUpButton*)sender {
    if (host_) host_->onQuotePicked(sender.indexOfSelectedItem);
}
- (void)onHeader:(NSPopUpButton*)sender {
    if (host_) host_->onHeaderPicked(sender.indexOfSelectedItem);
}
- (void)onFilter:(NSSearchField*)sender {
    if (host_) host_->onFilterTyped(sender.stringValue.UTF8String ?: "");
}
- (void)onClear:(id)sender {
    if (host_) host_->onClearFilters();
}
- (void)onFit:(id)sender {
    if (host_) host_->onFit();
}
- (void)onColumns:(id)sender {
    if (host_) host_->onColumns();
}
- (void)onOptions:(id)sender {
    if (host_) host_->onOptions();
}
- (void)controlTextDidEndEditing:(NSNotification*)note {
    if (!host_) return;
    NSControl* control = note.object;
    if ([control isKindOfClass:[NSComboBox class]])
        host_->onDelimiterTyped(control.stringValue.UTF8String ?: "");
    else if ([control isKindOfClass:[NSSearchField class]])
        host_->onFilterCommitted(control.stringValue.UTF8String ?: "");
}
@end

// ---- TableHost -----------------------------------------------------------------------------------

TableHost::TableHost() = default;

TableHost::~TableHost() {
    if (doc_) doc_->removeObserver(this);
    [filterTimer_ invalidate];
    [statsTimer_ invalidate];
    if (target_) target_->host_ = nullptr;
}

void TableHost::create() {
    target_ = [[XsvToolbarTarget alloc] init];
    target_->host_ = this;

    NSView* root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 640, 360)];

    // Toolbar row
    delimiter_ = [[NSComboBox alloc] initWithFrame:NSMakeRect(0, 0, 130, 24)];
    delimiter_.usesDataSource = NO;
    [delimiter_ addItemWithObjectValue:@"Auto"];
    for (const Named& entry : kDelimiters) [delimiter_ addItemWithObjectValue:@(entry.name)];
    delimiter_.editable = YES;
    delimiter_.target = target_;
    delimiter_.action = @selector(onDelimiter:);
    delimiter_.delegate = target_;
    delimiter_.toolTip = @"Delimiter — pick one or type any text";

    quote_ = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 100, 24) pullsDown:NO];
    for (NSString* item in @[ @"Quote: \"", @"Quote: '", @"Quote: none" ]) [quote_ addItemWithTitle:item];
    quote_.target = target_;
    quote_.action = @selector(onQuote:);

    header_ = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 110, 24) pullsDown:NO];
    for (NSString* item in @[ @"Header: auto", @"Header: yes", @"Header: no" ]) [header_ addItemWithTitle:item];
    header_.target = target_;
    header_.action = @selector(onHeader:);

    filter_ = [[NSSearchField alloc] initWithFrame:NSMakeRect(0, 0, 160, 24)];
    filter_.placeholderString = @"Filter rows  e.g.  abc   >0.5   /regex/";
    filter_.target = target_;
    filter_.action = @selector(onFilter:);
    filter_.delegate = target_;
    filter_.sendsSearchStringImmediately = YES;
    filter_.sendsWholeSearchString = NO;

    clear_ = [NSButton buttonWithTitle:@"Clear filters" target:target_ action:@selector(onClear:)];
    fit_ = [NSButton buttonWithTitle:@"Fit" target:target_ action:@selector(onFit:)];
    columns_ = [NSButton buttonWithTitle:@"Columns" target:target_ action:@selector(onColumns:)];
    optionsButton_ = [NSButton buttonWithTitle:@"Options" target:target_ action:@selector(onOptions:)];
    for (NSButton* button in @[ clear_, fit_, columns_, optionsButton_ ]) {
        button.bezelStyle = NSBezelStyleRounded;
        button.controlSize = NSControlSizeSmall;
        button.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    }
    for (NSControl* control in @[ (NSControl*)delimiter_, quote_, header_, filter_ ]) {
        control.controlSize = NSControlSizeSmall;
        control.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    }

    // Two rows so a narrow side-docked panel keeps every control reachable:
    // row 1 = the parse controls, row 2 = filter (grows) + action buttons.
    NSStackView* row1 = [NSStackView stackViewWithViews:@[ delimiter_, quote_, header_ ]];
    NSStackView* row2 = [NSStackView stackViewWithViews:@[
        filter_, clear_, fit_, columns_, optionsButton_
    ]];
    for (NSStackView* row in @[ row1, row2 ]) {
        row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        row.spacing = 6;
        row.translatesAutoresizingMaskIntoConstraints = NO;
        [row setClippingResistancePriority:NSLayoutPriorityDefaultLow
                            forOrientation:NSLayoutConstraintOrientationHorizontal];
        row.detachesHiddenViews = YES;
    }
    toolbar_ = [NSStackView stackViewWithViews:@[ row1, row2 ]];
    toolbar_.orientation = NSUserInterfaceLayoutOrientationVertical;
    toolbar_.alignment = NSLayoutAttributeLeading;
    toolbar_.spacing = 4;
    toolbar_.edgeInsets = NSEdgeInsetsMake(4, 6, 4, 6);
    toolbar_.translatesAutoresizingMaskIntoConstraints = NO;
    [toolbar_ setHuggingPriority:NSLayoutPriorityDefaultHigh
                  forOrientation:NSLayoutConstraintOrientationVertical];
    [filter_ setContentHuggingPriority:NSLayoutPriorityDefaultLow
                        forOrientation:NSLayoutConstraintOrientationHorizontal];
    [filter_.widthAnchor constraintGreaterThanOrEqualToConstant:90].active = YES;
    [delimiter_.widthAnchor constraintEqualToConstant:130].active = YES;
    // The filter row fills the toolbar width (so the search field stretches);
    // the parse row just stays leading-aligned.
    [NSLayoutConstraint activateConstraints:@[
        [row2.trailingAnchor constraintEqualToAnchor:toolbar_.trailingAnchor constant:-6],
    ]];

    grid_.create(this);
    NSView* gridView = grid_.view();
    gridView.translatesAutoresizingMaskIntoConstraints = NO;

    statusLeft_ = makeStatusLabel();
    statusRight_ = makeStatusLabel();
    statusRight_.alignment = NSTextAlignmentRight;
    [statusRight_ setContentCompressionResistancePriority:NSLayoutPriorityDefaultHigh
                                           forOrientation:NSLayoutConstraintOrientationHorizontal];
    statusBar_ = [[NSView alloc] initWithFrame:NSZeroRect];
    statusBar_.translatesAutoresizingMaskIntoConstraints = NO;
    [statusBar_ addSubview:statusLeft_];
    [statusBar_ addSubview:statusRight_];

    [root addSubview:toolbar_];
    [root addSubview:gridView];
    [root addSubview:statusBar_];

    NSDictionary* views = @{@"toolbar" : toolbar_, @"grid" : gridView, @"status" : statusBar_};
    [NSLayoutConstraint activateConstraints:@[
        [toolbar_.topAnchor constraintEqualToAnchor:root.topAnchor],
        [toolbar_.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [toolbar_.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [gridView.topAnchor constraintEqualToAnchor:toolbar_.bottomAnchor],
        [gridView.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [gridView.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [statusBar_.topAnchor constraintEqualToAnchor:gridView.bottomAnchor],
        [statusBar_.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [statusBar_.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [statusBar_.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
        [statusBar_.heightAnchor constraintEqualToConstant:20],
        [statusLeft_.leadingAnchor constraintEqualToAnchor:statusBar_.leadingAnchor constant:8],
        [statusLeft_.centerYAnchor constraintEqualToAnchor:statusBar_.centerYAnchor],
        [statusRight_.trailingAnchor constraintEqualToAnchor:statusBar_.trailingAnchor constant:-8],
        [statusRight_.centerYAnchor constraintEqualToAnchor:statusBar_.centerYAnchor],
        [statusLeft_.trailingAnchor constraintLessThanOrEqualToAnchor:statusRight_.leadingAnchor constant:-12],
    ]];
    (void)views;

    view_ = root;
    optionsChanged();
}

void TableHost::attach(Document* document) {
    if (doc_ == document) return;
    if (doc_) {
        if (filterTimer_) {
            [filterTimer_ invalidate];
            filterTimer_ = nil;
            onFilterCommitted(filter_.stringValue.UTF8String ?: "");  // typed text belongs to the old table
        }
        doc_->removeObserver(this);
    }
    doc_ = document;
    if (doc_) doc_->addObserver(this);
    haveStats_ = false;
    grid_.setDocument(doc_);
    syncing_ = true;
    if (!doc_) filter_.stringValue = @"";
    syncing_ = false;
    syncToolbar(true);
    updateStatus();
}

void TableHost::documentChanged(bool structure) {
    grid_.refresh(structure);
    if (structure) syncToolbar();
    armStatsTimer();
    updateStatus();
}

void TableHost::selectionChangedFromGrid() { armStatsTimer(); }

void TableHost::armStatsTimer() {
    [statsTimer_ invalidate];
    TableHost* self_ = this;
    // Repeating timer invalidated in the handler (c3e.19-resilient idiom).
    statsTimer_ = [NSTimer scheduledTimerWithTimeInterval:0.12 repeats:YES block:^(NSTimer* timer) {
        [timer invalidate];
        self_->updateSelectionStats();
    }];
}

void TableHost::updateSelectionStats() {
    statsTimer_ = nil;
    haveStats_ = false;
    if (doc_ && doc_->viewRows() && doc_->visibleColumns()) {
        const std::vector<size_t> rows = grid_.selectedSourceRows();
        const size_t cells = rows.size() * doc_->visibleColumns();
        if (cells > 1 && cells <= kMaxStatCells) {
            stats_ = computeSelectionStats(doc_->table(), &rows, 0, rows.size() - 1, doc_->visibleList(),
                                           doc_->missing());
            haveStats_ = true;
        }
    }
    updateStatus();
}

std::string TableHost::leftStatus() const {
    if (!doc_ || !doc_->loaded()) return {};
    const Table& table = doc_->table();
    std::string text;
    if (doc_->viewRows() == table.rowCount()) text = grouped(table.rowCount()) + " rows";
    else text = grouped(doc_->viewRows()) + " of " + grouped(table.rowCount()) + " rows";
    text += "  \xC2\xB7  " + grouped(doc_->visibleColumns());
    if (doc_->visibleColumns() != table.columnCount()) text += " of " + grouped(table.columnCount());
    text += " columns  \xC2\xB7  " + delimiterName(table.dialect().delimiter);
    if (table.dialect().decimalComma) text += "  \xC2\xB7  decimal comma";
    if (table.dialect().rowNamesHeader) text += "  \xC2\xB7  R row names";
    if (table.raggedRows()) text += "  \xC2\xB7  " + grouped(table.raggedRows()) + " uneven rows";
    if (table.unbalancedQuotes()) text += "  \xC2\xB7  " + grouped(table.unbalancedQuotes()) + " unclosed quotes";
    return text;
}

std::string TableHost::rightStatus() const {
    if (!haveStats_) return {};
    std::string text = grouped(stats_.cells) + " cells";
    if (stats_.numbers) {
        text += "  \xC2\xB7  n " + grouped(stats_.numbers) + "  \xC2\xB7  sum " + compact(stats_.sum) +
                "  \xC2\xB7  mean " + compact(stats_.mean()) + "  \xC2\xB7  min " + compact(stats_.min) +
                "  \xC2\xB7  max " + compact(stats_.max);
    }
    return text;
}

void TableHost::updateStatus() {
    const bool show = plugin::options().showStatusBar;
    statusBar_.hidden = !show;
    if (!show) return;
    statusLeft_.stringValue = @(leftStatus().c_str()) ?: @"";
    statusRight_.stringValue = @(rightStatus().c_str()) ?: @"";
}

void TableHost::syncToolbar(bool replaceTypedText) {
    if (!doc_ || !doc_->loaded()) return;
    syncing_ = true;

    NSWindow* window = filter_.window;
    const bool filterFocused =
        [window.firstResponder isKindOfClass:[NSText class]] &&
        [(NSText*)window.firstResponder delegate] == (id)filter_;
    if (replaceTypedText || !filterFocused) {
        NSString* applied = @(doc_->globalFilter().c_str()) ?: @"";
        if (![filter_.stringValue isEqualToString:applied]) filter_.stringValue = applied;
    }

    const ParseOptions& parse = doc_->parseOptions();
    const std::string detected = delimiterName(doc_->table().dialect().delimiter);
    const std::string autoLabel = "Auto (" + detected + ")";
    [delimiter_ removeItemAtIndex:0];
    [delimiter_ insertItemWithObjectValue:@(autoLabel.c_str()) atIndex:0];
    const bool delimiterFocused =
        [window.firstResponder isKindOfClass:[NSText class]] &&
        [(NSText*)window.firstResponder delegate] == (id)delimiter_;
    if (replaceTypedText || !delimiterFocused) {
        delimiter_.stringValue =
            parse.delimiter.empty() ? @(autoLabel.c_str()) : @(delimiterName(parse.delimiter).c_str());
    }
    [quote_ selectItemAtIndex:parse.quote == '"' ? 0 : (parse.quote == '\'' ? 1 : 2)];
    [header_ selectItemAtIndex:static_cast<NSInteger>(parse.header)];
    syncing_ = false;
}

void TableHost::changeParse(void (*change)(ParseOptions&, int), int value) {
    if (!doc_) return;
    ParseOptions parse = doc_->parseOptions();
    change(parse, value);
    doc_->setParseOptions(parse);
}

void TableHost::onDelimiterPicked(long index) {
    if (syncing_) return;
    changeParse([](ParseOptions& p, int i) { p.delimiter = i == 0 ? "" : kDelimiters[i - 1].delimiter; },
                static_cast<int>(index));
    grid_.focusGrid();
}

void TableHost::onDelimiterTyped(const std::string& text) {
    if (syncing_ || !doc_) return;
    std::string delimiter;
    if (text.rfind("Auto", 0) != 0) {
        delimiter = text;
        for (const Named& entry : kDelimiters) {
            if (text == entry.name) delimiter = entry.delimiter;
        }
        if (delimiter == "\\t") delimiter = "\t";
    }
    if (delimiter == doc_->parseOptions().delimiter) return;
    ParseOptions parse = doc_->parseOptions();
    parse.delimiter = delimiter;
    doc_->setParseOptions(parse);
}

void TableHost::onQuotePicked(long index) {
    if (syncing_) return;
    changeParse([](ParseOptions& p, int i) { p.quote = i == 0 ? '"' : (i == 1 ? '\'' : '\0'); },
                static_cast<int>(index));
    grid_.focusGrid();
}

void TableHost::onHeaderPicked(long index) {
    if (syncing_) return;
    changeParse([](ParseOptions& p, int i) { p.header = static_cast<Tri>(i); }, static_cast<int>(index));
    grid_.focusGrid();
}

void TableHost::armFilterTimer() {
    [filterTimer_ invalidate];
    TableHost* self_ = this;
    filterTimer_ = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer* timer) {
        [timer invalidate];
        self_->filterTimer_ = nil;
        if (self_->doc_)
            self_->doc_->setGlobalFilter(self_->filter_.stringValue.UTF8String ?: "");
    }];
}

void TableHost::onFilterTyped(const std::string&) {
    if (syncing_ || !doc_) return;
    armFilterTimer();
}

void TableHost::onFilterCommitted(const std::string& text) {
    if (syncing_ || !doc_) return;
    [filterTimer_ invalidate];
    filterTimer_ = nil;
    doc_->setGlobalFilter(text);
}

void TableHost::onClearFilters() {
    if (doc_) doc_->clearFilters();
    syncToolbar(true);
    grid_.focusGrid();
}

void TableHost::onFit() {
    grid_.fitColumns();
    grid_.focusGrid();
}

void TableHost::onColumns() {
    if (doc_) plugin::showColumnsDialog(*doc_);
}

void TableHost::onOptions() { plugin::showOptionsDialog(); }

void TableHost::optionsChanged() {
    toolbar_.hidden = !plugin::options().showToolbar;
    updateStatus();
    grid_.optionsChanged();
    syncToolbar();
}

void TableHost::focusFilter() {
    if (!plugin::options().showToolbar) {
        plugin::options().showToolbar = true;
        plugin::optionsChanged();
    }
    [filter_.window makeFirstResponder:filter_];
}
