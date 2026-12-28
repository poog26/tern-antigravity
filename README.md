# Antigravity for Tern

Press **Ctrl+Alt+A** to open a Google Antigravity chat beside your terminal. Attach a file with `@`, review a proposed diff, and approve or reject commands without leaving [Tern](https://github.com/stencil-hq/tern).

This independent plugin runs your installed [Antigravity CLI](https://antigravity.google/) via `agy acp` (Agent Client Protocol). The CLI handles sign-in and model access. You don't need OMP, a separate ACP server, or a second Antigravity profile.

## Install

1. Install Tern and the Antigravity CLI on the machine running Tern's daemon. Run `agy` in a terminal, complete sign-in, and exit the CLI. Check that `agy acp --help` recognizes the ACP command.
2. Install the plugin with Git available on your PATH:

   ```sh
   tern plugin install github.com/poog26/tern-antigravity
   tern plugin list
   ```

3. Open a project in Tern and press **Ctrl+Alt+A**, or choose **New Antigravity Chat** from the command palette. Type `/help` to see the available commands.

To update an installed copy, finish any active turns and run `tern plugin install github.com/poog26/tern-antigravity --force`. This replaces the plugin files. Don't use it on a development checkout. To uninstall the plugin, run `tern plugin remove antigravity`.

## Working in a chat

| Task | Shortcut or command |
| --- | --- |
| Send a prompt or queue it while busy | `Enter` |
| Insert a line break | `Shift+Enter` |
| Find a workspace file | `@` followed by part of its name |
| Choose a model | `Alt+P` or `/model` |
| Cycle thinking levels | `Shift+Tab` |
| Review the approval mode | `/mode` |
| Expand or collapse thinking sections | `Ctrl+O` |
| Close a picker or stop a turn | `Esc` |
| Browse or resume conversations | `/sessions` or `/resume` |
| Branch the conversation | `/fork` |
| Browse skills or change settings | `/skills` or `/settings` |

You can also start a chat from selected files in the Files pane or ask about a change from the Git panel. Tool cards show commands, output, and file changes alongside the streaming reply. Available models, thinking levels, and session actions depend on your CLI and account.

## Privacy and permissions

- The plugin uses your existing Antigravity profile, including configured hooks and MCP servers. Changes in the native CLI policy section of `/settings` affect the shared CLI configuration, not just this pane.
- Prompts and attached content go to Antigravity. Review attachments and permission requests before proceeding. Avoid Full Access in untrusted projects.
- The plugin saves prompt history and unsent drafts in Tern's local key-value store. It can read local Antigravity transcripts to restore sessions.
- Tern's Carly integration can see chat titles, models, and status. The sessions export also exposes folder paths and session IDs.
- **Don't post raw logs or private screenshots.** The `/log` inspector copies unredacted messages, which can include prompts, paths, file contents, and tool output. Settings can show MCP URLs and hook commands, including any credentials embedded in them.

## Troubleshooting

**No chat shortcut?** Look for `antigravity` in `tern plugin list` and try the command palette. If the plugin failed to load, run `tern plugin reload antigravity` and check the reported error.

**CLI not found?** Make sure Tern's daemon can find `agy`. If your shell uses an alias or wrapper, set `AGY_PATH` to the full path of the actual CLI executable in the daemon's environment, then restart the daemon after saving your work.

**Sign-in expired?** Run `agy` in a terminal to sign in again, then use `/reconnect` in the chat.

For a bug report, include your OS, Tern and CLI versions, steps to reproduce with a non-sensitive project, and a redacted error message.

## Development

Instead of installing a copy, clone the repository and link the checkout from its parent directory:

```sh
git clone https://github.com/poog26/tern-antigravity.git
tern plugin link ./tern-antigravity
```

Keep the checkout available while Tern runs. After editing, run `tern plugin reload antigravity`. Remove the link with `tern plugin unlink antigravity`.

`window.luau` registers commands and shortcuts. `host.luau` handles the chat block, `lib/acp.luau` communicates with the CLI, and `style.css` styles the pane.

This community project is not affiliated with or endorsed by Google or the Tern developers.

## License

The plugin is available under the [MIT License](LICENSE).

### Icon attribution

`assets/antigravity.svg` comes from [Lobe Icons](https://github.com/lobehub/lobe-icons). The following MIT license applies to that asset only:

> Copyright (c) 2023 LobeHub
>
> Permission is hereby granted, free of charge, to any person obtaining a copy
> of this software and associated documentation files (the "Software"), to deal
> in the Software without restriction, including without limitation the rights
> to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
> copies of the Software, and to permit persons to whom the Software is
> furnished to do so, subject to the following conditions:
>
> The above copyright notice and this permission notice shall be included in all
> copies or substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
> IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
> FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
> AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
> LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
> OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
> SOFTWARE.
