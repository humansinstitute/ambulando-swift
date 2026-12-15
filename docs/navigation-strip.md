# Workspace navigation strip

Mac source build 113 and iPhone source build 114 add a leftmost Home globe inside
one horizontally scrolling section strip. Home opens Deck for all accessible scopes
and channels in the current workspace, clears the section lock and closes a focused
conversation through existing navigation. The globe is selected only at workspace
Deck root. Existing sections keep their order, icons and routing.

Phones show approximately four and a half controls. Wide windows retain comfortable
control widths rather than stretching the row. Mac sidebar and refresh controls
scroll with the section controls. The existing Mac placement above the content and
phone bottom safe area/keyboard behavior remain.

The scroll position starts at the left on appearance and changes of visible route,
workspace, context or focused conversation. Ordinary live data updates and explicit
data refresh do not reset it. The Mac uses an AppKit scroll view and stack with native buttons, explicit sizing
and an accessible control group. The local regression verifies real mouse clicks,
route-only reset, preserved same-screen offset (including adding/removing optional
controls) and fixed narrow/wide control widths.

Focused checks:

- `NavigationStripUITests/testWholeStripScrollsAndNavigationResets` uses local iPhone
  fixture data to check sizing, globe selection, whole-strip swiping and route reset.
- Run the isolated `AmbulandoMacTest` with `-AmbulandoFixtureReset
  -AmbulandoMacThreadRegression -AmbulandoMacNavigationStripCheck` for real local
  mouse clicks, workspace Home semantics, view locks and route/data identity.

Local fixtures and builds do not establish physical-device installation or live
account acceptance. Pete pulls GitHub main and builds on his MacBook separately.

Validation for this source revision: core XCTest (830 cases, five skips, zero
failures), Swift Testing (60 cases), installer regressions (92 cases) and Mac Test
build pass. The Mac native-container interaction regression passes. iPhone syntax parse passes; full iPhone build and UI execution are
blocked because Xcode offers no eligible iOS simulator destination. These are
outstanding acceptance requirements, not successful device validation.

Mac source build 117 fixes the physical button frames and icon/title drawing rows. AppKit's
symbol-dependent alignment insets previously expanded equal layout heights past the strip's clip
view; image-only buttons also centered their icon on a different row. Controls retain their existing
order, symbols, actions, scrolling, accessibility and route/offset behavior.

The fast geometry regression compiles the production strip into a standalone AppKit host:

```sh
swiftc -parse-as-library AmbulandoMac/MacNavigationStrip.swift \
  scripts/tests/mac-navigation-layout.swift -o build/mac-navigation-layout
build/mac-navigation-layout
```

It checks clipping, common icon/title rows, refresh spinner placement, selection and native actions
at narrow/wide widths in light/dark appearance. The isolated full-app navigation check above covers
real mouse routing and scroll-position preservation. iPhone/iPad strip rendering is unchanged.

Mac source build 118: the strip starts with the sidebar toggle, then Home, then the sections. It carries
no refresh control; refresh stays at Account › Refresh Data (⌘R) and on the thread and browser surfaces.

## Compact inline Mac navigation (source build 123)

The Mac section strip places a small icon to the left of its name on one line.
Its normal height is 36 points; font metrics increase the height when needed.
Buttons size to their complete label instead of stretching into equal desktop
columns. They keep at least a 36-point hit target, native accessibility labels,
selected state and existing routing. Narrow windows scroll the complete strip.
The strip has no badges; the separate notification toolbar badge is unchanged.

The standalone AppKit geometry check above covers 390- and 1200-point widths,
light/dark appearances, 13- and 22-point fonts, icon-left alignment, complete labels,
selection, accessible identifiers, busy indicators and every native action. Set
`NAVIGATION_CAPTURE_DIR` to an existing ignored directory to save rendered PNGs.
The full-app navigation check additionally exercises route resets and retained
scroll offsets. Fixture and source validation do not establish MacBook installation.

At the initial parity audit, Android `ShellChrome.kt` / `SectionButton` used stacked
icon/title controls; its correction and release are coordinated separately.
iPhone `WorkspaceShell.swift` / `SectionBar.navigationButton` remains a stacked
bottom navigation control; its phone sizing, safe area and keyboard behavior are
unchanged. Web desktop already uses inline icon/name controls; mobile web uses
icon-only controls with accessible names. Those mobile differences are explicit
parity gaps, not part of the Mac layout change.

## Apps consolidation (Mac source build 202)

Mac Apps lives in the sidebar below Routines and above Solo. The strip omits the
Toolbox button; the `toolbox` route and native direct links remain supported.
The strip regression checks the remaining visible buttons and opens the retained
route programmatically to verify Apps. Phone strip layout is unchanged.

## Following links and returning with Back

A link inside a section pushes a workspace-qualified record onto that section's
native navigation path. The sidebar scope and channel stay at the source. The
Chat stack accepts the same work destinations as Tasks and Deck. Its saved
conversation format stays compatible with older clients. A linked task or file
does not become a new launch preference.

Focused chat and Search own temporary paths while presented. Returning to the
root of Search keeps the query, filters and results. Following a message link
does not attach the referenced file to the conversation. Use the explicit
attachment controls to change thread membership. On Mac, file and document
mentions in a conversation open beside chat. A new preview stays out of Send
until explicitly attached. Reopening an existing tab preserves its editor and
attachment state. The Docs list still opens records on its own stack. An external notification with
no in-app origin uses the destination section. Explicit sidebar changes and
reselecting a section retain their existing reset semantics.

SwiftUI owns native interactive pops. Mac Command-[ and horizontal Back gestures
use the current presentation's path. A cancelled gesture does not change the
path. A delayed link or editor confirmation must still match the navigation
revision and workspace before it takes effect.

### Regression checks

Launch the Debug Mac executable with
`-AmbulandoUITestFixture -AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoMacLinkBackCheck -AmbulandoFixtureWiki`.
This uses the disposable local fixture. It exercises task table navigation,
nested records, the focused conversation, Back after a section change, retained
filtering, workspace rejection and deferred confirmation. The gesture check
feeds AppKit phases to the recognizer. Also verify a physical trackpad and
Command-[ with an editor focused.

On iPhone, run `ThreadFocusUITests.testSearchFromAnotherChannelReturnsToTheSameDeck`.
Check interactive cancellation on device by partially dragging from the left
edge, reversing and releasing. The linked screen should remain visible. Complete
the gesture and verify the same result, query and source channel. Repeat from a
scrolled thread with an unsent draft.
