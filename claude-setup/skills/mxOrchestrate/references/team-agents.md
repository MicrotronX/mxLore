# Team Agents (Ad-hoc Escalation: spawn)

Detail behind the 2-line pointer in `SKILL.md`.

## Spawn flow

1. Claude recognizes: ad-hoc task is independent + parallelizable.
2. **Agent** call (`subagent_type` + `model` per Model Tiering, no `name`, see `agent-spawn.md`) with context:
   - Project slug + MCP access
   - Task description
   - Instruction: persist result as MCP note (tag: `team-result`)
3. Update `team_agents[]`: `{id, task, origin_workflow, spawned, status: 'running'}`
4. Log event (`type='spawn'`)
5. **Isolation:** Team agent has NO access to `orchestrate-state.json`. MCP only.
6. **Return flow:** Team agent done -> MCP note with tag `team-result`; its result
   arrives as a task notification.
7. Hook shows team status in line 2.
