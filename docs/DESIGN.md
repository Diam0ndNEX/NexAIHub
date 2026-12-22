# Design: NexCore 4.0

The idea: dark basalt with one glowing colour. Stone surfaces are flat and
quiet; the accent marks what is alive or what to press. If two things glow,
one of them is wrong.

## Tokens (`DesignSystem/Theme.swift`)

- `canvas`, `surface` (cards), `raised` (controls on cards), `cardStroke`, each
  with a dark and a light value. Never hard-code a colour in a screen.
- `accent`: Ember (default), Ice, Moss, Iris. Text on it is `onAccent`.
- `success`, `warning`, `danger`. `Theme.color(for:)` maps a service state or a
  bridge level to its colour. Colour never stands alone: there is always a word.
- `V4Tests.testAccentContrast` keeps every pair at 4.5:1 or better.
- Type: wide letters (`NexFont.hero/heading/number`) for headings and numbers,
  the system font for the rest, all from text styles so Dynamic Type works.
- Glass (`nexFloating`) only for what floats above the content: composer,
  terminal input, toasts. Liquid Glass on iOS 26, a material before.

## Structure

- Five tabs: Home (state + start everything), Control (services, laptop,
  power), Monitor (numbers), Run (commands, schedules, terminal), Chat.
  Settings and search are in every toolbar. More than five tabs put the rest
  behind "More" on iPhone, which is what happened in 3.0.
- `Page` = one column on iPhone, two on iPad. `nexCard()` = a card,
  `CardHeader` = its title.
- One primary button per card at most. Stopping things is never primary.
- Destructive actions: confirmation that says what is lost, plus
  `BiometricGate.allow` for the risky ones.
- Every screen has a loading, empty, error and offline state (`OfflineCard`).

## Words

Plain and short. Buttons say what happens ("Restart", "Send to laptop").
Errors say what to do next. No internal names, no apologies.
