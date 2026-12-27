// A table with its toolbar and status bar — macOS port of the upstream TableHost
// (xsvViewer 1.0.1, GPL-3.0). One instance lives in the docked panel; the Windows
// in-tab instances are gone (panel-mode-first port, see README.md).
#pragma once

#import <Cocoa/Cocoa.h>

#include <string>

#include "Document.h"
#include "GridMac.h"

@class XsvToolbarTarget;

class TableHost : public DocumentObserver {
public:
    TableHost();
    ~TableHost() override;

    void create();                 // builds the panel content view
    NSView* view() const { return view_; }
    GridMac& grid() { return grid_; }
    Document* document() const { return doc_; }

    void attach(Document* document);
    void documentChanged(bool structure) override;
    void optionsChanged();
    void focusFilter();

    // Called by the grid when the row selection changed (debounced stats).
    void selectionChangedFromGrid();
    // Called by the toolbar target.
    void onDelimiterPicked(long index);
    void onDelimiterTyped(const std::string& text);
    void onQuotePicked(long index);
    void onHeaderPicked(long index);
    void onFilterTyped(const std::string& text);   // debounced
    void onFilterCommitted(const std::string& text);
    void onClearFilters();
    void onFit();
    void onColumns();
    void onOptions();

private:
    void syncToolbar(bool replaceTypedText = false);
    void updateSelectionStats();
    void updateStatus();
    std::string leftStatus() const;
    std::string rightStatus() const;
    void changeParse(void (*change)(xsv::ParseOptions&, int), int value);
    void armStatsTimer();
    void armFilterTimer();

    NSView* view_ = nil;
    GridMac grid_;
    Document* doc_ = nullptr;

    NSComboBox* delimiter_ = nil;
    NSPopUpButton* quote_ = nil;
    NSPopUpButton* header_ = nil;
    NSSearchField* filter_ = nil;
    NSButton* clear_ = nil;
    NSButton* fit_ = nil;
    NSButton* columns_ = nil;
    NSButton* optionsButton_ = nil;
    NSStackView* toolbar_ = nil;
    NSTextField* statusLeft_ = nil;
    NSTextField* statusRight_ = nil;
    NSView* statusBar_ = nil;
    XsvToolbarTarget* target_ = nil;
    NSTimer* filterTimer_ = nil;
    NSTimer* statsTimer_ = nil;
    bool syncing_ = false;

    xsv::SelectionStats stats_;
    bool haveStats_ = false;
};
