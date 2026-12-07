# Native Home startup and Mac sidebar

Ordinary cold startup selects the last enabled workspace but opens its Home surface.
The saved channel, section tab and focused conversation do not select the initial screen.
Saved conversations remain available through deliberate resume, and composer drafts stay
in their existing local stores. Explicit notification/reference navigation and in-session
workspace/section navigation keep their existing routes and race guards. No network gate
or backend contract is added.

The Mac split view previously declared a 280-point ideal with a 240–380-point range,
but AppKit initially allocated 374 points in a 1280-point test window. The new initial
position is 228 points (about 61% of that measured width), with a 168–380-point range.
The native divider remains draggable. A local `sidebar.width.v1` preference remembers
subsequent widths across render updates, hide/reveal and process restart. There was no
previous explicit sidebar-width preference to migrate. The default is applied on first
attachment, not every view update; the native split view handles window resizing.

The shared Swift startup change also applies to iPhone source. Its phone drawer and
iPad sidebar widths are unchanged; iPhone build/device acceptance and web parity remain
pending the approved nightly workflow. Mac source delivery and local fixture results
are separate from installation and acceptance on Pete's MacBook.

The Mac Test fixture `-AmbulandoMacStartupThreadCheck` checks real process relaunch using
`-AmbulandoMacStartupThreadSeed`, then `-AmbulandoMacStartupThreadResume`, then
`-AmbulandoMacStartupThreadClosed`. Only the seed resets the isolated fixture. It checks
Home before navigation, native divider dragging, retained widths, compact controls,
saved conversation/drafts, explicit resume and a closed thread remaining closed.
