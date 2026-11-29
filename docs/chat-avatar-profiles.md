# Chat avatar profile cards

Every user or agent avatar in channel chat, Agent Direct, DMs and focused threads is an identity control. This is a permanent product requirement: chat refactors must preserve it, including outgoing and pending messages, initials and failed picture loads.

Activating an avatar opens that exact recorded sender's card, showing available cached Nostr name, picture and NIP-05 identifier. **Copy npub** copies the complete canonical npub without a label, abbreviation or `nostr:` prefix. **Open Nostr profile** opens `https://njump.me/<npub>` in the existing in-app browser. Missing name, membership or cached profile does not disable these actions when the message supplies a valid npub. An absent or invalid sender key is explicitly unavailable and must never be replaced with the viewer, an agent mention or a similarly named member.

`ChatProfileAvatar` and `ChatProfileCard` use the existing `PersonAvatar`, `PeopleDirectory`, profile store, pasteboard and browser. Name/photo precedence, public-profile opt-out, avatar loading, message menus, reactions, selection, mentions and the existing mention-link identity sheet retain their semantics. Card reads use the captured connection/workspace and run through the asynchronous local-store reader; drawing does not perform profile network work. Opening a public profile is an explicit browser action. The native cache currently retains name, picture and NIP-05; it does not retain biography fields.

A card cannot survive a change of sender, source message, workspace, connection or lock state. Clicking a channel avatar must not also open the surrounding thread. Public profiles decorate identities; they do not grant workspace membership or access.

## Regression contract

Build the isolated `AmbulandoMacTest` target, then run its executable with:

```sh
-AmbulandoFixtureReset -AmbulandoMacThreadRegression -AmbulandoMacChatProfileCheck
```

The native fixture harness exercises the real shared message controls with mouse events, both as channel roots with an independent thread-opening action and as focused AD/DM/thread rows. It checks human, agent and missing-profile/name/photo identities through avatar → exact card → exact clipboard npub → exact Nostr browser URL, preserves thread focus, reopens a different sender to detect stale identity, and checks dismissal on workspace switch and lock. Clipboard restoration only runs while the test still owns the last clipboard change. Existing core profile, chat, browser and identity tests remain required.

Source delivery and a local fixture test do not establish installation or live acceptance on Pete's MacBook. Pete pulls GitHub main and builds locally.

## iPhone and web parity

The same Swift message and pending-message avatar controls/card are included in the iPhone/iPad source. Their own/outgoing avatar position remains unchanged. Physical iPhone/iPad tap, VoiceOver, compact sheet layout, nested channel navigation, clipboard, browser return, workspace/lock transitions and live-account checks require the nightly parity job. The iPhone build number remains independently managed; a Mac build number is not an iPhone release. Web and Android have independent implementations and delivery evidence.
