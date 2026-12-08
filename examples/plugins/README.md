# Example plugins

Scripts a deployment can start from, and the ones `docs/plugins.md` shows. Each
is a single Elixir expression whose inputs are already in scope, and each is
run by the suite (`test/confluence_phx_mirror/plugins/examples_test.exs`), so
none of them can rot while the documentation keeps quoting it.

Copy the folder to your deployment's plugins directory and edit:

```sh
cp -R examples/plugins/acme /path/to/plugins/
```

| file | hook | what it does |
| --- | --- | --- |
| `acme/html/01-mirror-links.exs` | `html` | rewrites links to a retired intranet host |
| `acme/html/02-external-links.exs` | `html` | opens outward links in a new tab (Floki) |
| `acme/markdown/01-em-dashes.exs` | `markdown` | turns em dashes into two hyphens |
| `acme/macro/drawio.exs` | `macro` | draws `drawio` and `toc`, declines everything else |

Try one before installing it: `/admin/plugins` runs a draft against a real
page's own input.
