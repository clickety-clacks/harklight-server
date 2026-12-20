# Bundled third-party distribution notices

These are existing runtime/dependency notices, preserved with the server
artifact. They do not select or grant a new license for Harklight server source.

- Erlang/OTP 27.3.4.21: unchanged LICENSE.txt from the exact upstream source tag:
  https://github.com/erlang/otp/blob/OTP-27.3.4.21/LICENSE.txt
- Elixir 1.19.5: unchanged LICENSE from the installed release distribution.
- DBConnection 2.10.2: its distributed README includes Copyright 2015 James Fish
  and the Apache-2.0 declaration; include the standard Apache-2.0 license text.
- SQLite: retain the embedded amalgamation's initial authorship/public-domain
  notice as supplied in the pinned Exqlite dependency.

The package builder additionally copies existing LICENSE/NOTICE/COPYING files
from each shipped dependency's source distribution, including Exqlite and
Telemetry. Build-time-only dependencies are not presented as shipped runtimes.

- Ecto 3.14.3 and Ecto SQL 3.14.0 ship the Apache-2.0 license from their exact
  upstream tags (the Hex archives omit it).
- Postgrex 0.22.4 declares Apache-2.0 in its upstream README. Its tagged
  copyright/permission notice and the standard Apache-2.0 text are included.

- Fraunces is distributed under the SIL Open Font License 1.1. See
  [fraunces/OFL.txt](fraunces/OFL.txt). The Hosted Server dashboard serves local
  WOFF2 copies of the bundled Web client's 300 and 400 faces (Latin, Latin
  Extended and Vietnamese) from `priv/dashboard/fonts/`. The CSS maps these
  faces to same-origin URLs so the browser can load the subsets it uses.

- Preact 11.2.0 is compiled into the bundled Web client
  (`priv/harklight-web/`). Unchanged MIT LICENSE from the published npm package
  of the version pinned by the Web source commit in its `manifest.json`.
