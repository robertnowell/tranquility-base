# Agent names and quiet revival

Robert, 15 Dec 2026, session 01a265f6:

- Renaming loses focus after a delay. Keep the editor open until the user finishes.
- Name a cloned agent from its first new message, as for an original agent.
- Reviving an agent does not request a terminal window. Amber and Go to Agent still open it.

The grid held its row views during a rename, but each render hid their parent
and released the keyboard. Its stale-hold recovery also cancelled a live editor
after 120 seconds. The render now preserves the visible grid and its keyboard
owner. An attached editor keeps its hold without a time limit.

A clone's launch name is provisional. Pending naming survives relaunch and
session rekeying. Its first delivered instruction supplies an immediate name,
which the naming service can refine. Later messages leave the name alone.
Manual names always win, including while a naming request is running. Local
and provider sends both report delivered instructions. Existing final names
are not rewritten.

A non-amber local row with no recorded answer previously took Go to Agent.
It now opens a reply card. The app records an invitation only when the queue
has no answer for that session, so a reply has a durable target. The existing
background start path starts its process. No terminal is requested by that tap.
Remote doors, amber handling and the explicit Go to Agent action retain their
existing behavior.

Evidence lives in the agent-names and cloneFirstMessage native drills, plus
AgentNamesTests, SessionRowTests, DeepLinkTests and LaunchGreetingTests.
