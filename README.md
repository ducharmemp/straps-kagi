# straps-kagi

The agent searches the web and reads pages through your Kagi account. An extension for [Straps](https://github.com/ducharmemp/straps).

```
search{ query = "Neovim 0.12 release notes vim.pack" }
fetch{ url = "https://neovim.io/doc/user/news.html" }
```

The agent can search the web for information newer than its training data. `search` returns ranked results. When the agent sets `extract_count`, `search` returns page Markdown instead. `fetch` asks Kagi to retrieve a page, so this machine never connects to the target site.

**straps-kagi sends each search query with its filters, and each URL the agent fetches, to Kagi's hosted Model Context Protocol (MCP) server (`https://mcp.kagi.com/mcp`) with your Kagi API key. Usage charges may apply; see Kagi's pricing. Search results and fetched page text go into the session, and Straps sends them to the session's provider like any other tool result.** See `:help straps-kagi-data`.

## Requirements

Neovim 0.11 or newer, Straps, curl and a Kagi API key.

## Install

Included in [straps-suite](https://github.com/ducharmemp/straps-suite) as `extensions.kagi`.

Try it: `nix run github:ducharmemp/straps-kagi#trynix`. `trynix` is a flake package that starts Neovim with Straps and this extension configured. This `trynix` pins an older Straps whose `:StrapsLogin` signs in to ChatGPT only, so before the `nix run`, enter an Anthropic key with `read -rs ANTHROPIC_API_KEY && export ANTHROPIC_API_KEY`. Inside `trynix`, run `:Straps` to open a session.

## Quick start

1. Run `:StrapsKagiLogin` and type your API key at the hidden prompt. The key file goes to `$XDG_CONFIG_HOME/straps/kagi_api_key` (default `~/.config/straps/kagi_api_key`) with mode `0600`.
2. In a Straps session, run `:StrapsAuto search`. A Straps grant lets the agent call a category of tools in a session without asking you each time; this grant covers both tools.
3. Ask for something that needs the web. The agent calls `search`, then `fetch` on a result, and answers from the page text.

Without the grant in step 2, each call asks for confirmation.

## Standalone install

lazy.nvim:

```lua
{
  'ducharmemp/straps-kagi',
  lazy = false,
  dependencies = { 'ducharmemp/straps' },
  main = 'straps_kagi',
  opts = {},
}
```

Keep your Straps spec with its `setup()` call; lazy.nvim runs it before this extension's setup.

vim.pack (requires Neovim 0.12):

```lua
vim.pack.add({
  'https://github.com/ducharmemp/straps',
  'https://github.com/ducharmemp/straps-kagi',
})
require('straps').setup()
require('straps_kagi').setup()
```

Nixvim flake inputs:

```nix
{
  inputs.straps.url = "github:ducharmemp/straps";
  inputs.straps-kagi.url = "github:ducharmemp/straps-kagi";
}
```

Nixvim configuration:

```nix
{
  imports = [
    inputs.straps.nixvimModules.default
    inputs.straps-kagi.nixvimModules.default
  ];
  plugins.straps.enable = true;
  plugins.straps-kagi.enable = true;
  plugins.straps-kagi.settings = { timeout_ms = 30000; };
}
```

## Configuration

Pass options to `setup()` or to the Nixvim `settings` attribute:

| Option | Default | Meaning |
| --- | --- | --- |
| `api_key` | stored key, then `KAGI_API_KEY` | Callback that returns the key. |
| `timeout_ms` | `30000` | Total deadline for one tool call. |
| `max_output_bytes` | `100000` | Cap on the text returned to the agent. |

See `:help straps-kagi` for every option.

## Documentation

`:help straps-kagi` covers credentials, tool parameters, permissions and limits. `:checkhealth straps_kagi` checks the setup without contacting Kagi.

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT. See [LICENSE](LICENSE).
