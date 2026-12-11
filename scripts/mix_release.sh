#!/bin/bash
set -euo pipefail
IFS=$'\n\t'

# The one release build. The image, CI and a laptop all run this script, so what
# ships cannot drift from what was tested:
#
#   ./scripts/mix_release.sh
#
# `MIX_ENV` is exported here rather than left to the caller, because the two
# other ways this file could be run — the Dockerfile and a release job — should
# not have to remember it. The desktop bundle is a *different* release (its own
# config and release definition) and is built by `scripts/package.sh`, not here.

export MIX_ENV=prod

echo "--== Production deps ==--"
mix deps.get --only prod

# The esbuild and tailwind binaries, fetched by version into `_build`: not taken
# from PATH, so the CSS a reviewer saw is the CSS that shipped.
echo "--== Asset tooling ==--"
mix assets.setup

echo "--== Compile ==--"
mix compile

# What the admin footer reports: `git describe --tags --always --dirty` and the
# short commit, from the checkout. The Dockerfile passes the same values in as
# BUILD_* build arguments instead — a build context has no `.git`.
echo "--== What this build is ==--"
mix build.info

# `npm ci`, tailwind, esbuild, then `phx.digest`: the alias in mix.exs, so a step
# added there is a step added here. The digest is part of this call and not a
# step before it — it hashes the files tailwind and esbuild have just written,
# and a `mix phx.digest` ahead of them would only hash the previous build's
# output (or, in the image, nothing: `.dockerignore` drops `priv/static/assets`).
echo "--== Assets ==--"
mix assets.deploy

echo "--== The release ==--"
mix release --force --overwrite
