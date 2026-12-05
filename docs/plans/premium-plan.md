# Premium plan: the owner's nine points of 5 December 2026

Status: plan, written after the owner's first test of the stage 4 build. Phase A starts at
once under the standing go-ahead. This plan replaces the order "design refresh, then waves 15
and 16": it holds all three and what the test found.

## 1. What the owner asked for

| # | Point | Phase |
|---|---|---|
| 1 | Build the design refresh (one family with Preen). Every action shows a loading state, in the app and in the terminal. The app must feel like a premium product | B |
| 2 | Sign-in in the app: after the token is found the page still shows the terminal, a "Store" button, a "Secret" field and two "Save" and "Cancel" pairs. It confuses. After success it must close and say so | A |
| 3 | The base image was built before Aviary knew which agent he uses. Ask for the agent first; build the image for that agent | A (ask), E (image per agent) |
| 4 | Choices in the terminal by arrow keys, not by typing 1, 2, 3. And the way "use the Claude Code sign-in this Mac already has" must come back | A |
| 5 | `aviary sign-in`, way 2, prints "Running: claude setup-token" and hangs | A |
| 6 | The CLI does not feel premium. He names `charmbracelet/huh` and `spf13/cobra` as examples of the feel (no rewrite) and asks for completion, and for a modern terminal app when `aviary` is opened | D |
| 7 | Timeline: one page for all agents, with each agent's name on the rows and the use of all of them together. A Network page of the same kind for all agents. Gateway: explain it, take it off the sidebar. Review: like a merge request in GitLab, across all agents, with no agent running | C |
| 8 | Add Codex | F |
| 9 | Golden images per project and agent, made in a terminal, with versions and tags, `aviary run` by tag | E |

## 2. Rulings

Decided by the managing session under the standing go-ahead. The owner can change any of them
before its phase starts.

- **G1 Order.** A (faults of his test), B (look), C (pages), D (CLI), E (images), F (Codex).
  A first: it is small and he hit it today. B before C, so the new pages are built once, in
  the new look. E before F, because Codex needs its own base image.
- **G2 The sidebar after B and C.** WORK: Dashboard, Runs, Review. ALL AGENTS: Activity,
  Network. ENVIRONMENT: Images. At the bottom: Settings and the state of the service.
  "Timeline" is renamed "Activity" (the run's own tab keeps the name Timeline). Gateway
  leaves the sidebar. Closed, the sidebar is a rail of tiles. This settles points 1 and 2 of
  `docs/plans/design-refresh-plan.md`, section 5. Point 4: two copies of the frame, no shared
  package yet.
- **G3 What the gateway is.** The owner's answer (5 December 2026): the gateway itself is
  not removed; only its page leaves, because the page has nothing to show. The gateway is the proxy on the Mac that all traffic of every
  VM passes. It applies the network rules, records each request, and puts the real credential
  in place of the placeholder the VM holds. It has no page of its own after this plan: what
  it saw is the Network page, its rules are in Settings.
- **G4 The CLI stays Swift.** The owner's answer (5 December 2026): `huh` and `cobra` were
  examples of the feel he wants, not a request to rewrite. So there is no Go front and no
  second program. The Swift CLI of today gets the premium face itself: arrow-key choices and
  forms, spinners and step bars, styled tables, shell completion, and a full-screen home when
  `aviary` is run with no words. Completion comes from `swift-argument-parser`
  (`--generate-completion-script`), which the CLI already uses. The terminal drawing is one
  small module in `cli/aviary` (the picker of A2 is its first part); a Swift terminal library
  is taken only if it is maintained, small, and adds no network or build step. Colour and
  motion only at a terminal, plain text when piped, `NO_COLOR` respected.
- **G5 Sign-in from this Mac.** A third way for Claude Code: "Use the Claude Code sign-in of
  this Mac". Checked on 5 December 2026 with the owner's leave (shape only, no value shown):
  Claude Code keeps one Keychain item, service `Claude Code-credentials`, a JSON object whose
  `claudeAiOauth` holds `accessToken` (prefix `sk-ant-oat01-`), `refreshToken`, `expiresAt`
  and `scopes`. The access token lives for hours, not months (0.8 hours were left at the
  check), and Claude Code renews it and rewrites the item. So a copy taken once stops
  working the same day. The way is therefore a link, not a copy:
  - Aviary stores no secret for this way, only the fact that the way is chosen.
  - The daemon reads `accessToken` and `expiresAt` from the item when a run starts and again
    when the token it holds is within five minutes of its end or the upstream answers 401.
    It holds the token in memory only.
  - Aviary never reads or uses `refreshToken`: using it would change Claude Code's own
    sign-in on the Mac.
  - An expired token that Claude Code has not renewed: the run says "Open Claude Code on this
    Mac once, then try again", and the way's row says the same.
  - The VM still holds only the placeholder (MC-4 holds).
  - Open, for the owner's test: how often macOS asks for leave to read the item, since Claude
    Code rewrites it. If it asks at every renewal the way is not usable and is left out.
  This is an amendment (a credential kind without a stored secret), boundary builders and an
  independent review.
- **G6 Images per agent.** A base image belongs to one agent. Setup asks "Which agent do you
  use?" before it builds anything. A run of an agent with no base image builds that one.
- **G7 Golden images.** A golden image belongs to a project path and an agent. It is made
  from that agent's base image in a build VM with the project mounted and a terminal in a
  window; "Create golden image" saves the disk without the project copy. Versions count up
  (`v0.0.1`; "Edit" opens the newest and saves `v0.0.2`; "New" starts again from the base and
  raises the minor number). A golden image has one tag the person can edit (`frontend`,
  `backend`). A run in that path with that agent takes the newest golden image; `aviary run
  --image-tag <tag>` picks one. The Images page lists agent, project, tag, version, size and
  date, with Edit, New, Rename tag and Delete. This changes ADR 0006: amendment, boundary
  builders, independent review.
- **G8 Codex.** By `docs/adding-an-agent.md` and ruling R1: a definition file, sign-in ways
  (API key; ChatGPT sign-in if a token can be read without the VM seeing it), the network
  rules, a decoder for the OpenAI Responses API in `av-proxy`, the model list, the base
  image. A real run needs a real key: Vault first; if it is not there the step goes to the
  owner's test plan.
- **G9 Loading.** One rule for both faces: an action that takes longer than 300 ms shows what
  it is doing (a spinner with one sentence, or a bar with steps when the steps are known),
  and ends with one line that says what happened. No silent wait, no leftover controls after
  success.
- **G10 Usage.** The weekly usage is 60%, the mark 70%, the reset 11 December. A and most of
  B fit under the mark. At the mark the work stops as the rules say, unless the owner raises
  the mark for this plan.

- **G11 The owner's second look (5 December 2026).** Kept as they are: the rows of the
  Timeline and the list of the Network tab. Changed in phase B:
  - The map of the Network tab is Preen's map, with its style and its motion.
  - The Terminal tab: the terminal fills its tab in one framed card; no loose strip around it.
  - Every field has a border and a focus ring; no bare field on the ground colour (Settings
    tab, session panel, "Allow host").
  - The session panel shows nothing that the Settings tab already holds, or shows it as a
    closed group. Always in view at the top: the model, the context use and the effort.
  - Effort is a level bar of steps, green at the low end, blue at the normal step, red at
    the high end.
  - The model row carries a cost mark (a colour and a factor such as 2x or 10x against the
    agent's cheapest model) when the agent's definition or API gives prices; no mark when it
    does not.
- **G12 Faults of the second look.** A6: "The Mac's copy changed after this run started" is
  written again every few seconds; it becomes one row that is updated, and build output is
  not counted. A7: "Remote managed settings failed to load (403)" is a call of Claude Code
  with no rule; it waits for the rule `anthropic-account` (amendment B13).

## 3. Phases

Each task is one package and about five files. A phase ends with its package tests, one full
gate, new render images where the app changed, the test plan section, and a report.

### Phase A: the faults of the test (about 5 tasks, 300,000 tokens)

| Task | What |
|---|---|
| A1 | `aviary sign-in` hangs after "Running: claude setup-token": find the cause (the child's terminal), fix, test with a fake command that needs a terminal |
| A2 | CLI choices by arrow keys with a highlighted row (the first part of the terminal module of D). Enter picks, Esc leaves; numbers still work; no terminal: the plain list of today |
| A3 | App sign-in: one flow. "Sign in" runs the command; when a token is found it is stored at once, the terminal closes, and the row reads "Signed in with Claude subscription" with "Sign out". "Paste a token instead" is a link that opens the one field. No second pair of buttons |
| A4 | The way "Use the Claude Code sign-in of this Mac" (G5) as a link to Claude Code's Keychain item: A4a the amendment and the daemon's reader with its refresh rule, A4b the way in the definition, the app and the CLI, A4c review and the owner's test of the macOS prompt |
| A6 | The request schema follows Claude Code 2.1 (`context_management`; amendment C52), done 5 December. The notice of changed files on the Mac as one row (G12) |
| A5 | Setup asks for the agent first (G6, the question only; one agent today, so the choice is shown and stored). Gateway and the "Coming soon" group leave the sidebar |

### Phase B: the look (9 tasks, 600,000 to 800,000 tokens)

Stages D1 to D6 of `docs/plans/design-refresh-plan.md`, with the sidebar of G2, and added:

| Task | What |
|---|---|
| B+1 | One loading view and one progress view in the design system (G9), used by image build, run start, sign-in, apply, delete |
| B+2 | A pass over every action of the app for G9: no button without a busy state and an end line |
| B+3 | The run detail of G11: the Terminal tab's frame, fields with borders, the session panel with model, context use and the effort bar on top and the rest in closed groups, the cost mark of the model, Preen's map |

### Phase C: pages for all agents (6 tasks, about 500,000 tokens)

| Task | What |
|---|---|
| C1 | Daemon: one query over the events of all runs (time range, agent, project, kind), with paging; totals of tokens, cost, requests per agent |
| C2 | Activity page: totals per agent at the top (tiles), one list of all runs' steps below with the agent badge and the project on every row; filters by agent, project and time |
| C3 | Network page: the map and the host rows of the run's Network tab, for all runs; a column for the agent; allowed and blocked; a link to the rules in Settings |
| C4 | Review page as a list of merge requests: one row per finished run with changes, grouped by project, with the agent badge, files and lines changed, state (Open, Applied, Discarded) |
| C5 | Review window as a merge request: file tree at the left, the diff, "Viewed" per file, accept or leave out a file, then "Approve and apply". No VM starts for it |
| C6 | The same lists in the CLI (`aviary activity`, `aviary network`, `aviary review`) |

### Phase D: the CLI (6 tasks, about 400,000 tokens)

| Task | What |
|---|---|
| D1 | The terminal module: styles, colour rule, spinner, step bar, table; tests of the plain form when piped |
| D2 | Completion for zsh, bash and fish, installed by `make install-preview`; live values (run ids, image tags, setting keys) |
| D3 | Forms with arrow keys: sign-in, the agent choice, settings, confirm of delete |
| D4 | Loading and results (G9) in every command that waits: image build, run start, sign-in, apply, delete |
| D5 | `aviary` with no words: a full-screen home (runs with state, images, sign-in state; Enter attaches, keys for stop, review, new run) |
| D6 | Tests: golden text of the styled and the plain output; the CLI reference kept in step |

### Phase E: images (8 tasks, about 900,000 tokens)

| Task | What |
|---|---|
| E1 | Amendment to ADR 0006 and the plan rulings (G6, G7) |
| E2 | Base image per agent: the store's key gains the agent; migration of the one image of today |
| E3 | Golden store: project path, agent, version, tag; list, delete, rename tag |
| E4 | Build session: a build VM from the base (or from the newest golden for Edit), the project mounted, a terminal; "Create" seals the disk without the project copy |
| E5 | Run start picks the image: tag given, else the newest golden of path and agent, else the base |
| E6 | App: the Images page (base and golden, per agent) and the modal with the terminal and "Create golden image"; the run's Settings tab gets "Golden image for this project" |
| E7 | CLI: `aviary image golden new|edit|list|tag|delete`, `aviary run --image-tag` |
| E8 | Independent review of the boundary parts, and the fixes |

### Phase F: Codex (7 tasks, about 800,000 tokens)

| Task | What |
|---|---|
| F1 | The facts, checked: install, sign-in, endpoints, the request shape, the model list |
| F2 | The definition file and the hard-wired places R1 still names |
| F3 | Sign-in ways and network rules |
| F4 | The decoder in `av-proxy` for the trace contract |
| F5 | The base image of Codex (E2) |
| F6 | App and CLI: the agent choice in Setup, Runs, Settings |
| F7 | Review, and a real run if a key is in Vault |

### Phase G: graphic faults of the owner's test (after phase F)

The owner's order of 5 December 2026, from his test of phases A to C: after phase F one more
phase that looks for graphic faults of this kind and fixes them. His points:

| Task | What |
|---|---|
| G-1 | The session panel at the right of a run changes its width with the length of the model's name. Its width is fixed; a long name is cut with an ellipsis |
| G-2 | Model names are short: the name and the version ("Haiku 4.5"), not the full id |
| G-3 | When one part grows, the page must not break: the Context tab and the panel run under each other in his picture. Every page is checked at narrow and wide widths and with long values |
| G-4 | The model list of the Settings tab is the same list as the session panel's, which is the fuller and the right one. One source for both |
| G-5 | The open sidebar has another colour than the rest of the window and does not fit the project's look |
| G-6 | A pass over every page for faults of the same kind: clipped text, overlap, a control that moves when a value changes, colours outside the tokens |
| G-7 | Resume of an interrupted run adds a second row to the run list and the old row stays. This is amendment C30 as built (a resume is a new run with `resumeOf`). The owner expects the same session to go on. The list shows one row per chain of resumes: the newest run, with the earlier ones reachable from it; the stored runs do not change. An amendment records it |

Done earlier, from the same test: the build log scrolls inside its card.

## 4. What the owner tests after each phase

`docs/owner-test-plan.md` gets one section per phase. After A: sign in again by each way, in
the app and in the terminal. After B: every page in light and dark. After C: two runs of
different projects, then Activity, Network and one review to the end. After D: completion,
the home screen, a run from it. After E: a golden image made, edited, tagged, run by tag,
deleted. After F: a Codex run beside a Claude Code run.
