# iPad layout

The iOS target supports iPhone and iPad. iPad uses a full native scene in all four orientations and supports
resizable multitasking windows. The same identity vault, local store, navigation paths and drafts serve both devices.

From iOS build 132, windows at least 760 points wide show a 280-point sidebar. The toolbar button
hides or reveals it. Narrower windows use a drawer. Both iPad layouts pin Home, Inbox, Goals,
Routines and Apps above a single scroll view. Start a swipe on Solo to scroll past Unread & Active
(when present), scopes, channels and direct messages. The workspace chooser stays at the bottom.

The content pane uses the existing horizontal section bar even with the sidebar open. Choose a
channel, then use the bar for Deck, Chat, Tasks, Artefacts or Files. Swipe the bar horizontally
to reach later items. The iPad keeps the selected section in view after a tap. Settings → Sections controls Chat, Agents and Context. A full-screen canvas
keeps its own controls. Each section's UIKit host stays mounted across width and section changes,
preserving its open screen, scroll position and composer.

Chat and thread columns have an 860-point reading limit, including the composer. Document/task content and comment
fields use the same limit; identity and connection forms use 620 points. Lists, task boards and the full-scene browser
use their available pane width. macOS keeps its own window shell and layout.

`TabletLayoutUITests` checks portrait/landscape draft retention, keyboard visibility, section/browser return and compact
navigation on labelled local sample data. Run the tablet tests on an iPad simulator and `testPhoneKeepsCompactShell`
on an iPhone simulator. The compact test uses `-AmbulandoFixtureCompactWindow` with sample mode: a visibly labelled
420-point window harness, compiled only for Debug simulators. It does not test the system's Split View gestures.
Release/device builds cannot activate that harness or sample mode.

The sidebar gesture test uses `-AmbulandoFixtureLongSidebar` to add 24 sample scopes. It swipes
from Topics to the DM directory and back, checks pinned frames, then opens a channel and switches
sections. Run with the Test configuration, arm64 and incremental Swift compilation.
