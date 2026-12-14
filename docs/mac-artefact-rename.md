# Renaming an artefact on Mac

In a channel or DM, open **Artefacts** and use **Rename** in the row’s … menu or right-click menu. Save trims surrounding whitespace. Cancel, blank input and an unchanged title cause no write. Renaming requires an online connection to confirm access and the original row revision.

Documents keep their document IDs. HTML and whiteboard artefacts keep their File IDs, storage objects and version IDs. The client changes only the document title or File display name and lets the existing write service advance revision and activity counters. Historical titles and text already embedded in messages remain as written. References and pins still resolve by ID.

The editor captures the original row version. A document rename requests an edit session without takeover. A conflict must be reviewed against the current record before trying again. If confirmation fails, check the refreshed title before retrying.

## Regression checks

- Run the Swift package tests filtered to ArtefactRenameTests. They exercise signed requests with local transports and SQLite.
- Run the standalone AppKit layout check described in scripts/tests/mac-navigation-layout.swift.
- In both a channel and a DM, open a pinned document and HTML File in separate windows. Rename from both menus. Check the open titles, search, sort and pins, then reopen the workspace and follow the original references. Compare the content and version history.
- Cancel a rename, try a whitespace-only title and check a read-only account. Change the same item from another client before saving and verify that the earlier dialog cannot replace that change.
