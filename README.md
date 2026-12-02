# Patchfork.nvim

Make focused edits from Neovim using a fork of an existing Codex or Claude Code session. The fork edits your files directly and Neovim refreshes the affected buffers.

## Getting started

Add this repository to your Neovim runtime path and install either `codex` or `claude` on your PATH. Use a Codex version that supports `codex exec fork`. Git is optional. The plugin has been tested on Neovim 0.12.

Map the prompt in normal and visual mode.

```lua
vim.keymap.set({ "n", "x" }, "<leader>af", "<Plug>(PatchforkEdit)")
```

1. Open a file and run `:PatchforkLink codex <session-id>` or `:PatchforkLink claude <session-id>` with an existing local session ID. Run `:PatchforkLink` to enter it interactively. Patchfork saves the link for the workspace. The harness resolves the ID when the first edit runs.
2. Highlight code with `v`, `V`, or Ctrl-V and press `<leader>af` to open the upper-right prompt. In Normal mode the same key or `:PatchforkEdit` targets the current line. Press Ctrl-S or Esc then Enter to submit. Press Esc then `q` to close the prompt.
3. The upper-right panel lists running and queued requests in this Neovim instance. An animated `Editing` indicator appears at the start of the target line, with a spinner in the sign column when it is enabled. Jobs for a busy workspace start in submission order as the lock becomes available.
4. The spinner and queue entry disappear when the edit finishes. Successful edits stay in the current buffer view.

You can supply your own Markdown instructions using `instructions`.

```lua
require("patchfork").setup({
  instructions = "Make the requested edit directly and leave it uncommitted.",
})
```

Patchfork uses the Git worktree root when available. For a plain folder, start Neovim from the folder you want to work in. Patchfork uses Neovim's working directory if it contains the file, or the file's directory otherwise. Use the same workspace root across Neovim instances so they share a binding and lock.

Save modified buffers in the workspace before submitting. The lock allows one Patchfork job per workspace across Neovim processes. Use Patchfork between parent write operations because the parent terminal can still edit the same files independently.

If Neovim exits during a job, wait for the fork to finish before removing the empty `patchfork.lock` directory. For Git, the lock is inside the path printed by `git rev-parse --absolute-git-dir`. For a plain folder started from its root, run `:echo stdpath('state') . '/patchfork/' . sha256(resolve(getcwd()))` to find the directory containing the lock.

## Development

Run `nvim --headless -u NONE -i NONE -l tests/smoke.lua` from the plugin root. The test uses fake CLI executables in both a temporary Git checkout and an ordinary folder.
