# Visual foundations

Mac build 164 (shared iPhone/iPad and Grandparent Chat source). Adopts Phase 1 "Foundations" of the UX lab
(`andymdavid/ambulando-swift`, pinned commit `db8c30a0a55ed602eab71be700c90777308f3c05`, final values including the 1.4b
Linear dark palette) on top of the current app. The Android mapping is `android/docs/visual-foundations.md`; the token
values below are identical to it. The fork was not merged: only tokens, type and control styling were taken.

## Scope

In: colour tokens, Geist / Geist Mono, spacing scale, shared button styles, neutral avatars/chips/selection, softer
borders, adoption across existing views.
Out: navigation, layout architecture, title bar, command menu, tables and record screens, document editor runtime,
backend/shared contracts, signing, brand artwork (`PassageMark`, app icon and the orange/navy brand colours are unchanged).
Document content keeps its typography: `Amb.documentTitle` and `Font.ambSystem` retain the system serif/body for the
document title and the iPhone/iPad reader (see `document-typography.md`); the document paper and its ink stay light.

## Fonts

Geist (Regular, Medium, SemiBold, Bold) and Geist Mono (Regular, Medium, Bold), SIL OFL 1.1, in
`Ambulando/Resources/Fonts/` with `GEIST_OFL.txt`. The folder is part of the synchronised `Ambulando` group, so the
fonts are copied to the app resources of every target that includes it (Mac, iPhone/iPad, Grandparent Chat). They are
registered per process by `AmbFonts` (CoreText, `.process` scope) on first use, so no per-target Info.plist font keys
are needed; a missing face falls back to the system font. `Font.amb(_:design:)` returns Geist (Geist Mono for
`.monospaced`; the old editorial serif is Geist SemiBold). Scaling: iOS uses `Font.custom(_:size:relativeTo:)` so Dynamic
Type applies; the Mac uses the View > Text Size factor (`TextScale`) on the preferred system size.

## Tokens (`Amb`, `ChatTextPalette`)

| Token | Light | Dark |
|---|---|---|
| background / card | #FFFFFF | #0F1011 / #141516 |
| canvas = sidebar | #F7F7F8 | #08090A |
| raised (menus) | #FFFFFF | #1C1C1F |
| muted (secondary button, chip) | #F0F0F2 | #191A1B |
| selectedFill (ink text) | #E9E9ED | #232326 |
| foreground (ink, headings) | #1B1C1F | #F7F8F8 |
| secondaryForeground | #45474D | #D0D6E0 |
| mutedForeground | #6B6E75 | #8A8F98 |
| faint | #72757C | #7A7F88 |
| border / borderStrong | #EBEBEE / #DCDCE1 | #23252A / #34343A |
| primary (interaction accent: tint, focus, non-text) | #6E56CF | #7C6AE6 |
| primaryButton (filled, white label) | #6E56CF | #6E5BDC |
| primaryText (accent as text) | #6E56CF | #C6BBFF |
| accent / accentForeground (soft fill) | #F0EDFC / #5A43B8 | #24203A / #C6BBFF |
| monogram / monogramForeground | #E4E4E8 / #3A3B40 | #2A2B30 / #D0D1D6 |

Semantic danger, success, warning and info colours, and the blue underlined link colour, are unchanged. Spacing:
`Amb.Space` 2/4/8/12/16/24/32. Controls: primary, secondary, ghost and icon styles in `AmbulandoTheme.swift`; hover
fill only where a pointer exists (Mac, iPad); iOS targets keep 44 pt minimum.

## Deviations from the lab (accessibility)

- Lab `faint` is 2.74:1 light / 3.30:1 dark; it is raised to the values above (same as Android) and used only on page
  and card surfaces.
- White on dark `#7C6AE6` is 4.15:1, so the filled dark button uses `#6E5BDC` (about 5:1); `#7C6AE6` stays for non-text
  roles and `#C6BBFF` is the readable accent text.
- `mutedForeground` is 4.22:1 on the light selected fill: selected/filled content uses `secondaryForeground`.
- Headings are ink, not accent. Fallback avatars and property chips are neutral, not accent. Workspace identity colours
  are preserved.

`python3 -I scripts/tests/visual-foundations-contrast.py` computes WCAG ratios for the actual text/surface pairs
(exit 1 if any is under minimum). Three informational pairs remain below 4.5 and are not used for text: the brand
orange on monogram/accent fills and `mutedForeground` on the selected fill.

## Unread signal (build 163)

Ordinary unread dots, the unread chip and unread row borders use the accent (`primary` non-text, `primaryText` for the
"Unread" label). Orange remains only for urgency/activity (agent "Working", activity state) and brand artwork; in a
multi-workspace list the dot keeps the workspace identity colour.

## Validation (Mac 164, source)

- Mac Debug build succeeds; Geist/Geist Mono faces are present in the built bundle and resolve at runtime.
- `-AmbulandoMacThreadRegression -AmbulandoMacVisualFoundationsCheck` (Debug fixture, in-memory stores) requires the
  fonts to resolve and renders the real window in light and dark across Deck, Chat, Tasks, Artefacts and Files, at
  text sizes 85%, 130% and 175%, and at a narrow window width, each as a non-blank bitmap.
- Observed at 175%: the system tab strip and segmented control do not scale (native AppKit). The Chat search/filter row
  hides the segmented picker's visible title (it wrapped midword; it remains the accessibility label) and stacks the
  filter under the search field when the row does not fit; search and All/Unread/Mine stay reachable. On Mac the
  search field is a plain text field with its own padding, border and card fill, because the native rounded bezel has
  a fixed height and clipped scaled text at 175%; search semantics are unchanged. Caret visibility was not captured
  (snapshots are unfocused). Not compared against the pre-change baseline.

## Content tables (Mac build 165)

Tasks, Files and Artefacts are Mac tables built from the same tokens (`Theme/AmbTable.swift`): hairline rows, `hoverFill` and
`selectedFill` rows, a `primaryButton` tick box, compact buttons that follow the text size, and size marks that use
`warning` for Rock rather than the brand orange. Row, hover, selected, badge and preview pairs are in
`scripts/tests/visual-foundations-contrast.py`; secondary text (not muted) is used inside selected rows. See
`docs/content-screens.md` for behaviour and limits.

## Known gaps

- iPhone/iPad and Grandparent Chat: full build and UI tests blocked, Xcode has no iOS simulator runtimes
  (`supportedRuntimes=[]`); the shared changes are source-only there and no physical device was used.
- Web parity is not addressed. Pete builds and installs the Mac app himself; no installation is claimed here.
- Remaining literal paddings outside the reworked views have not been moved to `Amb.Space`.
