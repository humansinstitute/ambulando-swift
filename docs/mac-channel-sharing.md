# Mac channel sharing and directory search

A search reads eligible identities supplied by its owning action. Selecting an identity changes the draft. The separate confirmation or save action requests a change from NStack. Assignment, agent setup, trust, membership and scope administration have different effects. Keep their writes separate.

## Entry points and checks

| Surface and code | Eligible identities and starting choice | Checks |
| --- | --- | --- |
| New channel in ManagementViews | Workspace members except the creator, groups from the authorized directory or scope principals. No additional grants. Each selected row starts at View. | ManagementTests, MacSharingCheck, MacChannelNameCheck |
| Header and sidebar Manage channel, Workspace Management → Scopes & Channels | Existing bundles by principal type and UUID. A new grant excludes existing principals. Custom, unknown, ambiguous and manager grants stay intact. | WorkspaceAdministrationTests, GroupDirectoryTests, manual readback |
| New DM | DirectMessagePlanner candidates including Note to self. No default recipient. | MacDMCheck, ManagementTests |
| Groups browser, membership and nesting | Saved directory, current members marked, self and cycles blocked. New external membership requires an exact valid public key and explicit enrolment. | GroupDirectoryTests, MacWorkspaceAdministrationCheck with FixtureGroups |
| Workspace members, invitations and delegations | Saved member filter, exact public key for a new identity, existing members for a delegate. No default delegate. | WorkspaceAdministrationTests, manual search |
| Scope roles | Only principals from the scope response, initially no new principal. Context editor is the default role. Scope administration alone gives no channel content rights. | WorkspaceAdministrationTests |
| New task, task detail, from message, row and bulk actions | Existing task member or task name directory. Existing assignment retained, new tasks start unassigned. Default agent uses available agents on this device. | TaskAssigneeControl and task fixture checks, manual row and bulk checks |
| Mentions | Existing MentionLookup query with recent suggestions and permitted records. Type and identity survive label collisions. | MentionLookupTests |
| Chief of Staff, Goals, agent setup | Chief of Staff uses workspace agents. Goals uses eligible agents and saved toggles. Setup uses verified offers and existing eligibility flags. | Manual search and selection |
| Agents roster, local agent groups and trusted authors | Existing roster filters, authorized group list, saved trusted identities excluding the viewer and agent. | Manual filter and toggle checks |

Onboarding model templates, app launchers, file membership and channel destinations are separate from identity search. An invite by unknown public key must never expand into a public directory lookup. Directory refresh uses the existing paged list reader. Search terms stay local. The member and group administration actions require a connection. Dismissal cancels an unsaved sharing draft.

## Shared cases

1. Put Alex (person), Alex (agent), Alexandra, Dr Alex and TrustedAgents after 500 other entries. Search by mixed case, exact handle and ID. Verify exact, prefix and substring ordering. Select the second Alex by keyboard, add the group with the pointer, remove it and check that Alex remains. Repeat after a directory failure. Typing alone must never create a grant.
2. Create with no extra grants and reopen. Check the creator, then draft TrustedAgents at Contribute. Cancel and reopen. Save and check both accounts. Repeat with a direct View and two overlapping groups, including a nested group. Removing the direct bundle must leave the independent group paths visible.
3. Try a custom bundle, a manager, a restricted viewer and a protected channel. Do not offer destructive changes to ambiguous grants. Make an external edit between review and confirmation. Require review of changed inputs. Verify malformed, denied and lost responses never count as confirmed removal.
4. Add Brick to a group, inspect the listed paths, cancel and repeat. On removal inspect independent paths before confirming. Check successful readback and compare explicit NStack permission decisions for Brick. Repeat with a cycle and a hidden channel.
5. Check a small window, enlarged text, VoiceOver, keyboard navigation, reconnect and workspace switching. Confirm assignment never changes channel grants.

## Authority and limitations

The typed channel creation route handles creator rights and initial grant bundles in one transaction. A lost response still leaves the outcome uncertain. Inspect the list before creating again. The Mac client blocks blind retries for ambiguous creation failures. It cannot recover a missing channel ID by matching a name.

The channel grants route returns bundles. Person normalizes to actor. Distinct actor and group UUID namespaces matter. The saved editor changes one direct bundle per save. It rereads grants and recipients before issuing a command and checks the returned state afterward. Group membership inspection follows returned child edges and explicit member IDs. The member access route requires workspace management. Display only explicit allowed permissions on channels also present in the viewer’s navigation and authorized grant reads.

Source review found no conditional grant replacement, server guarantee against last-manager loss, group deletion operation in the typed management client, or authoritative hypothetical permission evaluation. Reads and writes are separate operations. The client cannot eliminate races between them. Possible paths are not effective permission totals. Never derive a role by taking the largest label. An unavailable inspection is incomplete. Avoid a manager reduction or a custom conversion even if a different access path appears to exist.

Mac fixture entry points use the Test configuration with `-AmbulandoMacThreadRegression -AmbulandoFixtureReset` and one of the following sets of flags.

- `-AmbulandoMacSharingCheck -AmbulandoFixtureAdmin`
- `-AmbulandoMacDMCheck -AmbulandoFixtureDMs`
- `-AmbulandoMacChannelNameCheck -AmbulandoFixtureAdmin`
- `-AmbulandoMacChannelNameCheck -AmbulandoFixtureAdmin -AmbulandoMacDirectCreation` opens the creation form directly for focus checks.
- `-AmbulandoMacWorkspaceAdministrationCheck -AmbulandoFixtureGroups -AmbulandoFixtureAdmin`

These exercise local sample data only. Run selected management suites with Swift Package Manager in AmbulandoCore. Keep live verification and build evidence on the Features task.

Existing channel descriptions are read-only in Manage channel. A new plaintext description update cannot safely distinguish E1-protected workspaces using the verified Mac contract. Creation and agent instructions retain their existing write paths.
