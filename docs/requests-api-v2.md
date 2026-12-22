# Requests API v2 consumer

The Apple clients call `/api/v2/requests` for the request capability, search, discovery, detail, create, My Requests, cancel, remove, and follow. The methods live in `APIv2Client+Requests.swift`; `SiloAPI+Requests.swift` forwards to them. No request falls back to v1.

Request administration (approve, decline, retry, request limits, auto-approve) stays in the web admin. The Apple clients have no approvals queue or moderation actions and never call `/api/v2/admin/requests`, even for an admin account.

## Scope and ownership

Every operation is profile scoped. A call needs a selected profile, sends `X-Profile-Id` (plus `X-Profile-Token` when the profile has a proof), and runs under the owner captured when it starts. A profile, account, or server change before dispatch refuses the call; a change while it is in flight discards the response.

## Capability

`GET /api/v2/requests/status` returns `FeatureStatus`. Entry points show only when `requests_enabled` is true, `allowed` is true, and `state` is `available`. A blocked account gets `requests_enabled: true` with `allowed: false`, so its entry points stay hidden. The contract requires `allowed`; a response without it reads as not allowed. A failed probe keeps the previous value, and an answer counts only if no newer probe has answered. `follow_supported` gates title-wide follows on older servers. Selection follows use `request_selections_supported`. `remove_failed_supported` gates removing a failed request the same way.

## Reads

- Search sends `q`, `media_type` (`movie`, `series` or `all`) and a 1-based `page`. Blank text is refused before dispatch because the server answers 422.
- Discovery decodes `{items}`. The server omits `page` because the collection is bounded. Each row may carry `next_page` when rating backfill used more than one provider page.
- Detail accepts only `movie` and `series` in the path.
- The hub's first render waits for both discovery and the user's requests, so neither moves the other. If one read fails, the other's result still shows. Later refreshes keep the content on screen. My Requests follows `page.next_cursor` with a page size of 50. A failed page, a missing or repeated cursor, an owner change, or the 100-page bound fails the load instead of showing a partial list.

Every read requires status 200.

## Versions, settings and seasons

With `request_options_supported`, `request_versions_supported` or `request_selections_supported`, the selected title loads `GET /api/v2/requests/options/{media_type}/{tmdb_id}`. Only selection support extends this read to existing work and library titles. The title's main movie action uses valid automatic defaults. Version choices use their own token for both `intent.offer` and `options_offer`. Upgrades and offers marked `automatic_unavailable` require an explicit choice. Profile summaries and saved settings are display labels. Only fields in `options` supply keys and values. The title's options and the user's own requests load at the same time and each shows as soon as it arrives, so a slow plugin cannot delay the user's status and a long list cannot delay the Request button. A create sent before the first list arrives has no earlier list to compare with, so no record confirms it.

`result_labels` on a selection, an own request or a pending edit names the provider results it asked for. Those names replace the version label wherever it shows, because `automatic` cannot describe them. The apps do not offer `result_offers` yet. My Requests rows, their action menus and the sheet's action buttons name the version and seasons, also for VoiceOver. Rows on servers without selection support name them only when the record does.

When `season_requests_supported` is present, series requests can name seasons. Upgrade previews supply eligible seasons per version. A named set replaces the preview with an offer for the same comma-separated `seasons` sent in the create body. Changing the scope discards its settings. A newer title offer keeps the version, seasons and settings it still allows and names the change when one is gone. A lost version or season needs a new choice and never becomes an automatic one. Validation failures refresh the choices the same way and need a new confirmation.

The initiating profile can read and replace settings on unsent pending work with `GET` and `POST /api/v2/requests/{id}/options`. The update requires 200 and never replays automatically. Selection follow and unfollow use `PUT` and `DELETE /api/v2/requests/selections/{id}/follow` and require 204. The selection's own flags decide who can follow or cancel. Selection cancellation uses `POST /api/v2/requests/selections/{id}/cancel`, requires 200 and never replays. In My Requests, a queued record must have `can_withdraw_prepared` to offer cancellation. With selection support only the requesting profile can cancel. Older servers let any profile of the account do it.

A record describes one request. After a cancel, a settings save, a create for a title that already has a request, or any of these whose reply was lost, cards take the title's state from a detail read made after the change. With selection support, a season requested from a series page does the same. If that read fails, mounted cards, including a detail page's recommendations, and the cache drop the old state until a later read answers. A failed read cannot undo the answer of a newer one. Overlapping reads are ordered by when they started: an older one never cancels or overwrites a newer one. A list of cards (discovery, a row's page, search, recommendations) whose read began before a title changed shows the change when it arrives (`RequestsEventBus.reconcile`). A prefetched detail answers a waiting title like any other read. A page load cancelled by leaving the page is not a failed read.

The page takes the returned record at once, and its buttons and the options sheet are free again when the title and its options are in. The user's own list finishes behind them. When only that list, or on a series page only the season, shows that a write with a lost reply landed, the title is read once more, because it may have been read before the write did.

## Create and cancel

`POST /api/v2/requests` requires 201. `POST /api/v2/requests/{id}/cancel` requires 200 and percent-encodes the opaque request ID. The contract marks both `non_retryable`: the server keeps no client request identity, so a resend can act twice.

| Outcome | Examples | Behavior |
|---|---|---|
| Definite success | 201 create, 200 cancel with a readable record | Apply and publish the record, then re-read the detail or list. |
| Definite failure | Never sent (no connection, DNS or TLS failure), no selected profile, or any problem response | Show the error once. The user may try again. |
| Uncertain | Connection lost or timed out after sending, an unexpected 2xx, an unreadable 2xx body | Never resend. Hold the action and re-read. In My Requests a held cancel hides its menu item until a successful re-read. A create, a settings save or a cancel on the detail page follows the rules below. |
| Uncertain, owner changed | The account, credential owner or profile changed after the call captured its owner (`APIv2RequestsError.outcomeUnknownOwnerChanged`) | Never resend and hold as above, but skip the re-read: it would run under the new owner. The banner tells the user to check My Requests. |

An unconfirmed create or settings save (`UnconfirmedSubmission`) holds only its own selection: the same request for a save, the same version with overlapping seasons for a create. Everything else on the title can still be requested, followed or cancelled. The hold lasts at most 60 seconds, then the user may send that selection again. The notice stays until the user does so or a complete `/requests/mine` read settles it:

- A save is settled when its request shows the sent settings, or is no longer pending.
- A create is settled by a record that a complete read before the submission did not list, made by the same profile, with the same version, seasons and settings. A create that named no seasons is matched against the aired, incomplete seasons the title listed when it was sent, which is what the server asks for. If the title's answer cannot tell which those are, no record settles it. Servers without selection support may omit the profile.

An unconfirmed cancel on the detail page holds Settings and Cancel for its own request, also for at most 60 seconds, and is never sent again on its own. Its notice stays until a complete `/requests/mine` read, or a successful answer to another cancel of that request, settles it.

The detail CTA shows "Not confirmed yet" only while the automatic plan it would send is held.

The transport raises the same identity error just before sending and after a response arrives, so the client cannot tell whether a mutation interrupted by an owner change reached the server. It treats every such case as uncertain. Reads keep the ordinary `HTTPError.authorityChanged`.

## Remove

My Requests offers **Remove Request** (swipe or context menu on iOS and macOS, the card's context menu on tvOS) on a request whose `outcome` is `failed` and none of whose targets is `completed`, the server's own rule (`MediaRequest.isRemovable`). A request that delivered one quality before failing records a copy in the library and keeps no remove action. A confirmation names the title first.

`DELETE /api/v2/requests/{id}` requires 204 with no body and percent-encodes the opaque ID. It is `non_retryable`, so it follows the create and cancel table above: an uncertain outcome holds the row's action until a re-read, and the transport never replays it after a 401. Every answer re-reads the list (an uncertain outcome under a replaced owner skips the read, as for cancel):

- 204 drops the row at once, so a failed re-read cannot leave it on screen, and shows "Request removed". 404 means another device removed it first and reads the same way.
- 409 `conflict` means the request is no longer a failure that delivered nothing: an admin retried it, or the library completed it, since the list loaded. The re-read shows its new state, with a line saying it was not removed.
- Any other problem shows its copy, like cancel.

A removal is published on `RequestsEventBus.lastRemoval`, which drops the row from the Requests hub.

## Follow

On servers without selection support, when someone else already requested a title, the detail page offers **Notify Me** instead of a second request. It shows only when `follow_supported` is true and the title's `request` has `reason: "already_requested"`, a request that reads as pending or on the way (the same display state the primary action uses), and `requested_by_viewer: false`. A title in the library, or one the viewer requested, has nothing to follow. The page does not use `/requests/mine` for this: that list covers the whole account, so another profile's request appears in it, and that profile's siblings can still follow. `following` decides the label: **Notify Me** or **Stop Notifying Me**.

- `PUT /api/v2/requests/follows/{media_type}/{tmdb_id}` requires 200 and returns the title's request state, which replaces the page's.
- `DELETE` on the same path requires 204 with no body; the page sets `following` to false.

Both are naturally idempotent and on the replay allowlist, so a 401 refreshes the session and sends them again, and a failure leaves the button as it was for another try. An uncertain outcome holds the button until a re-read of the title shows whether it landed (no re-read after an owner change). When it landed, the page confirms it and publishes it like any other toggle; otherwise it shows the error. A detail read that overlaps a toggle is read again rather than installed, so it cannot undo the toggle. A capability problem refreshes the requests capability, which hides the action when following is gone; any other problem re-reads the title. A successful toggle is published on `RequestsEventBus.titleChanges`, which patches search and discover cards and the detail cache so the next first frame agrees. On tvOS the button stays enabled while a toggle runs and only its label changes, so focus stays on it.

## Error copy

v2 folds "already requested", "already available" and "invalid state" into one `conflict` problem, and the quota problem carries its counts. `RequestErrorCopy` therefore shows the problem's `detail`, which the contract marks safe to show. `validation_failed` and the capability problems use fixed copy, and `client_upgrade_required` uses the app-update message.

This covers the existing request screens only. It does not add watch-provider or history-import management. Jellyfin protocol behavior is unchanged.
