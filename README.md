# scooter-cli

`scooter` connects local tools to a [Scooter](https://github.com/chadac-me/scooter)
server. [scooter-mode](https://github.com/chadac-me/scooter-mode) uses it to
chat from Emacs and to open a conversation's sandbox over Tramp.

Work in progress.

## Install

Prebuilt static binaries for Linux and macOS (amd64, arm64) are attached to
each [GitHub release](https://github.com/chadac-me/scooter-cli/releases), with
`SHA256SUMS`; `scooter version` prints the release. Or use Nix:

```sh
nix profile install github:chadac-me/scooter-cli
```

## Commands for scripts and agents

Each prints JSON and exits; flags may come anywhere.

```sh
scooter login --server home --url https://scooter.example.org --api-key  # paste a key from Settings → API keys
scooter login --server home --url https://scooter.example.org \
  --webhooks-url https://scooter-webhooks.example.org --api-key          # /webhooks on its own host
scooter login --server home --url https://scooter.example.org --cookie   # or paste _oauth2_proxy
scooter login --server work --url https://scooter.work.example \
  --issuer https://idp.work.example --client-id scooter                  # browser, OIDC + PKCE
scooter servers                          # configured servers, and which are signed in
scooter ls [--active] [--all]            # your conversations, newest first
scooter new [--project] [--wait] "Fix the flaky login test"
scooter new --folder "Board/Design" "Add folder support to the CLI"  # straight onto a kanban stage
scooter send [--wait] ID "Also update the changelog"
scooter wait ID [--timeout 10m]          # until the turn ends or needs you
scooter show ID [--last 5]               # state, pending requests, recent messages
scooter cancel ID | scooter suspend ID | scooter url ID
scooter folders                          # your folders, as id and path
scooter mv ID "Board/Review" | scooter mv --unfile ID
```

`--folder` and `mv` take a folder id or its path from `scooter folders`, such
as `Board/Stage` for a kanban board's stage. `new` files the conversation
before sending the prompt, so the agent knows its card from the first turn.

`wait` (and `--wait`) report `state`: `idle` when the turn ended, `needs_user`
when the agent waits on an approval or question (listed in `pending`; answer
it at `url`), `error` when the run failed, or `running` on timeout.
`--project` asks the agent to clone the working directory's git remote and
branch, so push your work first.

Servers live in `~/.config/scooter/config.json` and logins in
`credentials.json` next to it (mode 0600). `--server` takes a name or URL,
then `$SCOOTER_SERVER`, then the default (the first server you log in to, or
`login --default`). OIDC ID tokens refresh on their own; when a login can't
be refreshed, commands exit 3 and ask you to run `scooter login` again.

`--url` is always the web UI's address, and the `url` links that `ls`, `show`,
`new` and `wait` print point there. With `--api-key`, commands go to
`/webhooks/agent-api/v1` on `--webhooks-url`, or on `--url` without it. Pass
`--webhooks-url` when the web UI sits behind an auth proxy such as oauth2-proxy
and `/webhooks` is served on its own host: the proxy would answer API calls to
the web UI's host with a redirect to its sign-in page.

An API key (Scooter's `apikeys` contrib) needs no auth proxy and doesn't expire
with a browser session. It reaches only your own conversations. It can answer
an agent's questions but not approvals, which stay in the web UI. A revoked or
expired key exits 3 like any other refused login. `scooter tunnel` needs a
cookie or OIDC login.

## `scooter acp`

`scooter acp --server https://scooter.example.org` is an
[ACP](https://agentclientprotocol.com) agent on stdin/stdout. A new ACP session
creates a Scooter conversation; `--conversation <id>` attaches the first one to
an existing conversation instead. `session/list` returns your top-level
conversations in the web sidebar's order (starred, then most recently active),
with their status, star, visibility and linked sources under `_meta.scooter`;
`session/resume` attaches without replaying history, and `session/close` stops
following a conversation. Sessions offer a `model` config option from the
server's `/models`; once you pick one, prompts go through `/agui` with
`X-Agent-Model`, as the web UI sends them (the conversation's own model needs
no pick and keeps `/messages`). Image prompts (png, jpeg, gif, webp, up to 5 MB)
go through `/agui` too, and images in history and live runs (yours, the
agent's, and tool results') are fetched from the conversation's assets and
inlined. A run started elsewhere (the web UI, a webhook, a schedule) arrives as
a `session/push`, its prompt included, and ends with `session_push_end`; while
any run is going, `_session/steering` adds your prompt to it, as the web UI's
interrupt does. `--replay-turns N` replays only the last N turns of a long
conversation.

Auth headers come from `--headers-command` (or `--headers-file`), as a JSON
object such as `{"Authorization": "Bearer …"}` or `{"Cookie": "_oauth2_proxy=…"}`.
With an API key, point `--server` at `/webhooks/agent-api/v1` on the host that
serves `/webhooks` and send it as the Bearer. The command is rerun once when the
server's auth proxy rejects a request, with `{retry}` in it replaced by `t`
(otherwise `nil`): first without it, in case the headers already changed, and
with it only when they didn't. Requests refused at the same time share that one
rerun, so an expired session asks you to sign in once, then the refused request
is retried and the event streams reconnect. If the command prints `null`, a
sign-in is already open elsewhere and the bridge asks again shortly rather than
prompting twice. Requests other than streams give up after `--request-timeout`
(15s) and name the server.

```sh
nix run github:chadac-me/scooter-cli -- acp --server https://scooter.example.org \
  --headers-command 'pass show scooter/headers'
```

## `scooter tunnel`

`scooter tunnel --server URL --conversation ID --headers-command CMD` pipes
stdin/stdout to a conversation's sshd, for use as an ssh `ProxyCommand`.
`--spec-file FILE` reads the server, conversation and headers from one JSON
file instead: `{"url": …, "conversation": …, "headers": {…}}`.
While the ssh service doesn't answer (the proxy's status poll fails with a
5xx, says it isn't running, or the upgrade gets a 5xx), it resumes the
conversation if it isn't running, starts the sandbox's `ssh` web service and
retries, for up to `--wait` (default 5m). From a shell:

```sh
ssh -o ProxyCommand="scooter tunnel --server https://scooter.example.org --conversation <id> \
      --headers-command 'pass show scooter/headers'" root@sandbox
```

## Development

`nix develop -c just ci` runs what CI runs: flake check, `gofmt`, `go vet`,
golangci-lint and the unit tests.
