# Running SpaceMan

How the product is hosted, where feedback goes and how a release is checked.
Owner of these choices: Joep (Ontola).

## Code and licence

Everything in this repository is open source under the MIT licence: the
Rust core, the Flutter app and the website. There is no closed part.
Public bugs and ideas go to [GitHub issues](https://github.com/ontola/spaceman/issues).

## Website

The website in `website/` is published to GitHub Pages
(<https://ontola.github.io/spaceman/>) by `.github/workflows/website.yml`.

This deviates from Ontola's default of hosting product sites on Netlify.
Reason: the site is static, lives next to the code, reuses the app's
screenshots and logo at build time and needs no extra account. Revisit when
SpaceMan gets its own domain.

Visits and download clicks are counted with Ontola's self-hosted Umami,
website ID `1032a7b7-ac5b-4afd-8f97-e11867c2dfbc`, without cookies. Check
after a website change that a visit shows up in the Umami dashboard.

## Feedback and errors

GlitchTip project 11 (SpaceMan) in org `ontola` on Ontola's own server
[monitor.ontola.io](https://monitor.ontola.io) (Hetzner, Germany), set in
`lib/diagnostics.dart`. The app still uses the Sentry SDK; only the DSN points
at GlitchTip. Versions released before this change still report to Sentry:
older ones to [`ontola/spaceman`](https://ontola.sentry.io/projects/spaceman/)
(US), later ones to [`ontola-eu/spaceman`](https://ontola-eu.sentry.io/projects/spaceman/)
(EU). Leave both projects in place while those versions are in use.

- **Feedback** from Settings, Send feedback: the message, optional contact
  details and the context shown in the form (app version, operating system,
  open screen). Nothing else. It is sent whether crash reports are on or off.
- **Crash reports** only when the user turns them on in Settings. Only the
  first line of an error message is kept, with everything from a path onwards
  replaced by `<path>`. Stack frames outside Dart packages keep only their
  file name. The system version goes along; breadcrumbs, host name, device
  details, language and time zone do not.
- GlitchTip derives no location from the IP address (Sentry did, so the
  privacy text still mentions it for older versions). Since 2027-01-02 the
  server stores no IP address with events; earlier test events still hold a
  truncated one until they expire.
- Retention: events 90 days; an issue and its title are gone at most 97 days
  after its last event; backups can hold deleted data for about 3 more weeks.
- GlitchTip stores Sentry's own feedback items but never shows them or
  mails about them, so feedback is a normal event at level `info`, titled
  `Feedback (<screen>)`: no user text in the title, because titles go into
  GlitchTip's alert emails, which are sent through Postmark (US). The text
  and any contact details go in the event context `feedback_form`
  (`message`, `email` or `contact`, the last two only when filled in). Tags:
  `soort=feedback`, `version`, `platform`, `screen`. A random fingerprint
  gives each message its own issue. Filter on `soort:feedback` to find it. The app uses no screenshots and
  no release health (sessions).
- Release `spaceman@<version>`, environment `production` for release builds
  and `development` for debug builds. Dart stack traces are readable because
  builds are not obfuscated. No debug symbols are uploaded; if native symbols
  are ever needed, use `sentry-cli --url https://monitor.ontola.io` with a
  GlitchTip token.

To check the chain after changing it: run a debug build, send a test
feedback message, turn on crash reports and trigger a test error. Both
should arrive in the `development` environment.

Triage: unfiltered feedback stays in GlitchTip (issues tagged `soort=feedback`). Turn a confirmed, cleaned-up
bug into a GitHub issue without personal details.

## Debug builds

Android and iOS debug builds use the ID `io.ontola.spaceman.debug` and the
name "SpaceMan (debug)", so they install next to a released copy.

## Releases

See [Releasing](../README.md#releasing). A release counts as done once it is
downloadable from the website and one installed copy starts and shows the
new version.
