# Components

The shared views of the design system: buttons, cards, rows, badges, meters and tables. A screen
puts them together; a component holds no daemon type.

## What is here

| Files | Content |
|---|---|
| `AviaryButtons`, `IconButton`, `ToggleButton`, `AviaryToggle`, `AviaryField` | Buttons, switch, fields |
| `PillTabBar`, `FilterChips` | Tabs and filters: one thing chosen among a few |
| `SectionCard`, `RowCard`, `NoticeCard`, `StatTile`, `Toast` | Cards, the band of numbers, notices |
| `PageLayout`, `PageTitleRow` | The frame of a page |
| `PageStates` | First use, loading, failed, no permission, offline, nothing found, steps, results |
| `RunRow`, `RunRowText`, `RunTitle`, `SidebarRow` | Run and sidebar rows |
| `StateBadge`, `StatusPill`, `RunStateIcon`, `ChangeStatusChip` | State marks |
| `LineIcon` | A line icon in a box of 16 pt |
| `ImageStatusBadge`, `OriginBadge`, `TypeBadge`, `ModelCostMark` | Labels |
| `PostureSentence`, `EnvironmentGroup`, `CoverageStrip` | How a run is set up |
| `SessionPanel`, `SessionSettingsPanel`, `ContextMeter`, `EffortBar` | The session panel |
| `TimelineRow`, `SwimlaneStrip`, `EventDetailWindow`, `NetworkTable`, `WorldMapView` | Events |
| `KeyValueTable`, `JSONText` | Data views |
| `RavenMark`, `ComponentSupport`, `CardSupport`, `ComponentText` | Mark, helpers |
| `ClosedValue` | A closed setting: its value and who closed it, with no control |

All files end in `.swift`.

## How to use it

Import `AviaryDesignSystem` and place the view in a screen. The render tests in
`apps/Aviary/Tests/AviaryAppTests` show working calls.

## Depends on / used by

SwiftUI and the tokens in [`..`](../README.md). Used by the screens in `apps/Aviary/Features`.

## Rules here

- Text that may come from a guest or a file is shown as plain text.
- Colours and type styles come from the tokens.
- Only the one main action of a view is filled (`.primaryPill`). What is chosen stands on `chosen` with
  semibold text; ticks, switches and progress are in `mark`.
- A thing in a list that takes the keyboard draws its ring with `cardFocusRing`, not one of its own.
- A chart has at most four colours. `MeterParts` gives one to each of the three largest parts and the
  fourth to the rest.

- The state of a run is `RunStateIcon` with its word beside it, `RunStateLine` for the second line of a
  row, or `StatusPill`. All take the icon from `RunState.symbol`.
- A place or a thing has one icon everywhere: `Tokens.Icons.Thing`. A new thing gets a case there.
- A state has one outlined icon everywhere: `Tokens.Icons.State`. No filled icon stands for a state.
- An empty page is `TabEmptyState` with a title, one sentence and at most one action.
- A value nobody knows yet is quiet (`isKnown: false`) or is left out. It is never a zero.
- A disabled `.primaryPill` is a quiet plate. `.destructivePill` has its colour in the word only.
- `PillTabBar` leaves out its icons before it leaves out a word.
- A card's head is `CardHead` (`SectionCard` has it): 15 pt, 32 pt high with or without a button.
- A switch in a card or a panel is a row: `.toggleStyle(.aviaryRow)`. Only filters use `.aviary`.
- Every badge has the shape of `badgeFrame`. The name of an agent is plain text, not a badge.
- Marks on a lane that would touch become one mark with a number (`SwimlaneCluster`); a click shows their
  time larger where the caller can (`onOpenCluster`).

## Tests

```sh
swift test --filter AviaryDesignSystemTests
```
