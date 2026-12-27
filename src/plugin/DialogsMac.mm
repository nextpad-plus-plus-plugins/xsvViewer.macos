// macOS port of the upstream dialogs (xsvViewer 1.0.1, GPL-3.0):
//   - the column manager (Columns.cpp)          -> modal NSPanel with a checkbox table
//   - the small number prompt (Columns.cpp)     -> modal NSPanel
//   - the options dialog (OptionsDialog.cpp)    -> non-modal window, controls generated
//     from the same field list, every change applying at once (live preview). The
//     Windows font picker became a font-family combo + size field; colours use
//     NSColorWell. Cancel restores the options snapshot taken when the window opened.
#import <Cocoa/Cocoa.h>

#include <algorithm>
#include <functional>
#include <string>
#include <vector>

#include "Document.h"
#include "Options.h"
#include "Plugin.h"
#include "Text.h"

using namespace xsv;

NSColor* xsvNSColor(xsv::Color c);  // GridMac.mm

static xsv::Color xsvColorFromNS(NSColor* color) {
    NSColor* srgb = [color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
    const int r = (int)lround(srgb.redComponent * 255.0);
    const int g = (int)lround(srgb.greenComponent * 255.0);
    const int b = (int)lround(srgb.blueComponent * 255.0);
    return xsv::rgb(r, g, b);
}

// ---- Number prompt -------------------------------------------------------------------------------

@interface XsvPromptDelegate : NSObject
@property(nonatomic, strong) NSPanel* panel;
@property(nonatomic) BOOL accepted;
@end

@implementation XsvPromptDelegate
- (void)onOK:(id)sender {
    self.accepted = YES;
    [NSApp stopModal];
}
- (void)onCancel:(id)sender {
    self.accepted = NO;
    [NSApp stopModal];
}
@end

namespace plugin {

bool promptNumber(const char* label, int& value) {
    XsvPromptDelegate* delegate = [[XsvPromptDelegate alloc] init];
    NSPanel* panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 300, 110)
                                                styleMask:NSWindowStyleMaskTitled
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    panel.title = @"xsvViewer++";
    delegate.panel = panel;
    NSView* content = panel.contentView;

    NSTextField* caption = [NSTextField labelWithString:@(label)];
    caption.frame = NSMakeRect(16, 76, 268, 17);
    [content addSubview:caption];

    NSTextField* field = [[NSTextField alloc] initWithFrame:NSMakeRect(16, 48, 100, 22)];
    field.integerValue = value;
    [content addSubview:field];

    NSButton* ok = [NSButton buttonWithTitle:@"OK" target:delegate action:@selector(onOK:)];
    ok.keyEquivalent = @"\r";
    ok.frame = NSMakeRect(214, 10, 70, 28);
    [content addSubview:ok];
    NSButton* cancel = [NSButton buttonWithTitle:@"Cancel" target:delegate action:@selector(onCancel:)];
    cancel.keyEquivalent = @"\033";
    cancel.frame = NSMakeRect(138, 10, 76, 28);
    [content addSubview:cancel];

    [panel center];
    [panel makeFirstResponder:field];
    [NSApp runModalForWindow:panel];
    [panel orderOut:nil];
    if (delegate.accepted) value = (int)field.integerValue;
    return delegate.accepted;
}

}  // namespace plugin

// ---- Columns dialog ------------------------------------------------------------------------------

@interface XsvColumnsController
    : NSObject <NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSSearchFieldDelegate> {
  @public
    Document* doc_;
    std::vector<int> rows_;  // file columns currently listed (in layout order, search applied)
}
@property(nonatomic, strong) NSPanel* panel;
@property(nonatomic, strong) NSTableView* table;
@property(nonatomic, strong) NSSearchField* search;
@end

@implementation XsvColumnsController

- (void)fillListSelecting:(int)selectFileColumn {
    rows_.clear();
    const std::string needle = foldCase(self.search.stringValue.UTF8String ?: "");
    const auto& names = doc_->table().columnNames();
    for (const int column : doc_->layout().order) {
        const std::string& name = names[(size_t)column];
        if (!needle.empty() && foldCase(name).find(needle) == std::string::npos) continue;
        rows_.push_back(column);
    }
    [self.table reloadData];
    if (selectFileColumn >= 0) {
        const auto found = std::find(rows_.begin(), rows_.end(), selectFileColumn);
        if (found != rows_.end()) {
            const NSUInteger row = (NSUInteger)(found - rows_.begin());
            [self.table selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
            [self.table scrollRowToVisible:(NSInteger)row];
        }
    }
}

- (NSInteger)numberOfRowsInTableView:(NSTableView*)tableView {
    return (NSInteger)rows_.size();
}

- (NSView*)tableView:(NSTableView*)tableView viewForTableColumn:(NSTableColumn*)column row:(NSInteger)row {
    const size_t fileColumn = (size_t)rows_[(size_t)row];
    if ([column.identifier isEqualToString:@"shown"]) {
        NSButton* check = [tableView makeViewWithIdentifier:@"check" owner:self];
        if (!check) {
            check = [NSButton checkboxWithTitle:@"" target:self action:@selector(onToggle:)];
            check.identifier = @"check";
        }
        check.state = doc_->layout().columns[fileColumn].hidden ? NSControlStateValueOff : NSControlStateValueOn;
        check.tag = (NSInteger)fileColumn;
        return check;
    }
    NSTableCellView* cell = [tableView makeViewWithIdentifier:@"name" owner:self];
    if (!cell) {
        cell = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, 200, 18)];
        cell.identifier = @"name";
        NSTextField* tf = [NSTextField labelWithString:@""];
        tf.frame = cell.bounds;
        tf.autoresizingMask = NSViewWidthSizable;
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        cell.textField = tf;
        [cell addSubview:tf];
    }
    const std::string& name = doc_->table().columnNames()[fileColumn];
    cell.textField.stringValue = [[NSString alloc] initWithBytes:name.data()
                                                          length:std::min<size_t>(name.size(), 512)
                                                        encoding:NSUTF8StringEncoding] ?: @"";
    return cell;
}

- (void)onToggle:(NSButton*)sender {
    const size_t fileColumn = (size_t)sender.tag;
    doc_->setHidden(fileColumn, sender.state == NSControlStateValueOff);
}

- (int)selectedFileColumn {
    const NSInteger row = self.table.selectedRow;
    return row >= 0 && (size_t)row < rows_.size() ? rows_[(size_t)row] : -1;
}

- (void)moveSelected:(int)direction {
    if ((self.search.stringValue ?: @"").length) return;  // positions mean nothing in a filtered list
    const int column = [self selectedFileColumn];
    if (column < 0) return;
    const auto& order = doc_->layout().order;
    const size_t index = (size_t)(std::find(order.begin(), order.end(), column) - order.begin());
    const long long target = (long long)index + direction;
    if (target < 0 || target >= (long long)order.size()) return;
    doc_->moveInOrder(index, (size_t)target);
    [self fillListSelecting:column];
}

- (void)onUp:(id)sender { [self moveSelected:-1]; }
- (void)onDown:(id)sender { [self moveSelected:1]; }
- (void)onShowAll:(id)sender {
    doc_->setAllHidden(false);
    [self fillListSelecting:-1];
}
- (void)onHideAll:(id)sender {
    doc_->setAllHidden(true);
    [self fillListSelecting:-1];
}
- (void)onDouble:(id)sender {
    const int column = [self selectedFileColumn];
    if (column >= 0) {
        doc_->requestRevealColumn((size_t)column);
        [NSApp stopModal];
    }
}
- (void)onClose:(id)sender { [NSApp stopModal]; }
- (void)controlTextDidChange:(NSNotification*)note {
    if (note.object == self.search) [self fillListSelecting:-1];
}
@end

namespace plugin {

void showColumnsDialog(Document& document) {
    XsvColumnsController* c = [[XsvColumnsController alloc] init];
    c->doc_ = &document;

    NSPanel* panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 340, 420)
                                                styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskResizable)
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    panel.title = @"Columns";
    c.panel = panel;
    NSView* content = panel.contentView;

    NSSearchField* search = [[NSSearchField alloc] initWithFrame:NSMakeRect(12, 384, 316, 24)];
    search.placeholderString = @"Search columns";
    search.delegate = c;
    search.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [content addSubview:search];
    c.search = search;

    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(12, 78, 316, 298)];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.borderType = NSBezelBorder;
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    NSTableView* table = [[NSTableView alloc] initWithFrame:scroll.bounds];
    NSTableColumn* shown = [[NSTableColumn alloc] initWithIdentifier:@"shown"];
    shown.title = @"";
    shown.width = 24;
    [table addTableColumn:shown];
    NSTableColumn* name = [[NSTableColumn alloc] initWithIdentifier:@"name"];
    name.title = @"Column";
    name.width = 260;
    [table addTableColumn:name];
    table.headerView = nil;
    table.dataSource = c;
    table.delegate = c;
    table.target = c;
    table.doubleAction = @selector(onDouble:);
    table.allowsMultipleSelection = NO;
    scroll.documentView = table;
    [content addSubview:scroll];
    c.table = table;

    const struct {
        NSString* title;
        SEL action;
        CGFloat x, width;
    } buttons[] = {
        {@"Show all", @selector(onShowAll:), 12, 76},
        {@"Hide all", @selector(onHideAll:), 92, 76},
        {@"Up", @selector(onUp:), 196, 42},
        {@"Down", @selector(onDown:), 242, 56},
    };
    for (const auto& b : buttons) {
        NSButton* button = [NSButton buttonWithTitle:b.title target:c action:b.action];
        button.frame = NSMakeRect(b.x, 44, b.width, 26);
        button.autoresizingMask = NSViewMaxYMargin;
        button.controlSize = NSControlSizeSmall;
        [content addSubview:button];
    }
    NSButton* close = [NSButton buttonWithTitle:@"Close" target:c action:@selector(onClose:)];
    close.keyEquivalent = @"\r";
    close.frame = NSMakeRect(252, 10, 76, 28);
    close.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
    [content addSubview:close];

    [c fillListSelecting:-1];
    [panel center];
    [NSApp runModalForWindow:panel];
    [panel orderOut:nil];
}

}  // namespace plugin

// ---- Options window ------------------------------------------------------------------------------

namespace {

enum class Kind { Check, Number, Text, Choice, Color, ColorPair, Font };

struct OptField {
    int page = 0;
    NSString* label = @"";
    Kind kind = Kind::Check;
    std::function<int()> get;
    std::function<void(int)> set;
    std::string* text = nullptr;
    Color* color = nullptr;
    Color* secondColor = nullptr;
    NSArray<NSString*>* choices = nil;
    // Controls (filled when the window is built)
    NSControl* control = nil;
    NSControl* secondControl = nil;
};

OptField flag(int page, NSString* label, bool& value) {
    OptField f;
    f.page = page;
    f.label = label;
    f.kind = Kind::Check;
    f.get = [&value] { return value ? 1 : 0; };
    f.set = [&value](int v) { value = v != 0; };
    return f;
}

OptField number(int page, NSString* label, int& value, int low, int high) {
    OptField f;
    f.page = page;
    f.label = label;
    f.kind = Kind::Number;
    f.get = [&value] { return value; };
    f.set = [&value, low, high](int v) { value = std::clamp(v, low, high); };
    return f;
}

OptField text(int page, NSString* label, std::string& value) {
    OptField f;
    f.page = page;
    f.label = label;
    f.kind = Kind::Text;
    f.text = &value;
    return f;
}

template <typename E>
OptField choice(int page, NSString* label, E& value, NSArray<NSString*>* choices) {
    OptField f;
    f.page = page;
    f.label = label;
    f.kind = Kind::Choice;
    f.choices = choices;
    f.get = [&value] { return (int)value; };
    f.set = [&value](int v) { value = (E)v; };
    return f;
}

OptField color(int page, NSString* label, Color& value) {
    OptField f;
    f.page = page;
    f.label = label;
    f.kind = Kind::Color;
    f.color = &value;
    return f;
}

OptField colorPair(NSString* label, Color& light, Color& dark) {
    OptField f;
    f.page = 4;
    f.label = label;
    f.kind = Kind::ColorPair;
    f.color = &light;
    f.secondColor = &dark;
    return f;
}

std::vector<OptField> buildFields(Options& o) {
    enum { Opening, Parsing, Table, Values, Colours };
    NSArray<NSString*>* detect = @[ @"Detect", @"Yes", @"No" ];
    std::vector<OptField> f;

    f.push_back(flag(Opening, @"Open these files as a table automatically", o.autoOpen));
    f.push_back(text(Opening, @"File extensions (separated by ;)", o.extensions));
    f.push_back(flag(Opening, @"Update the table when the text changes", o.autoRefresh));
    f.push_back(flag(Opening, @"Remember columns and parsing for each file", o.rememberLayout));
    f.push_back(flag(Opening, @"Panel selects the cell at the text caret", o.followCaret));

    {
        OptField delimiter;
        delimiter.page = Parsing;
        delimiter.label = @"Delimiter";
        delimiter.kind = Kind::Choice;
        delimiter.choices = @[ @"Detect", @"Tab", @"Comma", @"Semicolon", @"Pipe", @"Space" ];
        static const char* const values[] = {"", "\t", ",", ";", "|", " "};
        delimiter.get = [&o] {
            for (int i = 0; i < 6; ++i) {
                if (o.parse.delimiter == values[i]) return i;
            }
            return 0;
        };
        delimiter.set = [&o](int i) { o.parse.delimiter = values[i]; };
        f.push_back(std::move(delimiter));

        OptField quote;
        quote.page = Parsing;
        quote.label = @"Quote character";
        quote.kind = Kind::Choice;
        quote.choices = @[ @"Double quote", @"Single quote", @"None" ];
        quote.get = [&o] { return o.parse.quote == '"' ? 0 : (o.parse.quote == '\'' ? 1 : 2); };
        quote.set = [&o](int i) { o.parse.quote = i == 0 ? '"' : (i == 1 ? '\'' : '\0'); };
        f.push_back(std::move(quote));

        OptField escape;
        escape.page = Parsing;
        escape.label = @"Escape character";
        escape.kind = Kind::Choice;
        escape.choices = @[ @"None", @"Backslash" ];
        escape.get = [&o] { return o.parse.escape ? 1 : 0; };
        escape.set = [&o](int i) { o.parse.escape = i ? '\\' : '\0'; };
        f.push_back(std::move(escape));
    }
    f.push_back(flag(Parsing, @"Doubled quotes stand for one quote", o.parse.doubleQuote));
    f.push_back(choice(Parsing, @"First row is a header", o.parse.header, detect));
    f.push_back(choice(Parsing, @"Header one field short (R row names)", o.parse.rowNames, detect));
    f.push_back(choice(Parsing, @"Decimal comma", o.parse.decimalComma, detect));
    f.push_back(flag(Parsing, @"Detect # comment lines", o.parse.commentAuto));
    f.push_back(text(Parsing, @"Comment prefix (when not detected)", o.parse.comment));
    {
        OptField skip;
        skip.page = Parsing;
        skip.label = @"Lines to skip at the start";
        skip.kind = Kind::Number;
        skip.get = [&o] { return (int)o.parse.skipLines; };
        skip.set = [&o](int v) { o.parse.skipLines = (size_t)std::max(v, 0); };
        f.push_back(std::move(skip));
    }
    f.push_back(flag(Parsing, @"Trim spaces around cells", o.parse.trimCells));
    f.push_back(flag(Parsing, @"Skip blank lines", o.parse.skipBlankLines));
    f.push_back(text(Parsing, @"Missing values (separated by ;)", o.missingTokens));

    {
        OptField font;
        font.page = Table;
        font.label = @"Font";
        font.kind = Kind::Font;
        f.push_back(std::move(font));
    }
    f.push_back(flag(Table, @"Bold column headers", o.headerBold));
    f.push_back(number(Table, @"Lines per row (wraps long text)", o.linesPerRow, 1, 20));
    f.push_back(number(Table, @"Row padding", o.rowPadding, 0, 40));
    f.push_back(number(Table, @"Cell padding", o.cellPadding, 0, 40));
    f.push_back(number(Table, @"Smallest column width", o.minColumnWidth, 10, 400));
    f.push_back(number(Table, @"Largest automatic column width", o.maxAutoColumnWidth, 40, 4000));
    f.push_back(number(Table, @"Rows measured for column widths", o.autoFitRows, 1, 1000000));
    f.push_back(flag(Table, @"Toolbar", o.showToolbar));
    f.push_back(flag(Table, @"Status bar", o.showStatusBar));
    f.push_back(flag(Table, @"Row numbers", o.showRowNumbers));
    f.push_back(flag(Table, @"Horizontal grid lines", o.showGridH));
    f.push_back(flag(Table, @"Vertical grid lines", o.showGridV));
    f.push_back(flag(Table, @"Alternating row colours", o.zebra));
    f.push_back(flag(Table, @"Show cut-off text when hovering", o.tooltips));

    f.push_back(flag(Values, @"Right-align number columns", o.rightAlignNumbers));
    {
        OptField decimals;
        decimals.page = Values;
        decimals.label = @"Decimals shown";
        decimals.kind = Kind::Choice;
        decimals.choices = @[ @"As in the file", @"0", @"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8" ];
        decimals.get = [&o] { return o.decimals + 1; };
        decimals.set = [&o](int i) { o.decimals = i - 1; };
        f.push_back(std::move(decimals));
    }
    f.push_back(flag(Values, @"Thousands separators", o.thousands));
    f.push_back(flag(Values, @"Dim missing values", o.dimMissing));
    f.push_back(choice(Values, @"Colour numbers by value", o.colorScale, @[ @"Off", @"Per column", @"Whole table" ]));
    f.push_back(color(Values, @"Colour for low values", o.scaleLow));
    f.push_back(color(Values, @"Colour for middle values", o.scaleMid));
    f.push_back(color(Values, @"Colour for high values", o.scaleHigh));
    f.push_back(flag(Values, @"Natural sort (s2 before s10)", o.naturalSort));
    f.push_back(flag(Values, @"Case-sensitive filters", o.caseSensitiveFilter));

    f.push_back(choice(4, @"Theme", o.theme, @[ @"Follow Nextpad++", @"Light", @"Dark" ]));
    const struct {
        NSString* label;
        Color Palette::*member;
    } colors[] = {{@"Background", &Palette::background},
                  {@"Text", &Palette::text},
                  {@"Header background", &Palette::headerBackground},
                  {@"Header text", &Palette::headerText},
                  {@"Grid lines", &Palette::grid},
                  {@"Alternate rows", &Palette::zebra},
                  {@"Selection", &Palette::selection},
                  {@"Selected text", &Palette::selectionText},
                  {@"Cell cursor", &Palette::cursor},
                  {@"Row number background", &Palette::gutterBackground},
                  {@"Row number text", &Palette::gutterText},
                  {@"Frozen column line", &Palette::frozenLine},
                  {@"Missing values", &Palette::missingText},
                  {@"Accent", &Palette::accent}};
    for (const auto& entry : colors) f.push_back(colorPair(entry.label, o.light.*entry.member, o.dark.*entry.member));
    return f;
}

}  // namespace

@interface XsvOptionsController : NSObject <NSWindowDelegate, NSTextFieldDelegate, NSComboBoxDelegate> {
  @public
    Options original_;
    std::vector<OptField> fields_;
    bool loading_;
}
@property(nonatomic, strong) NSWindow* window;
@property(nonatomic, strong) NSComboBox* fontFamily;
@property(nonatomic, strong) NSTextField* fontSize;
@end

static XsvOptionsController* g_optionsController = nil;

@implementation XsvOptionsController

- (void)loadControls {
    loading_ = true;
    for (OptField& f : fields_) {
        switch (f.kind) {
            case Kind::Check:
                ((NSButton*)f.control).state = f.get() ? NSControlStateValueOn : NSControlStateValueOff;
                break;
            case Kind::Number:
                ((NSTextField*)f.control).integerValue = f.get();
                break;
            case Kind::Text:
                ((NSTextField*)f.control).stringValue = @(f.text->c_str()) ?: @"";
                break;
            case Kind::Choice:
                [(NSPopUpButton*)f.control selectItemAtIndex:f.get()];
                break;
            case Kind::Font: {
                const Options& o = plugin::options();
                self.fontFamily.stringValue = o.fontFace == "System" || o.fontFace.empty()
                                                  ? @"System"
                                                  : @(o.fontFace.c_str()) ?: @"System";
                self.fontSize.integerValue = o.fontSize;
                break;
            }
            case Kind::Color:
                ((NSColorWell*)f.control).color = xsvNSColor(*f.color);
                break;
            case Kind::ColorPair:
                ((NSColorWell*)f.control).color = xsvNSColor(*f.color);
                ((NSColorWell*)f.secondControl).color = xsvNSColor(*f.secondColor);
                break;
        }
    }
    loading_ = false;
}

- (void)applyTextEdits {
    for (OptField& f : fields_) {
        if (f.kind == Kind::Number) f.set((int)((NSTextField*)f.control).integerValue);
        else if (f.kind == Kind::Text) *f.text = ((NSTextField*)f.control).stringValue.UTF8String ?: "";
    }
    [self applyFont];
}

- (void)applyFont {
    Options& o = plugin::options();
    const std::string family = self.fontFamily.stringValue.UTF8String ?: "System";
    o.fontFace = family.empty() ? "System" : family;
    o.fontSize = std::clamp((int)self.fontSize.integerValue, 6, 40);
}

- (void)onCheck:(NSButton*)sender {
    if (loading_) return;
    OptField& f = fields_[(size_t)sender.tag];
    f.set(sender.state == NSControlStateValueOn);
    plugin::optionsChanged();
}

- (void)onChoice:(NSPopUpButton*)sender {
    if (loading_) return;
    OptField& f = fields_[(size_t)sender.tag];
    f.set((int)sender.indexOfSelectedItem);
    plugin::optionsChanged();
}

- (void)onColor:(NSColorWell*)sender {
    if (loading_) return;
    OptField& f = fields_[(size_t)(sender.tag / 2)];
    Color* target = (sender.tag % 2) ? f.secondColor : f.color;
    if (target) *target = xsvColorFromNS(sender.color);
    plugin::optionsChanged();
}

- (void)controlTextDidEndEditing:(NSNotification*)note {
    if (loading_) return;
    NSControl* control = note.object;
    if (control == self.fontFamily || control == self.fontSize) {
        [self applyFont];
        plugin::optionsChanged();
        return;
    }
    const NSInteger tag = control.tag;
    if (tag < 0 || (size_t)tag >= fields_.size()) return;
    OptField& f = fields_[(size_t)tag];
    if (f.kind == Kind::Number) f.set((int)((NSTextField*)control).integerValue);
    else if (f.kind == Kind::Text) *f.text = control.stringValue.UTF8String ?: "";
    plugin::optionsChanged();
}

- (void)comboBoxSelectionDidChange:(NSNotification*)note {
    if (loading_ || note.object != self.fontFamily) return;
    // The combo text updates after this notification; apply on the next turn of the loop.
    dispatch_async(dispatch_get_main_queue(), ^{
        [self applyFont];
        plugin::optionsChanged();
    });
}

- (void)onOK:(id)sender {
    [self applyTextEdits];
    plugin::optionsChanged();
    plugin::saveOptions();
    [self.window close];
}

- (void)onCancel:(id)sender {
    plugin::options() = original_;
    plugin::optionsChanged();
    [self.window close];
}

- (void)onReset:(id)sender {
    const Theme keepTheme = plugin::options().theme;
    plugin::options() = Options{};
    plugin::options().fontFace = "System";
    plugin::options().fontSize = 11;
    plugin::options().theme = keepTheme;
    [self loadControls];
    plugin::optionsChanged();
}

- (void)windowWillClose:(NSNotification*)note {
    plugin::saveOptions();  // close box behaves like OK; after a Cancel this re-saves the restored state
    g_optionsController = nil;
}

@end

@interface XsvFlippedView : NSView
@end
@implementation XsvFlippedView
- (BOOL)isFlipped { return YES; }
@end

namespace plugin {

void showOptionsDialog() {
    if (g_optionsController) {
        [g_optionsController.window makeKeyAndOrderFront:nil];
        return;
    }
    XsvOptionsController* c = [[XsvOptionsController alloc] init];
    c->original_ = options();
    c->fields_ = buildFields(options());

    NSWindow* window = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 540, 580)
                  styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    window.title = @"xsvViewer++ Options";
    window.delegate = c;
    window.releasedWhenClosed = NO;
    c.window = window;
    NSView* content = window.contentView;

    NSTabView* tabs = [[NSTabView alloc] initWithFrame:NSMakeRect(8, 46, 524, 526)];
    tabs.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    NSArray<NSString*>* pages = @[ @"Opening", @"Parsing", @"Table", @"Values", @"Colours" ];

    NSMutableArray<NSGridView*>* grids = [NSMutableArray array];
    for (NSString* page in pages) {
        NSTabViewItem* item = [[NSTabViewItem alloc] initWithIdentifier:page];
        item.label = page;
        NSGridView* grid = [NSGridView gridViewWithViews:@[]];
        grid.translatesAutoresizingMaskIntoConstraints = NO;
        grid.rowSpacing = 7;
        grid.columnSpacing = 10;
        NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
        scroll.hasVerticalScroller = YES;
        scroll.autohidesScrollers = YES;   // no scroller strip when a page fits
        scroll.drawsBackground = NO;
        XsvFlippedView* docView = [[XsvFlippedView alloc] initWithFrame:NSZeroRect];
        docView.translatesAutoresizingMaskIntoConstraints = NO;
        [docView addSubview:grid];
        scroll.documentView = docView;
        [NSLayoutConstraint activateConstraints:@[
            [grid.topAnchor constraintEqualToAnchor:docView.topAnchor constant:12],
            [grid.leadingAnchor constraintEqualToAnchor:docView.leadingAnchor constant:12],
            // Hard page-edge limit: controls may never run past the page
            // (soft width constraints below give way instead).
            [grid.trailingAnchor constraintLessThanOrEqualToAnchor:docView.trailingAnchor constant:-12],
            [docView.widthAnchor constraintEqualToAnchor:scroll.contentView.widthAnchor],
            [docView.bottomAnchor constraintGreaterThanOrEqualToAnchor:grid.bottomAnchor constant:12],
        ]];
        item.view = scroll;
        [tabs addTabViewItem:item];
        [grids addObject:grid];
    }
    [content addSubview:tabs];

    const auto makeLabel = [](NSString* title) {
        NSTextField* label = [NSTextField labelWithString:title];
        label.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
        return label;
    };
    const auto makeColorWell = [&](NSInteger tag) {
        NSColorWell* well = [[NSColorWell alloc] initWithFrame:NSMakeRect(0, 0, 44, 22)];
        [well.widthAnchor constraintEqualToConstant:44].active = YES;
        [well.heightAnchor constraintEqualToConstant:22].active = YES;
        well.target = c;
        well.action = @selector(onColor:);
        well.tag = tag;
        return well;
    };

    NSInteger fieldIndex = 0;
    for (OptField& f : c->fields_) {
        NSGridView* grid = grids[(NSUInteger)f.page];
        switch (f.kind) {
            case Kind::Check: {
                NSButton* check = [NSButton checkboxWithTitle:f.label target:c action:@selector(onCheck:)];
                check.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
                check.tag = fieldIndex;
                f.control = check;
                [grid addRowWithViews:@[ check ]];
                break;
            }
            case Kind::Number: {
                NSTextField* field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 70, 21)];
                [field.widthAnchor constraintEqualToConstant:70].active = YES;
                field.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
                field.delegate = c;
                field.tag = fieldIndex;
                f.control = field;
                [grid addRowWithViews:@[ makeLabel(f.label), field ]];
                break;
            }
            case Kind::Text: {
                NSTextField* field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 220, 21)];
                // 220 wide when there is room, shrinking before it would
                // cross the page's trailing limit (long first-column labels).
                NSLayoutConstraint* width = [field.widthAnchor constraintEqualToConstant:220];
                width.priority = NSLayoutPriorityDefaultHigh;
                width.active = YES;
                [field.widthAnchor constraintGreaterThanOrEqualToConstant:110].active = YES;
                field.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
                field.delegate = c;
                field.tag = fieldIndex;
                f.control = field;
                [grid addRowWithViews:@[ makeLabel(f.label), field ]];
                break;
            }
            case Kind::Choice: {
                NSPopUpButton* popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 180, 24) pullsDown:NO];
                [popup addItemsWithTitles:f.choices];
                popup.controlSize = NSControlSizeSmall;
                popup.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
                popup.target = c;
                popup.action = @selector(onChoice:);
                popup.tag = fieldIndex;
                f.control = popup;
                [grid addRowWithViews:@[ makeLabel(f.label), popup ]];
                break;
            }
            case Kind::Font: {
                NSComboBox* family = [[NSComboBox alloc] initWithFrame:NSMakeRect(0, 0, 170, 23)];
                [family.widthAnchor constraintEqualToConstant:170].active = YES;
                family.controlSize = NSControlSizeSmall;
                family.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
                [family addItemWithObjectValue:@"System"];
                for (NSString* name in [[NSFontManager sharedFontManager].availableFontFamilies
                         sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)])
                    [family addItemWithObjectValue:name];
                family.delegate = c;
                c.fontFamily = family;
                NSTextField* size = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 44, 21)];
                [size.widthAnchor constraintEqualToConstant:44].active = YES;
                size.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
                size.delegate = c;
                size.tag = -1;
                c.fontSize = size;
                NSStackView* stack = [NSStackView stackViewWithViews:@[ family, size, makeLabel(@"pt") ]];
                stack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
                stack.spacing = 6;
                f.control = (NSControl*)family;
                [grid addRowWithViews:@[ makeLabel(f.label), stack ]];
                break;
            }
            case Kind::Color: {
                NSColorWell* well = makeColorWell(fieldIndex * 2);
                f.control = well;
                [grid addRowWithViews:@[ makeLabel(f.label), well ]];
                break;
            }
            case Kind::ColorPair: {
                NSColorWell* light = makeColorWell(fieldIndex * 2);
                NSColorWell* dark = makeColorWell(fieldIndex * 2 + 1);
                f.control = light;
                f.secondControl = dark;
                NSStackView* stack = [NSStackView stackViewWithViews:@[ light, dark ]];
                stack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
                stack.spacing = 8;
                [grid addRowWithViews:@[ makeLabel(f.label), stack ]];
                break;
            }
        }
        ++fieldIndex;
    }

    // Checkbox rows were added as single-view rows: left unmerged they sit
    // in column 0 and their full title width becomes the LABEL column's
    // width, pushing the control column past the page edge (seen on the
    // Opening page). Merge every such row across both columns.
    for (NSGridView* grid in grids) {
        if (grid.numberOfColumns < 2) continue;
        for (NSInteger row = 0; row < grid.numberOfRows; ++row) {
            if ([grid cellAtColumnIndex:1 rowIndex:row].contentView == nil)
                [grid mergeCellsInHorizontalRange:NSMakeRange(0, 2)
                                    verticalRange:NSMakeRange((NSUInteger)row, 1)];
        }
    }

    // Column headers for the colour pairs page
    NSGridView* colourGrid = grids[4];
    if (colourGrid.numberOfColumns >= 2) {
        // A small caption above the wells, added as a tooltip instead of a header row:
        for (OptField& f : c->fields_) {
            if (f.kind == Kind::ColorPair) {
                f.control.toolTip = @"Light theme";
                f.secondControl.toolTip = @"Dark theme";
            }
        }
    }

    const struct {
        NSString* title;
        SEL action;
        CGFloat x, width;
        BOOL isDefault;
    } buttons[] = {
        {@"Reset to defaults", @selector(onReset:), 12, 140, NO},
        {@"Cancel", @selector(onCancel:), 376, 76, NO},
        {@"OK", @selector(onOK:), 456, 70, YES},
    };
    for (const auto& b : buttons) {
        NSButton* button = [NSButton buttonWithTitle:b.title target:c action:b.action];
        button.frame = NSMakeRect(b.x, 10, b.width, 28);
        button.autoresizingMask = (b.x < 100 ? NSViewMaxXMargin : NSViewMinXMargin) | NSViewMaxYMargin;
        if (b.isDefault) button.keyEquivalent = @"\r";
        [content addSubview:button];
    }

    [c loadControls];
    [window center];
    [window makeKeyAndOrderFront:nil];
    g_optionsController = c;
}

}  // namespace plugin
