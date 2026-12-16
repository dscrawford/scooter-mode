# scooter-mode

Use [Scooter](https://github.com/chadac-me/scooter) from Emacs: browse and start
conversations on one or more Scooter servers, chat through
[agent-shell](https://github.com/xenodium/agent-shell), and sign in behind
oauth2-proxy.

Work in progress.

## Emacs

Needs Emacs 29.1+, `magit-section`, `transient`, `agent-shell` and `curl` 7.76+ (shell-maker checks it), plus
the `scooter` binary from [scooter-cli](https://github.com/chadac-me/scooter-cli)
on `PATH` (`nix profile install github:chadac-me/scooter-mode` installs it too).

```elisp
(add-to-list 'load-path "~/src/scooter-mode/lisp")
(require 'scooter)
(require 'scooter-project)          ; C-x p p and Projectile hooks
(server-start)                      ; lets the bridge refresh logins
(keymap-global-set "C-c s" scooter-command-map)
(scooter-agent-shell-register)      ; each server in agent-shell's picker

(setq scooter-servers
      '((home :url "https://scooter.example.org" :auth api-key)
        (work :url "https://scooter.corp.example"
              :auth (oidc :issuer "https://oauth.id.jumpcloud.com/"
                          :client-id "scooter-emacs"))))
```

- `C-c s l` lists conversations on every server as a table (status icon,
  title, model, links, owner, last activity), starred ones first. Hover an
  icon for what it means; `TAB` on a row shows its details (id, created, linked PRs and threads, URL). `RET`
  opens one in agent-shell; `c` new, `s` star, `t` retitle, `k` stop the run,
  `z` suspend, `f` files viewer, `b` browser, `g` refresh, `?` menu.
  Shells are named `Scooter <slug>@<server>`; a new conversation's shell
  takes its slug after the turn in which the agent titles it.

  ```
  home  https://scooter.example.org  me@x.com · admin  6 conversations
    Title                    Model              Links          Owner      Active
  ★ Starred (1)
  ! Fix login                claude-opus        #12                       12m
  Folders (1)
    Work (2)  ⧗ 1 week
  ● Old spike                (default)                                    ⧗7h
  ● Release notes            (default)                                    1d
      Infra (1)
  ● Bump the cluster         claude-sonnet      !4                        2h
  Recent (1)
  ● Answer the Slack questi… (default)          Slack                     5h
  ↯ One-shot (1)
  ● ↯ Lint the repo          (default)                                    1m
  ```
- The list groups conversations by folder, as the web sidebar does:
  Starred, then a Folders heading with your folders (nested up to three
  deep) and, after them, the kanban boards, then Recent for the unfiled
  ones. `TAB` folds a folder, and folds are kept across sessions
  (`scooter-list-folds-file`). `RET` on a board opens it in
  `scooter-kanban`. `M` moves the conversation at point into a folder,
  or back to Recent. `+` makes a folder inside the one at point (`C-u`
  for the top level), and `R` and `D` rename and delete it. `c` on a
  folder starts an empty conversation filed there before its first
  message, which you type in the shell. A conversation that was created
  but never sent shows as "New conversation (draft)". `F` switches to the
  flat table (`scooter-list-view`). When the sign-in can't see which
  folder holds what (an API key), the list shows the table.
- Links read as the web UI's chips: `GitHub PR #12: Fix login`, `GitLab MR
  !4`, `Jira issue ABC-1`, `Slack thread`, `Confluence page: Runbook`, each
  after its source's icon (from
  [nerd-icons](https://github.com/rainstormstudio/nerd-icons.el) when
  installed, else a dot in its colour). The list's Links column keeps just
  the icon and `#12`, `!4` or the key. A GitHub link off github.com names
  its host, `GitHub (ghe.corp.com)`, the only sign of which GitHub profile
  made it. A source scooter-mode doesn't know reads as `Source kind`;
  `scooter-link-sources` adds a label and icon for it.
- Scooter deletes a conversation that has been idle longer than its
  folder's retention policy; a folder without one uses its parent's, and
  an unfiled conversation the server's default. Starred ones are kept.
  `L` on a folder sets its policy from the web's choices: the inherited
  one ("Default (30 days)", "Same as Work (1 week)"), Never, 1 day, 1
  week, 30 days, or Custom… (a number of hours, days or weeks, up to 10
  years). A folder's heading shows its own policy (`⧗ 1 week`, `∞`; the
  hourglass is a nerd-icons one when installed), and a row's details say
  when it will be deleted. In the last tenth of its
  lifetime, and at least its last day, the Active column counts down
  (`⧗23h`, face `scooter-list-expiring`). Boards are managed by Scooter,
  so their policy is set on the server, not here.
- Models: `=` in the list or board, `C-c s =` anywhere, or agent-shell's
  `C-c C-v` in a Scooter shell (`scooter-set-model`) picks the
  conversation's model, as the web picker does. The pick is saved on the
  conversation at once, with no message sent, so the web UI shows it
  straight away. The first choice, `Default (claude-…, goose)`, names the
  model a run really uses when none is picked; the rest are grouped by
  provider (BYO Claude, GitHub Copilot, Claude Code, goose) with the
  server's hints, and BYO Claude's models are unavailable, with the reason,
  while your container is offline. The list's Model column shows a
  conversation's pick, or the default it runs on, dimmed. `C-u C-c s c`
  (`scooter-new`) asks for the server and a model from the same picker; a
  server's `:model` in `scooter-servers` still sets the model for
  conversations started without a pick, and the list's default column.
  A server older than the switch route takes the pick with the shell's
  next message instead.
- A linked PR or MR shows its state, as the web UI's git icons do: open
  green, draft grey, merged purple, closed red, with the state in its
  tooltip and a git icon in place of the source's. It shows in the Links
  column, a row's details, kanban cards and `C-c s k`'s choices, and
  changes live when the forge reports a new state (GitHub's webhooks
  record it; GitLab MRs have no state yet). `I` in the list or board, or
  `scooter-link-icons`, turns all link icons off and leaves the colours.
- Approvals render in the shell. The agent's questions become an
  agent-shell form (`scooter-agent-shell-forms`, on by default, turns on
  agent-shell's experimental forms in Scooter shells only; off, they
  point at the web UI). AWS access requests show the account, risk,
  policy and approvals still needed above Approve/Deny. Databricks
  workspace requests show the workspace, the access level and what it
  covers, how long it lasts and the call the agent tried; handoffs show the
  new conversation's title, model, folder and brief; commit identity
  proposals show the identity. A checklist (`ask_checklist`) becomes a form
  with one multi-select per group, ticked as the agent left them, and a note.
  Settings and tour cards, which work the web UI itself, point there. When
  Scooter says you can't approve a request (it waits on someone with a
  role, or you already approved it), the shell says why and offers only
  Deny. Kinds with no card here list their fields and the web UI link. A
  request answered in the web UI is withdrawn from the shell.
- Permission asks, which any provider raises when a rule says `ask`,
  show each capability with its description and scope, how long
  allowing lasts and the agent's reason. The buttons are the server's:
  Allow once (when the blocked call can simply be retried), Allow for
  the rule's time (a grant in this conversation only) and Deny. When
  the agent asks ahead with `permissions_request`, the card's title starts
  "Ask ahead" and says the agent is not blocked yet. When several are
  open at once, `C-c C-y` in the shell (`C-c s a` elsewhere,
  `scooter-agent-shell-answer-permissions`) gives them all one answer,
  after listing them; requests that don't offer that answer stay open.
- `C-c s b` (`scooter-sandbox`) shows the conversation's sandbox (status,
  size, visibility) and resizes, suspends or resumes, restarts, compacts,
  renames, stars or changes its visibility; `C-c s w` opens, copies, starts
  or stops one of its web services; `C-c s k` opens a linked resource (`C-u`
  copies its URL). Each acts on the Scooter shell you are in or the row at
  point in `scooter-list` (`m`, `v`, `l` there), and `C-u` picks another.
  Links added while a conversation is open, and web services the agent
  starts, show up as notes in its shell.
- `C-c s G` (`scooter-grants`, `G` in the list and on a card) shows what
  the conversation has already been allowed, as the web Approvals tab does:
  each grant's provider, what it covers, its scope, who granted it and when,
  and when it ends (active ones soonest first, ended ones folded below).
  `k` revokes the grant at point after asking, `e` extends it or makes it
  indefinite, `v` revives an ended one; a verb you may not use says why
  instead. Above them, the approval cards still waiting say whether you can
  approve each and, when not, why. Grants are per conversation; `g`
  refreshes after a change in the web UI.
- `C-c s i` (`scooter-session`) shows what the web UI's Session and
  Approvals tabs show for one conversation: its state, owner, model,
  visibility, sandbox size and workspace, a pending restart, context usage,
  web services, links and other chats; then the requests waiting on you,
  the ones answered lately and its grants. On a request, `a` approves, `d`
  denies and `RET` picks any of its answers; you can't approve one that the
  approval greys out for you, and questions are answered in the shell (`o`)
  or the web UI (`w`). The answer goes to Scooter as the web UI's does, so
  an open shell withdraws its own copy. It's `A` in `scooter-list`, and
  `C-c C-i` on the board (where `A` decides a gate) and in a Scooter
  shell; `g` refreshes it, and it
  refreshes itself when the conversation changes.
- `C-c s c`, `C-c s r`, `C-c s p` start a conversation from a prompt, the
  region, or the current project; `C-c s R` sends the region to an existing
  one.
- One-shots: `C-c s 1` (`scooter-new-oneshot`), or `C-u C-u` before
  `C-c s c`, `r` or `p`, or `C-u c` in the list, starts a conversation
  that Scooter deletes, with its sandbox and volumes, once its run ends
  with nothing queued after it (starring it keeps it). The list marks
  one-shots `↯` (hover for what that means), shows unfiled ones under
  their own One-shot heading after Recent, and drops a row when the
  server deletes it; `O` hides or shows them
  (`scooter-list-show-oneshots`). A shell on one says "↯ one-shot" in its
  header. When the conversation is deleted, the shell shows a note and
  becomes read-only, and its bridge stops following it, so it never
  retries a conversation that is gone. Servers mark one-shots in the list
  rows only once the router sends `oneshot`; until then the ones this
  Emacs started or opened are marked. API-key servers can't start
  one-shots: the key API doesn't take the flag.
- Waiting runs: while a turn waits on a cold sandbox, the shell's header
  says "◷ Starting…". If setup or the agent stalls, it shows "⚠ Setup
  stalled" (hover for the server's reason), then "⟳ …, retrying 2/5" while
  Scooter retries. The turn stays open until a retry gets through or the
  retries run out. `C-c s W` (`scooter-run-status`) repeats the reason;
  outside a shell, it reports the latest shell that is waiting. A command
  that Scooter timed out shows as a failed tool call. A run closed when
  its conversation moved to another server host ends as stopped, with a
  note.
- Auth: `api-key` asks for a key from Scooter's Settings → API keys (or reads
  it from auth-source, host = the server, user = `scooter-api-key`) and saves
  it like a cookie. It needs no auth proxy and lasts until the key expires,
  but reaches only your own conversations, answers questions but not
  approvals, and has no live list updates (`g` refreshes) or Tramp. See
  [API keys](#api-keys).
  `cookie` asks for the `_oauth2_proxy` cookie (or reads it from
  auth-source, host = the server, user = `_oauth2_proxy`) and saves it to
  your first `auth-sources` entry, replacing the old one. If oauth2-proxy
  runs with `--cookie-name`, give it: `(cookie :cookie-name
  "__Host-scooter_oauth2")` sends, asks for and stores that cookie
  instead (host = the server, user = the name). `oidc` logs in
  through the browser with PKCE; oauth2-proxy must run with
  `--skip-jwt-bearer-tokens` and accept the client as an extra JWT issuer.
  GitHub issues no ID tokens, so GitHub-backed servers use `cookie`.

### Signing in through a browser

With `:auth (cookie :browser BROWSER)` the cookie comes from your own browser
instead of being pasted. `BROWSER` is `firefox`, `chromium`, `chrome`,
`brave` or `librewolf` (see `scooter-auth-browsers`), or `t` for all of them:

```elisp
(setq scooter-servers
      '((home :url "https://scooter.example.org" :auth (cookie :browser t))))
```

When a request needs a cookie (none saved yet, or the saved one was refused),
Emacs reads the session cookie (`_oauth2_proxy`, or the `:cookie-name` you
give) from the browser's profiles and checks it against the server's
`/oauth2/auth`. If a browser is already signed in, that is all; otherwise
`<server>/oauth2/start` opens — in that browser for a named one, through
`browse-url` for `t` — and Emacs watches the profiles until the new session
shows up (`scooter-auth-login-timeout`, 5 minutes; `C-g` gives up). Either way
the cookie is saved to auth-source as with plain `cookie`. It never asks you
to paste it. `C-c s s B` (`scooter-auth-browser-login`) does the same on
demand.

- Firefox-family profiles come from `profiles.ini` (the default one first,
  then the rest, then any other directory there holding a `cookies.sqlite`);
  Chromium-family ones from the user data directory's `Local State` (the
  last used first). The directories searched are in `scooter-auth-browsers`,
  with XDG, Snap and Flatpak locations; set `scooter-auth-browser-profile` to
  read one profile only. The databases are copied before reading, so a
  running browser is fine. Needs Emacs built with sqlite
  (`(sqlite-available-p)`). Without it, or with no profile at all, you get an
  error saying so; use plain `cookie` if you want to paste the value.
- Chromium encrypts its cookies. With its basic password store (the usual
  thing outside GNOME/KDE sessions) they're decrypted right here; with the
  keyring (`v11` values) the key is read from the Secret Service item
  `"Chromium Safe Storage"`/`"Brave Safe Storage"`/… through `secrets.el`,
  so Emacs needs D-Bus and an unlocked keyring. Cookies that can't be
  decrypted are skipped, and a timed-out sign-in says how many. Chromium on
  macOS keeps its key in the Keychain and isn't read.
- Cookies for the server's host and its parent domains count (a
  `--cookie-domain=.example.org` session works), and a session oauth2-proxy
  split into `_oauth2_proxy_0`, `_1`, … is joined back into one value. A
  server whose oauth2-proxy runs with `--cookie-name` needs that name in
  `:cookie-name`, e.g. `(cookie :browser t :cookie-name
  "__Host-scooter_oauth2")`; otherwise Emacs waits for a cookie that never
  appears.
- Each browser's `:program` opens the page (`browse-url-firefox-program`,
  `browse-url-chromium-program`, `brave`, …); when it isn't on `PATH`,
  `browse-url` does. If the server doesn't serve oauth2-proxy's
  `/oauth2/auth`, point `scooter-auth-browser-check-path` at a path that
  answers 2xx only when signed in.
- One sign-in runs at a time: while Emacs waits, other shells' bridges are
  told to retry and wait for it. A sign-in that times out or is cancelled
  with `C-g` isn't repeated until your next command, so one `scooter-kanban`
  waits once, not once per request it makes; background work (change
  streams, timed refreshes) never opens the sign-in page at all.

### API keys

A key reaches a smaller API than a browser session: list, open, chat,
star, retitle, stop, suspend and file conversations into folders. On an
`api-key` server, everything else (the kanban board, personal skills and
hooks, web services, links, sandbox size/restart/compact/visibility, Tramp,
live updates) stops at once with "*Feature*: needs cookie or OIDC
sign-in, not an API key", without sending the request; `C-c s b` offers
only the actions a key may take. Where `/webhooks` has its own host, name
it with `:webhooks-url`:

```elisp
(home-key :url "https://scooter.example.org"
          :webhooks-url "https://scooter-hooks.example.org"
          :auth (api-key :browser firefox))
```

`C-c s P` (`scooter-api-keys`, also under Servers in `C-c s s`) lists your
keys on a cookie or OIDC server: name, access, created, expires, last used.
`c` makes one and shows its secret once (`w` copies it), offering to save
it to auth-source for that host, where `api-key` servers read it; `D`
revokes the key at point; `g` refreshes. Scooter manages keys only for a
browser session, so on an `api-key` server `scooter-auth-login` (`C-c s s
L`) instead pastes a key or mints one: it borrows a session from the
browser `:browser` names (or a pasted cookie) for that one request, then
saves and uses the new key and forgets the session.

`C-c s n` (`scooter-connections`) lists the accounts you can link on a
server, as in Settings: one row per GitHub profile that lets you link
your own account, and GitLab. Scooter acts as the linked account in your
private conversations. `RET` links the row at point in the browser and
waits until you finish, `t` links a personal access token instead, `D`
unlinks, `g` refreshes. When a shell opens and a linked account has
expired, the shell says so and offers a button that links it again;
set `scooter-agent-shell-note-expired-accounts` to nil to turn that off.
Scooter keeps your own links only for GitHub and GitLab; other services
use the deployment's credentials, so they don't appear here.

### Kanban boards

`C-c s K` (`scooter-kanban`) shows the boards of the server's kanban
contrib, the same boards as the web UI's /boards:

```
home  https://scooter.example.org  v1.6.0  me@x.com · admin  1 board
Work  5 cards  ! ●
  Design (3) ●
    ● Triage CI flakes
      No status yet · Gates 1
    ● Write docs
      You · 2h ago · Gates 1
    ● Fix login HIGH dotfiles
      PR #4 open, CI green · Agent · 5m ago · Blocked by 1 · Gates 1 · Approve: Sign-off
  In progress (1) ◆2 !
    ! Kanban in Emacs URGENT
      No status yet · Gates 1
  Done (1)
    ● Shipped
      No status yet
  Tags, skills and gates (1, 1, 2)
    tag    dotfiles  blue
    skill  Repos  board-repos
    gate   Sign-off  entering In progress  approval  added by you
    gate   Unit tests  leaving In progress  prompt  follows board-repos  added by an agent
```

Each stage lists its cards in board order: status icon, title, High or
Urgent, tags, the agent's note, who moved it last and what still blocks
it. The icons of the cards waiting on you, working or failed roll up to
the stage and board headings, so a folded stage still shows what is going
on inside it; the waiting icon's tooltip counts their approvals (`3
approvals waiting, 2 cards`). A card lists its PRs and MRs in their state's colour, and a
merged mark on a stage or board heading counts the cards whose PR has
merged but that haven't reached the last stage. Boards, stages and cards fold like an outline: `TAB` folds the one at
point, `M-2` folds everything to boards, `M-3` to stages and `M-4` shows
every card; a card folds open to its description, approvals waiting (`2
approvals waiting`), blockers, links and URL. `C-c C-i` opens its `scooter-session`.
The boards start folded (`scooter-kanban-fold-boards`), and a fold stays as
you left it when the board refreshes.
`RET` opens the card's conversation in agent-shell in another window and
keeps the board in view (`o` shows it without leaving the board, `]`/`[`
step through the cards). From a Scooter shell, `scooter-kanban` shows the
board beside it with point on that conversation's card.

To open each card's chat in a tab of its own instead, set
`scooter-kanban-open-in` to `tab`. The tab is named after the card, `RET`
on the card again switches to it, and closing the tab closes the chat's
shell (the conversation stays on the server; `RET` reopens it). `o` opens
the tab in the background, and `C-c C-k` from a chat goes back to the
board's tab. `]`/`[` still show cards in a window, so stepping through
them doesn't open a tab for each.

- Cards: `>`/`<` next or previous stage, `m` any stage, `M-<up>`/`M-<down>`
  reorder, `c` a new conversation in the stage at point (type its first
  message in the shell it opens; `C-u c` makes it a one-shot, after asking,
  since its card leaves the board when its first run ends), `a` put an
  existing conversation there, `u` take it off the board, `#` tags (new
  names make tags), `P` priority, `e` description, `x`/`X` add or remove a
  blocker, `A` approve or reject a gate. A move to another stage tells the agent, as the web UI does
  (`scooter-kanban-announce-moves`).
- The list's conversation keys work on cards too: `s` star, `t` retitle,
  `k` stop, `z` suspend, `C-c C-b` sandbox, `v` web services, `l` links,
  `G` grants, `b` browser, `w` copy URL.
- Boards: `N` new, `R` rename, `D` delete; `E` edits the stages, tags, gates and
  skills of the board at point. `?` lists everything.

After each server's boards come its **Skills**, your personal skills
(Settings → Skills on the web: a name, when to use it, and markdown
instructions, loaded by every conversation of yours), and its **Hooks**, the
deployment's hooks with the ones you may turn off:

```
Skills  2
  ● acme-conventions
    Conventions for acme/app. Use when working in it or reviewing its PRs.
  ○ old-notes  disabled
Hooks  1
  ● finish-or-ask  Stop  required
    Send the agent back to work instead of ending.
```

A skill is edited as the file the agent will see, in a window of its own:
front matter with its name and details, then the markdown body. `i` starts
a new personal skill on the server at point, and `RET` or `e` on a skill
opens it:

```
---
name: acme-conventions
description: Conventions for acme/app. Use when working in it or reviewing its PRs.
enabled: true
---

# acme/app

Run `just ci` before opening a PR.
```

`C-c C-c` submits it, creating or updating the skill from the front matter
and body (`C-c C-k` discards; the buffer stays open if the server refuses
it, with its reason). A board's skills (`E s` to add, `e` on one to edit)
open the same way, with only a `name` line, since every card on the board
gets them. `!` enables or disables the personal skill or hook at point
(`RET` on a hook does too); `E K` deletes a personal skill. The server has
no way to write hooks, so Emacs only lists and toggles them. Changes apply
to conversations started afterwards.
- `C-c s M` (`scooter-kanban-file`) puts the current shell's conversation
  on a board.

#### Gates

A board's **gates** are checks a card passes as its agent moves it out of
a stage (`leave`) or into one (`enter`): a `prompt` gate the agent carries
out and answers (run the tests, say), optionally following one of the
board's skills, and an `approval` gate you grant. They are listed under
*Tags, skills and gates* with their stage, kind, skill and whether you or an
agent (`kanban_set_gate`) added them; `TAB` unfolds a gate's prompt. A
stage with gates shows `◆N`, and a card shows `Gates N` for the gates its
next move owes and `Approve: …` when its agent waits on your approval.
Unfolding the card shows each gate's answer: passed or failed by the agent,
waiting for you, approved or rejected by you, with the note.

`E g` writes a new gate on the stage at point and `e` on a gate (or `E G`)
edits it, as a file like a skill, its prompt as the body:

```
---
name: Unit tests
stage: In progress
direction: leave
kind: prompt
skill: Repos
---

Run `just ci`; it passes when CI is green.
```

`E {`/`E }` reorder gates (they are met in order) and `E X` deletes one; a
deleted stage takes its gates with it. `A` approves or rejects an approval
gate on the card at point, with a comment for the agent. Your own moves are
never gated, as on the web; but `>`, `<` or `m` past a prompt gate first
asks whether the card's agent should make the move, carrying out the gates
on the way (`a`), or you move it anyway (`m`). A server refusal, such as a
gate without a prompt, shows the server's reason.

The buffer follows `/conversations/events`, and redraws when a change
arrives while it is in view (or as soon as it comes back into view).

### Roles and the Admin Area

`scooter-list` and `scooter-kanban` name you and your roles after each
server's URL, from the server's `/whoami`. If you are in a server's
`admin` role, `C-c s s` gets an Admin group, and `C-c s A`
(`scooter-admin`) lists that server's roles, as the web UI's Admin Area
does:

```
home  https://scooter.example.org  root@x.com · admin, reviewers
  admin  1 member
    Sees the Admin Area.
    root@x.com                           locked, from config
  reviewers  1 member
    alice@x.com                          added by u1 · 2025-12-06
```

`a` adds an email or `user:ID` to the role at point, offering the
server's known users; `k` removes the member at point. Members set in
`scooter.roles` are locked and can only change in the server's config. `b` opens
the Admin Area in the browser, and `g` refreshes. A server that isn't
yours to administer says so instead of listing roles.

### Versions

`scooter-list` and `scooter-kanban` show each server's Scooter release
after its URL (`home  https://scooter.example.org  v1.6.0  …`). The
release comes from the server's `/version.json`, read once a session
with your sign-in. Servers without chadac-me/scooter#1601 don't publish
it, and an API key can't read it, so those headings show none. `C-c s v` (`scooter-about`, `v` in
`C-c s s`) lists scooter-mode's version and the Scooter release and
commit it was last synced against, what `scooter version` (the bridge) prints, and
each server's release, linked to its source on GitHub. `g` there reads
the servers again.

scooter-mode warns once a session when a server is two or more minor
releases, or a major release, past the one it was synced against, and
links Scooter's changelog: features newer than that may be missing here.
When a server lacks a route, the message names the feature and what
provides it: a contrib the server doesn't enable, such as `kanban` or
`apikeys`, or the Scooter release that added it, such as v1.6.0 for the
Admin Area.

### MCP servers

`C-c s m` (`scooter-mcp-servers`; with `C-u`, pick the server) is the web
UI's Settings → MCP servers: MCP servers started in every sandbox of yours,
from an npm or PyPI package or a nixpkgs attribute. The agent sees their
tools as `mcp__sandbox-<name>__…`, and a change reaches running sandboxes
within a couple of minutes.

```
MCP servers on home  https://scooter.example.org
Servers (1)
  fetch  PyPI  enabled
    mcp-server-fetch
Catalog (25)
  fetch  PyPI  added
    Fetch a URL and read it as markdown
  filesystem  npm
    File access scoped to /workspace
    @modelcontextprotocol/server-filesystem /workspace
Registry: notes (2)
  io.github.acme/paid  PyPI  needs an API key
```

**Catalog** is the deployment's curated list; `s` searches the MCP
registry, showing its first 20 runnable matches that aren't in the catalog.
`a` adds the catalog or registry row at point, asking its name and
arguments (shell-quoted; don't put API keys there, the agent can read
them). `c` adds any package. A sandbox's servers can't be given API keys,
so rows marked "needs an API key" can't be added. `!` enables or disables
the server at point, `D` removes it, `RET` shows a row's details and `?`
lists everything. A server without the mcpservers contrib says so; a
server you sign in to with an API key refuses at once, since MCP servers
need cookie or OIDC sign-in.

### Sandbox files over Tramp

`C-c s f` (`scooter-find-file`) opens a file in a conversation's sandbox:

```
/scooter:<conversation>@<server>:/workspace/...
```

`<conversation>` is the title slug shown in `scooter-list` (or an id prefix),
and both parts complete. In a Scooter agent-shell buffer, `C-x C-f`,
`C-c C-f` and `C-c s f` start in that conversation's sandbox (`C-u C-c s f`
asks), and `C-c C-j` opens Dired on its `/workspace` (agent-shell's
`C-c C-d` stays comint's send-EOF). The keys live in
`scooter-agent-shell-files-mode-map`, so `keymap-set` rebinds them. Paths
like `/workspace/foo.mjs:42` (also `:42:5` and `#L42`) in the agent's text
and tool output become links: `RET` or a click opens the file in the sandbox
at that line (`scooter-agent-shell-link-paths` turns this off). Tramp runs `ssh` with `scooter tunnel` as its
ProxyCommand, which wakes the sandbox, starts its `ssh` web service and pipes
sshd over a WebSocket. The sandbox needs `webServices.ssh.enable`, and `ssh`
must be on your `PATH`. Before each connect Emacs writes the conversation id
and current auth headers to a 0600 file under `scooter-tramp-directory`, next
to the client key.

### Diagrams

Scooter's file viewer draws Mermaid and Graphviz diagrams; Emacs draws them
with your own `mmdc` ([Mermaid CLI](https://github.com/mermaid-js/mermaid-cli))
and `dot` ([Graphviz](https://graphviz.org)). In a Scooter shell, each
fenced `mermaid`, `dot` or `graphviz` block gets a button above it: `RET` or
a click on it (or `RET`, `C-c C-g` or `C-c s d` in the block) swaps the
source for the picture and back. Opening a `.mmd`, `.mermaid`, `.dot` or
`.gv` file in a sandbox turns on `scooter-diagram-file-mode`, where `C-c C-g`
previews the whole file; an edit drops the preview. Set
`scooter-diagram-offer-in-files` to `t` for local files too. Drawings follow
the theme (Mermaid's dark theme, Graphviz in the default face's colour) and
are cached under `scooter-diagram-cache-directory`. Scooter has no route
that renders diagrams (the viewer draws them in the browser), so without the
program, or in a text terminal, a diagram stays source, and its button says
what to install. `scooter-diagram-mmdc-program` and `scooter-diagram-dot-program`
name the programs; `scooter-diagram-mmdc-arguments` passes extra flags, e.g.
`("-p" "puppeteer.json")` where Chromium needs `--no-sandbox`.
`scooter-agent-shell-diagrams` turns the buttons off. Generated images,
JPEG from Gemini included, show inline in history and live runs.

### Keys

`C-c s` (`scooter-command-map`):

| Key | Command | | Key | Command |
|---|---|---|---|---|
| `s` | menu (`scooter-dispatch`) | | `i` | session and approvals |
| `l` | conversation list | | `b` | sandbox |
| `K` | kanban boards | | `a` | answer open permission asks |
| `M` | put this conversation on a board | | `w` | web services |
| `m` | MCP servers | | `k` | links |
| `o` | open a conversation | | `=` | model |
| `c` | new | | `G` | grants |
| `1` | new one-shot | | `W` | why the run is waiting |
| `f` | find file in a sandbox | | `A` | roles (admins) |
| `r` / `R` | new from / send the region | | `P` | personal API keys |
| `p` | new from the project | | `n` | linked accounts |
| `d` | draw the diagram at point | | `v` | versions |

`C-c s s` also has the server commands: `S` default server, `L` log in,
`B` browser sign-in, `C` set cookie, `y` set API key, `F` forget
credentials, `I` install the `scooter` binary. Each buffer's `?` lists its
own keys. `just ci` fails when a command has neither a key nor a menu entry
(`test/check-bound.el`).

### Options

Besides the ones above, `M-x customize-group RET scooter`:

- `scooter-acp-command`: the bridge command (`("scooter" "acp")`);
  `scooter-install-binary` (`ask`, `t`, nil) downloads it when missing, from
  `scooter-install-release-url`.
- `scooter-acp-replay-turns`: replay only a conversation's last N turns.
- `scooter-emacsclient-program`, `scooter-curl-program`,
  `scooter-tramp-ssh-program`, `scooter-tramp-ssh-keygen-program`: the
  programs used.
- `scooter-http-timeout`: seconds before a request gives up.
- `scooter-auth-browser-poll-interval`: seconds between looks at the
  browser profiles during a sign-in.
- `scooter-list-min-title-width`: the narrowest Title column.
- `scooter-kanban-lane-limit`: cards a stage shows before `+`;
  `scooter-kanban-fold-last-stage` folds each board's last stage;
  `scooter-kanban-display-action` places a card's chat.
- `scooter-session-recent-decisions`: answered requests `scooter-session`
  lists; `scooter-grants-tail-events`: latest events searched for waiting
  cards (the server caps it at 2000).

### Synced with Scooter

scooter-mode was last synced against Scooter v1.6.0 plus main up to
[2469e13](https://github.com/chadac-me/scooter/commit/2469e131067c93e9ae2c5cd5498d451f9d9d202c)
(2026-12-15; `scooter-version-synced`, `scooter-version-synced-commit`).
Left out on purpose, being web-only: themes (#1514, #1364), resizing the
card panel (#1444) and marimo's Agent panel (#1375). The next sync starts
from that commit.

## The `scooter` binary

`scooter acp` (the ACP agent agent-shell talks to) and `scooter tunnel` (the
Tramp ProxyCommand) live in
[scooter-cli](https://github.com/chadac-me/scooter-cli), with their
docs and releases. When `scooter` isn't on `PATH`, `scooter-install` downloads
the release named by `scooter-install-version` and checks its `SHA256SUMS`.

This fork's Emacs side (session list and resume, the model picker, images,
pushes and steering, kanban) needs the bridge from
[dscrawford/scooter-cli](https://github.com/dscrawford/scooter-cli) branch
`feat/scooter-mode-bridge`; this flake builds `scooter` from it. Releases
of chadac-me/scooter-cli, which `scooter-install` (`C-c s s I`) downloads,
lack those features. Scooter's own ACP endpoint (`/c/<id>/_scooter/acp`)
is made for an editor panel inside the web UI (one conversation, cookie
sign-in, no images or model option), so the bridge keeps translating AG-UI
and REST itself.
