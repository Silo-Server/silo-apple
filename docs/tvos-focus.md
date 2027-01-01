# tvOS Focus Guidance

This note documents the focus rules we want future tvOS navigation work to
follow in the Silo Apple client. The short version: every interactive zone
needs exactly one focus owner. Let the tvOS focus engine own movement through a
stable graph of focusable controls, or build one custom focusable composite
control. Do not mix the two models.

## Focus Models

Use one of these patterns for a given control.

### Native Focus Graph

Use this for ordinary rows, grids, button groups, sheets, and menus where each
actionable item can be a real focus target.

- Render stable `Button`, `NavigationLink`, or `.focusable(true)` items.
  Every actionable element must be reachable by directional movement alone;
  tvOS has no Tab-key or pointer fallback.
- Use `.focusSection()` on a container so directional movement can enter it
  and land on its nearest focusable child, for example a sidebar column that
  does not line up with the grid beside it.
- Use `.focusScope(namespace)` together with `prefersDefaultFocus(in:)` and
  `resetFocus(in:)` to define where default focus lands inside that scope.
  `focusScope` does not affect directional movement; `focusSection` does.
- Use `@FocusState`, `prefersDefaultFocus`, `defaultFocus`, or `resetFocus` to
  seed or restore focus, not to fight the focus engine on every move.
  `defaultFocus` is evaluated when the view first appears and on automatic
  focus-state updates, not on user-driven moves, unless you pass
  `priority: .userInitiated`.
- When the user leaves a row and comes back to it, focus returns to the
  control they left. Store the last focused value and pass it to
  `defaultFocus(_:_:priority: .userInitiated)` on the row's focus section,
  as `TVEpisodeRail` and `TVDetailActionRow` do. Without it, entry picks the
  control geometrically nearest to the one below. When the remembered control
  is gone or disabled, name a fallback that can take focus:
  `TVDetailActionRow` uses Play when Start Over has disappeared or a playback
  selector is disabled while an episode's versions load.
- Do not move focus programmatically in response to app state unless the
  focused item disappeared. Apple's Human Interface Guidelines say to avoid
  changing focus without the user's interaction; the one exception is moving
  focus to a neighbour when the focused item is removed.
- Rely on the system focus effect. Use `.focusEffectDisabled()` only when the
  control draws its own focus appearance, and keep that appearance visually
  consistent with the platform (scale, lift, highlight).
- Keep the focused subtree mounted and structurally stable while moving focus.
- A row or grid that binds its cards to one `@FocusState` runs its body on
  every move. Wrap each card in `TVFocusContent`, as `MediaRow` does, so only
  the cards losing and gaining focus are rebuilt.
  Pass it everything else the card reads from the row.
- Attach `onMoveCommand` only at intentional boundaries, and never as the only
  route across one. A Siri Remote touch-surface swipe that finds no native
  target does not fire it, so a boundary that depends on it ignores swipes. Do not intercept normal in-zone movement.
- Move focus geometry with layout (`padding`, `frame`, alignment), not
  `.offset`, because tvOS resolves focus from layout frames.
- Focus can only reach views that are loaded. A `LazyHStack` unloads cards
  outside its scroll view's bounds, so a row that pins the focused card to its
  leading edge must extend the scroll view one card past the visible edge
  (and mask the overflow) or the previous card is unreachable.
- A vertical feed in a lazy stack, like `TVSkylineSectionFeed`, can't keep
  the rows above loaded through a quick run of Up presses: loading follows the
  scroll animation, which falls behind presses about 230 ms apart. An Up from
  a row below the first can then reach the top bar. As an exception to the
  rule against moving focus after a native move, the page publishes
  `TVPageFocusBelowFirstRowKey`, and the shell hands such an arrival back to
  the page's first row. A non-lazy stack keeps the rows above loaded too, but
  every scroll frame then updates every row, which made navigation noticeably
  slower on older Apple TVs.

- Rows that come in above the one with focus push it down, and neither focus
  nor the scroll position follows. Hold the focused row where it is, as
  `TVSkylineSectionFeed.keepFocusedRow` does when a Live TV row reaches Home
  late. Only a page the viewer has just opened and not touched starts over on
  its new first card.
  Pass `holdsRows` to `TVMenuEntryScroll` on such a page: without it, tvOS 26
  can stop beside the held row or unload it, and focus goes to another card.
  It needs `.scrollTargetLayout()` on the stack of rows and a `String` for each
  `.id`. The scroll view then holds its top row by itself, also while the menu
  has focus, so scroll back to the top when a new row should show there.

Good local examples:

- `TVCatalogGrid` (see "The Card Grid")
- `TVLibraryCollectionsView`
- `TVRootDropdown`
- `TVProfileDropdown`
- `TVEpisodeRail` (Series carousel: native cards pinned to the leading edge)

### Composite Focus Control

Use this when the visual control is one logical selector even though it renders
multiple highlighted rows or columns. A cascading selector is the main example.

- Make one container the real focus target with `.focusable(true)` and a single
  `@FocusState`. On tvOS the default `interactions` set already includes
  `.activate`, so `.focusable(true)` and
  `.focusable(true, interactions: .activate)` behave the same; use the
  explicit form only if the view is shared with macOS or iOS.
- Render rows as passive labels; do not make them `Button`s and do not attach
  per-row `.focused(...)` bindings.
- Store the highlighted row/column in ordinary `@State`.
- Handle all D-pad movement for the composite with one `onMoveCommand`.
  The focus engine resolves the move first. If a focusable lies beyond the
  composite on an axis it owns, even diagonally or off screen, focus can
  leave before the handler runs, especially on touch-surface swipes, and a
  swipe can end with a stray orthogonal command. Prefer a native focus graph
  for anything the focus engine can drive, such as a row of cards.
- Commit the highlighted selection on Select, usually with `onTapGesture` on
  the focused container. Use `onExitCommand` for Menu/Back and
  `onPlayPauseCommand` for Play/Pause. Do not use `onKeyPress` for the Siri
  Remote; Apple documents it as hardware-keyboard input only.
- Add useful accessibility labels and button/selected traits to the composite
  or its rendered labels so VoiceOver still describes the action.

Good local example:

- `TVCascadeSelector`

## Do Not Mix Models

The broken pattern is a hybrid control:

- row `Button`s participate in native focus,
- the same rows also use `@FocusState`,
- a parent or window-level handler manually changes that focus in response to
  directional presses.

That gives the same physical remote press to multiple owners. The symptom is a
single D-pad press producing multiple focus writes, such as:

```text
cascade.move/right library(1)
cascade.focus -> section(1, recommended)
cascade.focus -> section(1, browse)
cascade.focus -> nil
bar.focusedItem -> Calendar
```

When this happens, stop adding press interceptors. Decide which focus model the
control should use, then remove the other one.

## Menus and Overlays

Anything that opens over a page and takes focus gets its own view controller.
Two helpers do this, and nothing else should:

- `tvCardMenu` is the long-press menu on a card, episode or tab.
  `TVCircleMenuButton` opens the same menu from a detail page pill.
- `tvFocusCover` shows a picker, confirmation or panel.

While one is up, the focus engine only looks inside it. When it closes, the
engine puts focus back on the exact control that opened it, a frame later. So:

- Don't write focus on close. No `@FocusState` write, `resetFocus`, `yield`
  or delay. If you need one, the overlay is in the wrong place.
- Don't disable the page underneath. That throws focus off the control you
  want it back on, and rebuilds the whole page twice.
- Don't use `.contextMenu` or `Menu`. The system closes them with an animation
  of about a second, and nothing on screen is focused until it ends.
- An overlay belongs to its page. `tvFocusCover` hides it while something else
  is on top, such as a page opened from a link or a system dialog, and shows it
  again afterwards.
- Don't use `fullScreenCover` for a small overlay. Menu closes it through the
  same slow animation. It is fine for a full screen that slides in, such as
  the player.
- Don't hide the opener with `opacity(0)`. tvOS takes focus off a fully clear
  view at once, so the engine forgets where to return. Use a faint opacity.
- Keep the control that opened the menu drawn as focused until focus is back.
  The button and its style read `isTVMenuOpen` for this. A caption or shadow
  outside the button uses `tvCardMenu(isOpen:)`.
- Keep `tvCardMenu` attached when there are no actions yet. Adding it later
  gives a focused card a new identity, and the card loses focus.

Dialogs opened from a player menu use `playerDialogCover`, the same cover placed
where the menu sits.

## Busy Controls

Never disable the control the viewer just pressed. tvOS moves focus off a
disabled control at once and doesn't bring it back. Use `disabledWhileBusy`,
which only dims on Apple TV, and have the action ignore a repeat press.

## Every Page Needs a Focus Owner

A page that renders no focusable view leaves the focus engine with nothing
focused. The remote stops responding, and Menu/Back never reaches the shell's
`onExitCommand` either, because exit commands travel up the *focused* responder
chain. The page reads as hard-frozen and force quit is the only way out. The
top bar cannot reliably save it: the shell disables the bar while it hands
focus to content, and a page that cannot take focus leaves nothing focused
during that window.

Empty states, error states, and loading skeletons are the usual offenders —
they are inert by nature, so it is easy to ship one that is the whole content
of a page. Apply `tvPageFocusOwner` to any placeholder that can be a page's
entire content. It makes the placeholder a real focus target, routes Up back to
the top menu, and seeds itself from the shell's content hand-down token.

While the player loads its first frame, a single `TVPressCaptureView` keeps
Play/Pause and Menu in the player's responder chain. Play/Pause toggles
whether the pending start should play. Select and the arrows act only on a
visible buffering prompt. The normal controls take over after startup.

Signed-out screens (setup, sign-in, the pairing panels) seed their first
focus with `marqueeTVSeedFocus`, because `defaultFocus` alone leaves a newly
shown screen with nothing focused. The seed waits for the startup splash to
lift and keeps asking for about two seconds while the previous screen lets go.
A screen still learning its default passes `isProvisional`, and focus placed
then follows the settled default unless the person has moved it: sign-in
adds "Continue as …" once discovery answers, which can take seconds on a first
connection.

Do not animate a navigation pop inside a stack that an auth-state change is
removing. A pop still running when the stack goes leaves the next screen
refusing every programmatic focus request until the person presses the remote.
`AppRouter.clearStack(before:)` empties the path without animation when the
state changes.

`TVFocusWatchdogModifier` is the backstop, not the fix. Its first repair re-arms
page content, which cannot land on a page with no focus target, so a repeated
outage at the root escalates to the top menu (`tvFocusRepairAction`).

## Settings Pane Navigation

Settings uses two native focus sections. Right from a category enters its
first available detail control, and Up/Down moves through controls in the
current pane. On focused choice rows, Left and Right taps, holds, and
deliberate horizontal swipes adjust the value directly. Disable the rail only
while adjusting a choice row so horizontal input stays in the row. Toggles,
action rows, and Select-only pickers (`App Language`, `Send Reports To`, and
`Crash Reports`, keeping existing default focus) keep Left exit back to the
selected category, including after scrolling or dismissing a modal.

Select opens the full list card on choice rows, including other language rows
and short segmented lists, except percentages and color swatches, which adjust
live with no picker. For resolution, maximum bitrate, live buffer, and audio
language, horizontal stepping starts from the displayed value, and
`Use Profile Setting` stays on the Select card only. During a hold, subtitle
font size, font family, position, and background style preview live locally
and save on release. Consent and destination rows require separate explicit
review through Select rather than directional preselection. Settings pickers
and confirmations typically use `tvFocusCover`, while diagnostics uses
`fullScreenCover`.

Give both pane entry targets `defaultFocus` with `.userInitiated` priority,
and let the outer focus scope keep the active pane as preferred owner for
entry. Do not downgrade the rail's selected-category target while the detail
pane owns focus, or Left can pick a different category by geometry. Remember
the rail's current control separately from the selected category so returning
from details restores the category even after focus was on Sign Out. Back from
a detail row restores the selected category, then exits Settings to Home. Back
from a page opened in Settings returns to the row that opened it.

## Top Menu Ownership

The bar stays focusable while the page owns focus, so Up from the page's first
row reaches it natively, whether the user clicks or swipes. The bar's
`defaultFocus` on the selected tab, at `.userInitiated` priority, makes that
entry land on the selected tab instead of the tab above the focused card. The
page is the shell focus scope's preferred default, so a repair after the
focused card disappears returns to the page, not the bar. The shell disables the
bar for a short window while it hands focus down to the page, so the
engine's repair from the resigning tab cannot land back in the bar. The pages'
first-row Up handlers remain as a fallback for that window. A native Down from
a tab is not a hand-down: focus has already landed on the page, so the shell
leaves the bar enabled and an immediate Up, a swipe included, returns to it.

The shell's body runs for every menu state change, and the page must not
re-render with it. `TVRootPage` is compared by the values the page is built
from, so a shell update that leaves them unchanged skips the page. Add any new
page input to that comparison. A page asks for the top menu through
`TVTopMenuFocusRelay`, not a closure over the shell: a page that skipped an
update would call an outdated copy of the shell.

Library Sort and Filter use `tvFocusCover`. The cover gives the panel its own
focus environment, with the grid and top bar behind it. Set the default focus
on the list inside the panel. Sort opens on the current
key. Filter opens on the first available facet and remembers the facet when
returning from its values. Check that Up from the top row stays in the
panel and Menu returns to the button that opened it.

A page that opens its own panel over its content, like the channel filter in the
Live guide, publishes `TVPagePanelOpenKey`, and the shell disables the bar
while the panel is open. The bar sits outside the page, so disabling the page's
own content does not stop Up from the panel's first row from reaching a tab.
Explicit bar claims, such as the focus watchdog's last-resort repair, lift that
lock until the panel closes. Only publish it for a panel that reliably claims
focus when it opens: with the bar disabled, a failed claim leaves nothing focused
until that last-resort repair, about ten seconds later.

The bar's own menus stay mounted when closed, so dwell-opening one does not
mount a new panel subtree. A closed menu is invisible but still covers the page, and
while it stays enabled the focus engine treats page controls under it as
covered and skips them. Disable a closed menu as well as hiding it.

The top menu has three conceptual states:

- `closed`: no panel is visible; focus belongs to content or the bar.
- `preview`: a dwell-open panel is visible and the bar still owns focus. The
  panel takes no input, but it is a native focus target, so Down from its tab
  reaches it by a click or a swipe; the host then enters it.
- `entered`: the user pressed Down or otherwise entered the panel; the panel
  owns focus and every other bar element is inert until the panel closes. The
  panel's own anchor can stay live (`isPanelAnchorLive`), so focus leaves the
  panel by moving straight to it.

Down from a library tab, For You, or the avatar always goes to that element's
menu, never to the page. The shell keeps the page out of reach of native focus
while bar focus rests on one of them (`isPageBehindMenu`), so before the preview
opens a Down click has no native target and the tab's move handler opens and
enters the menu. A swipe fires no move handler; it enters once the preview is
up. Home, Calendar, Live, and Search have no menu and Down goes to the page.
Turning off hit testing does not stop every control from holding focus, so page
placeholders and `ErrorView` also step aside on `isTVPageBehindMenu`.

Implementation details may use booleans, but the state machine above is the
contract. In entered mode, it should be impossible for the bar to accept focus
on another tab behind the panel. Treat `panelHasFocus` as telemetry from the
child panel, not as the source of truth for ownership. The durable ownership
signal is the host's "entered panel" state.

When closing a panel, choose the next owner explicitly:

- Up past the first row returns focus to the panel's bar anchor and leaves the
  panel showing as a preview. Menu/Back returns focus there and closes it.
  Both move focus first, while the panel and the anchor are live, and change
  the panel only once focus has landed (`leavePanelForAnchor`). Closing first
  left nothing focused: the engine picked a bar element itself (the selected
  tab, or Search) and the correction a frame later flashed. A dropdown's
  anchor stays live the whole time it is entered, so Up from its first row is
  a native move. The cascade is one composite focus item, and a live anchor
  above it would take every Up press, so its anchor goes live only for the
  return.
- A close that moves focus elsewhere (a row selection, a hand-down to the
  page) still closes at once. If it returns to the bar, the shell claims the
  bar and requests focus a turn later; the bar must not clear that claim when
  the panel reports losing focus.
- Down past the last row closes and hands focus to page content.
- Selecting a panel row closes, updates route/scope state, and then hands focus
  to the destination content.

## Selecting a Page from the Top Menu

Selecting Home, another tab, or a panel destination enters the page at its
first row or top control, including when reselecting the current page after
Menu/Back. Reset the vertical scroll position before forwarding the entry
focus request. A row feed also resets its first row to the first card.

Use `TVMenuEntryScroll` on the page's scroll view to reveal lazy entry controls
without animation. Forward focus after scroll geometry reports the top and
the entry row has had a layout pass. Animating a long scroll while claiming
focus lets intermediate rows take focus and cancel the entry row's
restoration ownership. Keep page identity and loaded data stable;
a menu selection only resets scrolling and entry focus.

If Menu/Back returns ownership to the bar or a panel before the entry request
finishes, cancel that request. Do not replay it when menu focus clears; the
next deliberate page selection provides a new request. Cancel on disappearance
as well, so queued layout callbacks cannot focus a page that has been left.

Returning from a card's detail page still restores the launching card. Ordinary
Up/Down navigation remains owned by the native focus engine.

Live is the exception. Its lineup can hold thousands of channels, so the
menu, Back and other tabs return to the channel and time the viewer left
(`LiveTVStore.tvPlace`).

Guide and On Now are switched on the page, first in the row of controls.
Up is no way back to it from deep in a lineup, so Back goes from the list to the
switch, and from the switch to the top bar. Nothing between the switch and the
guide's list takes focus, so Down returns to the channel the viewer left.
Choosing Guide or On Now starts it over at the first channel, and the guide at
now, also when it is already on screen (`LiveTVStore.resetGuide`, `resetOnNow`).
The list glides there first, and focus follows once it has arrived.

A channel is on only in the full screen player. Back, Close and the player's
Guide button all end it, and focus goes to the channel that was on last, not to
the one that opened the player (`returnEntry`). The Guide button always opens
the guide, at now. Play/Pause on the page tunes the focused channel, also from a
later program, where Select opens the details. A long press opens the menu with
the details.

The guide opens on the channel, so Down goes from one channel to the next. A
viewer who was among the programs returns to the program
(`TVLiveTVListingEntry.onProgram`).

## The Guide's Grid

The channels and programs of the guide are two collection views
(`TVLiveTVGuideGrid`). In a SwiftUI grid, each step of focus made every built
cell take part in it.

The page binds the whole grid to one focus value,
`.focused($focus, equals: .grid(nil))`. Setting that value is the only way in
from another control: a focus request made in UIKit is ignored while something
outside the grid has focus. The grid then goes to `TVLiveTVGridFocus.entry`.
Between its own cells it moves focus itself (`move(to:)`).

Up and Down keep the time the viewer is looking at, whatever the lengths of the
programs. The focus system makes the move, and the grid only says which cells
can take focus (`canFocus`): in another row, the program at that time.

When an arrow is held, the focus system stops stepping after a while and scrolls
the list itself. It takes the innermost list that is long enough, even one with
scrolling disabled, and does it well only where the list scrolls one way. So the
channels and programs stand in a view that scrolls down, the programs also in
one that scrolls in time, and the collection views lie over the part on screen.
They offer their cells as a plain view would (`TVLiveTVCellList`), which keeps
them from being taken for the list.

The cells time the long press for their menu themselves, as the card grid's do
(see "The Card Grid"). While the menu is open the grid keeps its place, and the
cell stays drawn with focus. A held arrow, a menu and a cover all take focus off
the cells without a direction. Only the first is one (`isHeld`).

A list of one kind of program changes while the viewer is in it: a channel joins
when a matching program starts and leaves when it ends. The grid holds the row
with focus where it is (`hold`), and a row that leaves hands focus to the one
that took its place. On Now loads only the cards near the screen, so when many
join at once the page enters it again at the viewer's channel. An empty list
fills by itself in the same way. That must not take focus from a control the
viewer went to since, so the empty page and the player's list drop their request
to enter the list once it has been read.

What changes with each step is kept in an observable (`Following`), not in state
of the page. The page's body would run for every step otherwise.

The list is as long as the whole lineup when the server says how many channels
there are. A held arrow stops where the list ends, so a list of only the rows
read stopped it at every page. Rows not read yet are cells of their own
(`TVLiveTVUnreadCell`) and take focus, which goes on to the channel once it is
there. The store reads the rows around those on screen (`guideShows`), and past
a long hold only those, not all on the way.

The guide can begin anywhere in a long lineup. Its rows stand at their place in
the whole lineup, with empty space above the first one read, so earlier rows
arrive without moving the focused one. They are asked for when focus is a dozen
rows below them (`loadEarlierRows`), in the On Now grid too, where a row is
four cards.

An arrow held through all of them must not end in the controls or the top bar.
The guide's unread rows see to that. In On Now, and with a server that does not
say how many channels there are, the page does: near the first row read, and only while the rows above are being read,
everything above the list is disabled (`LiveTVStore.holdsUp`), the view switch
with it, so Back leads straight to the bar.

## The Card Grid

`TVCatalogGrid` stands on `TVCardGrid`, a collection view for the same reason as
the guide's. A page can hold thousands of titles, and a lazy stack also keeps a
focusable placeholder for every row it has unloaded, which made Up slower the
further down it was pressed.

The page scrolls the grid. The grid is as tall as all its rows, and its list
covers the rows on screen and one more on each side. The list offers its cells
as a plain view would, so a held arrow goes to the page.

A cell is as large as the card's artwork and draws the caption below itself. The
page rests by the frame of what has focus, so a larger cell would move every
resting place. `TVMediaCardFace` draws the card, for the cells and for
`TVMediaCard`, which is the same card as a button.

- Up goes through a focus guide between two rows. The top bar can be nearer than
  the card above.
- Down from a column that a short last row leaves empty goes to its last card.
- The first row of `TVCatalogGrid` is a SwiftUI row above the grid. Focus enters
  through it, and Up into it takes the page back to its top.
- That row and the grid pass focus on by column. SwiftUI reports the wrong place
  for cards that reach into the page's margin, as they do in Search.
- The cell times Select itself. A collection view drops a press held for more
  than about 0.4 seconds, and the menu opens at 0.5.

## The Player

Films, episodes and both kinds of channel answer the remote the same way. The
library player and virtual channels use `TVPlayerControls`, live channels
`LiveTVHUD`. Both lay out in `TVPlayerChrome`.

Over the bare picture one focus target owns the remote. A banner or a timeline
that only shows something takes no focus.

- Up, Down or a flick opens the controls, always on Pause. The press or flick
  that opens them must not move focus as well, so a flick counts once the finger
  has left (`TVVerticalSwipeObserver`).
- Left and Right skip and show only the timeline. A hold runs on until Select.
- Select answers the button in the corner, if one shows over the picture.
- Holding Up or Down opens the channel list on a channel.

In the controls focus is native: the timeline, the row of buttons, and the rows
under them (`TVPlayerShelf`). The cards of a row and the channels of the list are
collection views (`TVPlayerCollection`), because in SwiftUI every card took part in
each move. SwiftUI knows only which row has focus. The view knows which card, enters
the row there, and keeps it in a `TVPlayerCollectionPlace` that outlives the row.

- Items hold all that is drawn. Equal items are not drawn again, and a changed one
  keeps its cell, and with it its focus.
- Cells draw with labels. Only artwork is hosted SwiftUI, which focus doesn't change.
- The cell times a held Select itself, as in the card grid.
- A card that is removed from its own panel goes once focus is back on it. Without the
  card tvOS has nowhere to return to and picks the timeline.

tvOS moves focus as a button goes down, before the app can tell a tap from a hold.
`TVVerticalPressObserver` therefore reports the start of a press. The caller
remembers the control that had focus then, and Back from the channel list returns
there. The list takes no focus until the button is up (`isHeld`). tvOS would run on
through its rows with it.

A prompt that appears by itself while the controls are open must not take focus.
Exceptions are the timed skip buttons.

Holding Select on a channel card opens a panel through `TVActionMenuPresenter`,
under the rules of `tvCardMenu`: drawn while Select is down, focused on its release.
The rows stay as they are behind it (`isHeld`), only its own row can take focus, and
the controls don't time out.

No view of the player reads a focus value in its own body to act on it. That builds
the view again, with everything in it, on every move. `TVFocusReader` hears the move
instead. Highlights change at once: a fade between white and black text draws the
text again in every frame.

The row of a failed channel comes by itself, together with the player. A row that
appears with a full screen cover is entered at its first button. Claims made in
`onAppear`, and even a turn later, come too early and are lost. Move the first
landing instead (`LiveTVRowLanding`).

### The Channel List

`LiveTVChannelBrowser` has its side menu, the channels and one channel's schedule
in columns that replace each other. A swipe that finds no native target does nothing,
so at each border stands a gate: a focusable view without a look that moves on to
the next column.

A column that is replaced or enabled leaves nothing focused for a moment, and tvOS
then picks the nearest gate, which would lead straight back. Gates are closed until
focus has landed in the column (`hasLanded`).

## Debugging Checklist

When tvOS focus feels random, capture logs for the ownership boundary first:

- current focused top-bar item
- open panel
- whether the panel is in preview or entered mode
- whether the panel reports focus
- the panel's internal highlighted item
- every `onMoveCommand` direction handled by the active owner

Expected cascade movement after entering a Movies panel looks like this:

```text
host.enterOpenPanel openPanel=Movies
cascade.panelFocused -> true selection=library(1)
cascade.move direction=right focus=library(1)
cascade.focus -> section(1, recommended)
cascade.move direction=down focus=section(1, recommended)
cascade.focus -> section(1, collections)
```

Unexpected signs:

- the bar logs a different focused tab while a panel is entered,
- a single D-pad press produces multiple panel focus writes,
- panel focus becomes `nil` without an explicit close or content handoff,
- `onMoveCommand` is attached broadly and also expected to pass native movement
  through the same zone.

## References

- Human Interface Guidelines, Focus and selection (system focus effects, do
  not move focus without user interaction, every tvOS element must be
  reachable):
  https://developer.apple.com/design/human-interface-guidelines/focus-and-selection
- UIKit, About focus interactions for Apple TV (focus engine rules; only the
  engine moves focus directionally):
  https://developer.apple.com/documentation/uikit/about-focus-interactions-for-apple-tv
- SwiftUI Focus overview (focusable, FocusState, focusScope, focusSection,
  default focus, resetFocus, focus effects):
  https://developer.apple.com/documentation/swiftui/focus
- SwiftUI `focusSection()`:
  https://developer.apple.com/documentation/swiftui/view/focussection()
- SwiftUI `focusable(_:interactions:)`:
  https://developer.apple.com/documentation/swiftui/view/focusable(_:interactions:)
- SwiftUI `defaultFocus(_:_:priority:)`:
  https://developer.apple.com/documentation/swiftui/view/defaultfocus(_:_:priority:)
- SwiftUI `onMoveCommand(perform:)`, `onExitCommand(perform:)`,
  `onPlayPauseCommand(perform:)`:
  https://developer.apple.com/documentation/swiftui/view/onmovecommand(perform:)
- Focus Cookbook sample (WWDC23, "The SwiftUI cookbook for focus"):
  https://developer.apple.com/documentation/swiftui/focus-cookbook-sample
