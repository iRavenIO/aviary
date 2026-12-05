# Design refresh plan: one family with Preen

Status: proposal for the owner (5 December 2026). Nothing is built yet.

Owner's answer (5 December 2026): the refresh comes before waves 15 and 16, but it does not
start yet. He first tests the current build and looks at the faults. If all is well, the
refresh is built next. Points 1, 2 and 4 of section 5 are still open.

The owner asked that Aviary and Preen look like two products of one company, that Aviary looks
modern, and that Aviary keeps every ability it has, such as the panels that open and close.

## 1. What the review found

Read: Preen's newest UI (`PreenUI/Theme.swift`, `Components.swift`, `RootView.swift`,
`docs/design/2026-12-05-page-standard.md`) and Aviary's design system (`Tokens.swift`, 39
components, 205 render images of all pages and tabs).

**The colours are already the same.** Preen's theme took Aviary's set: the ground `#14151F`,
the card `#1D202E`, the violet accent `#6335C4`, the text and status colours, light and dark.
So the gap is not colour. It is form:

| Part | Preen | Aviary today |
|---|---|---|
| Sidebar | Translucent material with a violet tint, the raven and the name, groups with small headers, a coloured rounded tile per row, rows 32 pt, a selection that slides | Flat colour, one-colour line symbols, rows 28 pt, a group "COMING SOON" |
| Ground | A soft violet glow behind the page | Flat |
| Page top | A large rounded title (26 pt) with one line under it, actions at the top right | A 17 pt title |
| Cards | Radius 16, a light top edge, rows of radius 10 inside | Radius 10, flat |
| Buttons | Pills; the main action carries the violet gradient; chips for small choices | Square-ish buttons, text links |
| Figures | Rounded bold numbers | Plain semibold numbers |
| Page states | One shared start view, one shared loading view, then content | Each page has its own empty and loading look |
| Motion | Short rise-in, sliding selection, stands still with Reduce Motion | Almost none |

Aviary is denser than Preen and must stay so: a trace with thousands of rows, tables, a
terminal and a diff do not fit Preen's large rows. The plan takes Preen's frame and keeps
Aviary's density inside it.

## 2. The rule

**The frame is the family, the content is the product.**

- Frame (same as Preen): sidebar, ground, page top, cards, buttons, chips, toggles, dialogs,
  empty and loading states, motion, the raven.
- Content (Aviary's own): timeline rows, swimlanes, tables, badges, the terminal, the diff,
  the context meter. They keep their sizes and colours. Only their container changes.

## 3. What changes, part by part

### 3.1 Tokens (the cheap part, done first)

- Radius: card 10 to 16, pill and tab pill 8 to full capsule, row and field 10, badge stays 5.
- Type: new styles `pageTitle` (26, semibold, rounded) and `pageSubtitle` (13, secondary);
  `metric` becomes rounded bold. Body, caption, mono and badge stay.
- New colours, with Preen's values: `glow`, `edge`, `sidebarTint`, `rowHover`, `selection`,
  and a set of 12 category tints (pink, orange, blue, sky, teal, indigo, violet, slate and
  so on). Tints mean a category only, never a status.
- Spacing: content padding 20 to 24; card gap 12 to 16. Row heights of the content stay.
- Motion tokens: 0.18 s for hover and selection, 0.3 s for rise-in, none with Reduce Motion.

### 3.2 Sidebar

- Material with the violet tint, the raven and "Aviary" at the top as in Preen.
- Groups with small headers, each row with a coloured tile:
  - WORK: Dashboard (violet), Runs (green, with the count of active runs), Review (orange)
  - ENVIRONMENT: Images (blue), Gateway (teal), Timeline (indigo)
  - at the bottom: Settings (slate) and the state of the background service
- "Coming soon" is no longer a group. A page that is not ready shows a small "Soon" chip
  in its row.
- Rows 32 pt, the selection slides between rows.
- The sidebar still closes and opens. New: closed, it stays as a rail of tiles only (48 pt)
  instead of vanishing, so the pages stay one click away. Same shortcut as today.

### 3.3 Page frame

- Every page: the large title and one line at the top left, actions as pills at the top right.
- The glow sits behind the page top only, so tables and the trace keep a calm ground.
- One shared empty view and one shared loading view (Preen's page standard), with Aviary's
  tile and the round main button where a page has one clear action ("Build the base image",
  "Start a run").

### 3.4 Pages and tabs

| Page | Change |
|---|---|
| Dashboard | Stat tiles with a coloured tile icon and rounded figures; the run table inside a card with rows that light up on hover; the preview notice as Preen's banner; "Start a run" as a card with a copy pill |
| Runs, list column | Row cards with the status square, the agent badge and the title; the column still closes |
| Runs, header | The run title large, the posture strip as chips, actions (Pause, Stop, Review) as pills |
| Runs, tabs (Timeline, Trace, Terminal, Network, Changes, Context, Memory, Settings) | The pill tab bar becomes Preen's segmented group. The content of each tab keeps its density. Trace rows, swimlanes and the terminal are not restyled, only framed |
| Runs, Network tab | The world map and the host rows as in Preen's Network page (same map look, same row and toggle) so the two apps match exactly where they show the same thing |
| Runs, Context tab | The meter becomes Preen's segmented bar with a legend (as on Preen's Memory page); suggestions as row cards with a pill action |
| Runs, session panel (right) and shells (bottom) | Same open and close as today; the panels become cards with radius 16; the toggles in the bar become chip buttons |
| Images | Each image as a row card with a status chip; the build as the shared loading view with the log under it |
| Review | The file list as row cards; Apply as the main pill, Discard as the destructive pill; the diff unchanged |
| Settings | Groups as cards; switches as Preen's capsule toggle; credentials as row cards with a state chip |
| Setup window | Preen's first-launch look: the raven, one step per card, the round main button |
| Menu bar | The same panel as Preen's: the raven at the top, row cards, pills |

### 3.5 What stays as it is

All shortcuts, all panels that open and close (sidebar, run list, session panel, shells),
the window sizes, light and dark, the status and agent colours, the badge words, every
accessibility label, and the contrast rule of 4.5 to 1. No text of the app changes except
the group headers of the sidebar.

## 4. Build order

Each stage ends with new render images in light and dark, compared with the old ones.

| Stage | What | Size |
|---|---|---|
| D1 | Tokens, colour assets, text styles, the token tests | 1 small task |
| D2 | Shared components: page top, card, row card, pill and chip buttons, segmented group, toggle, banner, empty and loading views, coloured tile | 2 tasks |
| D3 | Sidebar with groups, tiles and the rail; the shell's panel bar | 1 task |
| D4 | Dashboard, Images, Settings, Setup, menu bar | 2 tasks |
| D5 | Runs: list, header, tab bar, Network, Context, panels | 2 tasks |
| D6 | Review, and one pass over all render images for leftovers | 1 task |

About 9 builder tasks and one review, an estimate of 600,000 to 800,000 tokens and 60 to 90
minutes of agent time. D1 and D2 change most of the look by themselves, because every page
reads the tokens and the shared components.

The specification fixes several of today's values (sections 4.1 to 4.5, 5.1), so the change
needs an amendment in `docs/v1-amendments.md`. It is written with D1.

## 5. Open points for the owner

1. The sidebar groups and the names WORK and ENVIRONMENT (3.2).
2. The closed sidebar as a rail of tiles, or fully hidden as today.
3. Start the refresh now, before waves 15 and 16, or after them.
4. One shared Swift package for the frame of both apps later, or two copies kept in step by
   hand. The plan assumes two copies for now; a shared package is a separate decision.
