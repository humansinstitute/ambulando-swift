# Modal forms

Small modal forms on the Mac share one layout, matching Android's `AmbFormDialog`
(`ambulando-android` `docs/modal-forms.md`). Settings screens, navigated pages, multi-step flows, pickers that act on
tap, full windows and system alerts keep their own layouts.

## The style

- **Sized to its content.** 440pt wide (520pt for multi-field forms), 24pt inside, no minimum height. A
  `NavigationStack` with toolbar items in a Mac sheet draws an empty title band, puts each label beside an edge-to-edge
  field and the actions under a divider; the shared sheet replaces that.
- **Title, then an optional one-line explanation.** Semibold title; secondary explanation text.
- **Labels above fields.** `AmbFormTextField` draws the label above a padded rounded field with an accent focus ring and
  helper or error text under it. Pickers and toggles use `AmbFormRow`; groups use `AmbFormSection`.
- **Errors stay with the form** in the destructive colour, announced to VoiceOver, with the typed value kept.
- **Two actions, bottom-right.** Cancel (secondary, Escape) then one filled primary action (Return); a destructive
  action is filled red. Return reaches the confirm action only when it is enabled, and only once.
- **Working.** The primary button shows progress, both actions lock and interactive dismissal is disabled.
- **Light and dark** come from the `Amb` tokens.

The iPhone and iPad keep their native sheet through the same component: a `NavigationStack` with an inline title, a
`Form` and Cancel/confirm in the toolbar.

## Components

`Ambulando/Theme/AmbFormSheet.swift`: `AmbFormSheet`, `AmbFormTextField`, `AmbFormRow`, `AmbFormSection`,
`AmbFormLabel` and `AmbSheetButtonStyle`. Keep accessibility identifiers by passing them to `confirmIdentifier`,
`cancelIdentifier`, `errorIdentifier` and the field's `identifier`.

Migrated in Mac build 231: Rename thread, Get it done, New channel / New direct message, New document, New artefact,
New wiki page, Move document, New board, Edit task, goal checkpoints and browser favourites.

Not migrated, by design: Nostr signing approval (a three-way decision), workspace administration editors, member
removal, scope edit/setup, danger zone and managed-app activation (navigated pages), channel settings (a settings
page), channel scope move, generic napplet and agent setup (multi-step flows), upload (launches a picker), Settings,
runtime collections and notification detail. System alerts with a text field (canvas and board naming, document link)
stay system-drawn. Candidates for a later pass: the canvas text sheet and the identity/backup flows.

## Checks

`-AmbulandoMacRichFormattingCheck` (with `-AmbulandoFixtureReset -AmbulandoMacThreadRegression`) opens Rename thread
through the real menu and checks that the sheet is content-sized, the field spans the sheet under its label with its
inset, Cancel precedes Save, Save stays disabled until the title changes, Escape closes without saving, and writes light
and dark captures (`SNAPSHOT_FILE` lines).
