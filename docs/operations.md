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

Sentry project [`ontola-eu/spaceman`](https://ontola-eu.sentry.io/projects/spaceman/)
in Sentry's EU region (`de.sentry.io`), set in `lib/diagnostics.dart`.
Versions released before this change still report to the old US project
[`ontola/spaceman`](https://ontola.sentry.io/projects/spaceman/); leave that
project in place while those versions are in use.

- **Feedback** from Settings, Send feedback: the message, an optional email
  and the context shown in the form (app version, operating system, open
  screen). Nothing else.
- **Crash reports** only when the user turns them on in Settings. Only the
  first line of an error message is kept, with everything from a path onwards
  replaced by `<path>`. Stack frames outside Dart packages keep only their
  file name. The system version goes along; breadcrumbs, host name, device
  details, language and time zone do not.
- Sentry adds an approximate location (city) derived from the IP address. The
  app does not send it and cannot prevent it; the privacy text mentions it.
- Release `spaceman@<version>`, environment `production` for release builds
  and `development` for debug builds. Dart stack traces are readable because
  builds are not obfuscated.

To check the chain after changing it: run a debug build, send a test
feedback message, turn on crash reports and trigger a test error. Both
should arrive in the `development` environment.

Triage: unfiltered feedback stays in Sentry. Turn a confirmed, cleaned-up
bug into a GitHub issue without personal details.

## Debug builds

Android and iOS debug builds use the ID `io.ontola.spaceman.debug` and the
name "SpaceMan (debug)", so they install next to a released copy.

## Releases

See [Releasing](../README.md#releasing). A release counts as done once it is
downloadable from the website and one installed copy starts and shows the
new version.
