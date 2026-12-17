# Retired Reminders

Mac build 332 and iPhone build 129 remove the sidebar shortcut, message and thread actions, save request and personal task list. Existing saves are ordinary tasks in the self DM. Their identities, due dates, source links and metadata remain intact. The clients leave retained request state untouched and no longer retry those saves.

The former Tasks destination lived only in memory. A fresh launch starts on workspace Home with an empty section path. The legacy section parser maps `reminders` to Deck, which hosts Home. Ordinary Tasks navigation remains independent.

Note to self still uses the existing self conversation. Get it done, Inbox, Routines and schema update notices retain their own paths. The Swift feature had no separate notification schedule to cancel.
