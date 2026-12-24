<!-- Follow CONTRIBUTING.md: plain summary first, no restated diff, no working history. -->

## Problem

Related issue: N/A
<!-- Fixes do not need an issue. Replace N/A with a relevant existing issue.
Use "Closes #NNN" for each issue fully resolved by this PR, or
"Closes Silo-Server/<repo>#NNN" across repositories. For a feature (feat)
from an author without triage access, link an issue in this repository
labeled `accepted`. -->

Other clients: N/A (no client-visible change)
<!-- For visible changes, describe any gaps on Apple, Android, Roku and Web.
Link existing work or explain why a client needs no change. -->

A short plain-language summary: what goes wrong, who it affects, and what this
change does about it. Details come after.

## Approach

What changed and why this way, and which surfaces and repositories it affects.
Mention an alternative only if a reviewer would ask about it. Do not walk through
the diff.

## Validation

One line per kind of check and its result; do not list tests by name. Name required
checks that were not run or did not pass. Include a short output excerpt only when it
explains a failure.
<!-- Do not include private domains, hostnames, IPs, Tailscale or Report Shelf URLs,
local paths, credentials, personal data, or private media details. -->

## Evidence

| Before | After |
| ------ | ----- |
| | |

Surface and build:
<!-- Required when this change alters what a user sees: UI, or which items or what
item details a screen shows, such as search results, home sections, recommendations,
metadata, artwork, sorting, or filtering. See "Show visible changes" in
CONTRIBUTING.md. Use before-and-after screenshots of the same screen and data on each
device the change can reach: iPhone, iPhone Duo (folded and open), iPad, Mac, and
Apple TV. Say why for any device you skip. Add a short recording when motion, timing,
or focus matters. Crop or
blur private details in anything attached here. To keep captures private instead,
publish them to evidence.siloserver.org, where only you and Silo maintainers can open
them, and replace the table with
`Evidence: https://evidence.siloserver.org/r/silo-apple/pr-<number>/`. When nothing
visible changes, replace the table with how you checked the change: the steps you ran,
the build or commit, and trimmed test results. Every pull request needs evidence; a
contributor's pull request still without it 24 hours after opening is closed. -->

## Risks

Migration, compatibility, security, operational, or release impact, or "None
identified".

## Checklist

- [ ] I read and can explain the complete diff.
- [ ] This pull request addresses one concern.
- [ ] The Evidence section shows every change a user can see, or how I checked a change nobody sees.

## AI Disclosure

- Harness: exact agent harness or application, or "none"
- Tool(s): exact tool name(s), or "none"
- Model(s): exact model identifier(s) reported by each tool, or "n/a"
- Involvement: Fully AI-generated, human verified | AI-assisted | Human-written, AI-reviewed | No AI used
- Adversarial review: scope, method, findings, and resolutions, or "n/a" when this change does not require independent or adversarial review
