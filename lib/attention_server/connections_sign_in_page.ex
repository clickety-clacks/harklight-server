defmodule AttentionServer.ConnectionsSignInPage do
  @moduledoc false

  alias AttentionServer.DashboardBrand

  @font_path Path.expand("../../priv/dashboard/brand/fraunces-latin-400.woff2", __DIR__)
  @external_resource @font_path
  @font_uri "data:font/woff2;base64," <> Base.encode64(File.read!(@font_path))

  def link_html(owner_guidance) do
    html(
      """
      <form id="browser-sign-in-link" method="post">
        <label class="caption" for="link">One-use browser sign-in link</label>
        <input id="link" type="url" placeholder="Paste the full link" autocomplete="off" spellcheck="false" required>
        <button class="primary" type="submit">Sign in</button>
      </form>
      <p id="status" role="status"></p>
      <div class="alternatives">#{owner_guidance}</div>
      <noscript>Enable JavaScript to sign in.</noscript>
      """,
      ~s(<script src="/sign-in.js" defer></script>)
    )
  end

  def html(content, scripts, opts \\ []) do
    title = Keyword.get(opts, :title, "Sign in")
    heading = Keyword.get(opts, :heading, "Sign in")

    """
    <!doctype html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width,initial-scale=1">
      <title>#{title} · Harklight</title>
      #{DashboardBrand.favicon()}
      <style>
        @font-face { font-family: Fraunces; src: url("#{@font_uri}") format("woff2"); font-display: swap; }
        :root {
          color-scheme: light dark;
          --background: #faf6e9; --text: #351f37; --muted: #354b41;
          --line: #d9d3d0; --header: #fff; --card: #fff;
          --accent: #763450; --on-accent: #fff; --accent-hover: #8a3f5f;
          font: 16px / 1.45 -apple-system, BlinkMacSystemFont, "Segoe UI", Arial, sans-serif;
        }
        @media (prefers-color-scheme: dark) {
          :root {
            --background: #1c191e; --text: #faf6e9; --muted: #dee4d9;
            --line: #5b405a; --header: #2b272d; --card: #2b272d;
            --accent: #ffb980; --on-accent: #351f37; --accent-hover: #ffc79a;
          }
        }
        * { box-sizing: border-box; }
        body { margin: 0; background: var(--background); color: var(--text); }
        header { padding: 18px 24px; border-bottom: 1px solid var(--line); background: var(--header); }
        header img { display: block; width: 128px; height: auto; }
        main {
          width: min(414px, calc(100% - 44px)); margin: 42px auto 24px; padding: 25px;
          border: 1px solid var(--line); border-radius: 12px; background: var(--card);
        }
        h1 { margin: 0 0 22px; font: 400 36px / 1.1 Fraunces, Georgia, serif; letter-spacing: -.035em; }
        .caption { display: block; margin-bottom: 7px; color: var(--muted); font-size: 13px; font-weight: 550; }
        input, button { font: inherit; color: inherit; }
        input:not([type=checkbox]) {
          width: 100%; min-height: 46px; padding: 10px 14px; background: var(--header);
          border: 1px solid var(--line); border-radius: 8px;
        }
        button { cursor: pointer; }
        :focus-visible { outline: 3px solid #528bd3; outline-offset: 2px; }
        .primary {
          width: 100%; min-height: 46px; margin-top: 10px; padding: 8px 14px;
          border: 0; border-radius: 8px; background: var(--accent); color: var(--on-accent); font-weight: 650;
        }
        .primary:hover { background: var(--accent-hover); }
        .alternatives, #use-passkey { margin-top: 24px; border-top: 1px solid var(--line); }
        #use-passkey {
          width: 100%; min-height: 48px; background: transparent;
          border-inline: 0; border-bottom: 0; padding: 8px 0; font-weight: 550;
        }
        .alternatives, .preferences, [role=status] { color: var(--muted); font-size: 14px; }
        .alternatives p { margin: 14px 0 0; }
        .alternatives code { overflow-wrap: anywhere; }
        .preferences { margin-top: 8px; padding-top: 12px; border-top: 1px solid var(--line); }
        .preferences label { display: flex; align-items: baseline; gap: 8px; }
        #use-preference {
          display: block; margin: 8px 0 0 24px; background: transparent;
          border: 0; padding: 0; text-align: left; text-decoration: underline;
        }
        [role=status]:empty { display: none; }
        @media (max-width: 500px) { main { margin-top: 28px; padding: 20px; } }
      </style>
    </head>
    <body>
      <header>#{DashboardBrand.picture()}</header>
      <main>
        <h1>#{heading}</h1>
        #{content}
      </main>
      #{scripts}
    </body>
    </html>
    """
  end

  def link_script do
    ~S"""
    const status = document.getElementById("status");
    const form = document.getElementById("browser-sign-in-link");
    const validToken = token => /^hbs1_[0-9a-f]{64}$/.test(token);
    const invalidLink = "This sign-in link is invalid. Ask the owner for a new one.";

    const redeem = async (token, destination) => {
      try {
        const response = await fetch("/sign-in", {
          method: "POST",
          headers: {"content-type": "text/plain"},
          credentials: "same-origin",
          body: token
        });
        if (response.status === 204) {
          location.replace(destination);
        } else {
          status.textContent = "This sign-in link is expired or already used. Ask the owner for a new one.";
        }
      } catch (_) {
        status.textContent = "The server could not be reached. Ask the owner for a new link if this one was used.";
      }
    };

    if (form) {
      form.addEventListener("submit", async event => {
        event.preventDefault();

        const input = document.getElementById("link");
        let link;
        try {
          link = new URL(input.value);
        } catch (_) {
          status.textContent = invalidLink;
          return;
        }
        if (link.origin !== location.origin || link.pathname !== "/sign-in" ||
            !validToken(link.hash.slice(1))) {
          status.textContent = "Paste a full one-use sign-in link for this server.";
          return;
        }

        const token = link.hash.slice(1);
        const submit = form.querySelector("button");
        input.value = "";
        submit.disabled = true;
        status.textContent = "Checking your one-use link…";
        // On a browser Agent Connect page, return to that request after sign-in.
        await redeem(token, /^\/account\/agents\/connect\/[A-Za-z0-9_-]{1,64}$/.test(location.pathname)
          ? location.pathname
          : "/connections");
        submit.disabled = false;
      });
    } else {
      const token = location.hash.slice(1);
      const signedOut = new URLSearchParams(location.search).has("signed_out");
      history.replaceState(null, "", location.pathname + location.search);
      if (validToken(token)) {
        redeem(token, "/inbox");
      } else {
        status.textContent = signedOut && token === "" ? "You are signed out." : invalidLink;
      }
    }
    """
  end
end
