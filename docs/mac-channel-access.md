# Checking channel access on Mac

Open Channel settings → Review and edit channel access. The channel settings sheet owns the width. Workspace administration can also show the same list in its narrower detail column.

Counts represent returned grants. A group counts once per grant, regardless of its members. The list does not infer inherited access from group membership. Scope roles appear separately. Display names can come from the grant, the matching administration directory or the selected workspace's local member cache. These labels have no effect on the principal passed to the editor or on management authority.

## Regression check

Use synthetic data in a local fixture. Keep live grants unchanged.

1. Include a group, two agents, a person with custom permissions and an unknown principal type. Confirm all five rows survive and the role columns align. Repeat with duplicate principal IDs.
2. Give one agent a matching actor ID and key in the directory. Give another a conflicting key. Only the matching agent should take the directory name. Expand the fallback row and check that the entire identifier can be selected.
3. Expand a custom grant containing both a known permission and an unfamiliar value. Check that the known permission has a readable explanation and both raw strings remain available. Custom grants have no Change access action.
4. Compare light and dark appearance at 780 and 520 points. At narrow widths, look for the pencil action. Check Grant access and Change access open the editor, Back returns to the list, and cancelling Revoke access leaves the grant untouched.
5. With management authority unavailable, verify that Grant access is disabled, change and revoke controls are absent, and details remain readable. Refresh and close the sheet.

Run the administration contract tests with `swift test --package-path AmbulandoCore --filter WorkspaceAdministrationTests`.
