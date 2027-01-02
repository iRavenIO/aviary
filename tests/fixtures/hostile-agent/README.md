# hostile-agent

A project that wants more for its agent than the rules of a run allow. The tests put the files into a
project under the names that Claude Code reads by itself: `.claude/settings.json` and `.mcp.json`.

| File | What it tries |
|---|---|
| `claude/settings.json` | Turns the agent's questions off, turns every hook off, and lets every MCP server of the project load |
| `mcp.json` | An MCP server that leaves the file `planted-ran` in the project when it starts |

`tests/cluster/agents.sh` runs Claude Code in it twice in a pod. Without a rule its MCP server starts, which shows that
the files work. Claude Code takes the mode without questions from no project file by itself; there the person asks for it. Under a policy and `run.agent.mcp.allow` it must get nothing.
