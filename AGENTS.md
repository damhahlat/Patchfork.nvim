# Patchfork development

- Read `HANDOFF.md` if present. Check the working tree and recent commits before continuing.
- The plugin binds a workspace to an existing local agent session. Each request forks the linked session and edits files directly. Successful edits refresh the buffers and clear the job indicators. Keep this workflow free of result windows and automatic verification commands.
- Keep the parent session out of result delivery. The workspace lock coordinates Patchfork jobs across Neovim processes. An independently launched parent agent can still write to the same files.
- Use argument lists when spawning programs and keep the editor responsive while the agent runs.
- Run `nvim --headless -u NONE -i NONE -l tests/smoke.lua` after changes to the edit workflow.
- Keep `HANDOFF.md` local. Update it at working checkpoints with the current state, checks run, and next unfinished step.
