defmodule AttentionServer.LocalSignInPage do
  @moduledoc false

  alias AttentionServer.ConnectionsSignInPage

  def html(native_passkeys?, signed_out?, connections?, company? \\ false) do
    status = if signed_out?, do: "You are signed out.", else: ""

    form = """
    <form id="owner-code" data-connections="#{connections?}" action="/sign-in/code" method="post">
      <label class="caption" for="code">One-time code <span id="last-used" hidden>Last used</span></label>
      <input id="code" name="code" autocomplete="one-time-code" autocapitalize="characters" maxlength="32" required>
      <button class="primary" type="submit">Sign in</button>
      <button type="button" id="use-passkey" data-native="#{native_passkeys?}">Use a passkey <span id="passkey-last-used" hidden>Last used</span></button>
      <div class="preferences">
        <label><input type="checkbox" id="remember-method"> Remember my sign-in preference on this device</label>
        <button type="button" id="use-preference">Use my remembered preference</button>
      </div>
    </form>
    <p id="sign-in-status" role="status">#{status}</p>
    <noscript>Enable JavaScript to sign in.</noscript>
    """

    form =
      form <>
        if(company?,
          do:
            ~s(<p><a id="use-company" href="/sign-in/company">Sign in with your company</a></p>),
          else: ""
        )

    scripts = """
    <script src="/sign-in/code.js" defer></script>
    <script src="/sign-in/passkey.js" defer></script>
    """

    if connections? do
      ConnectionsSignInPage.html(form, scripts)
    else
      ConnectionsSignInPage.html(form, scripts, heading: "Sign in to Harklight")
    end
  end

  def script do
    ~S"""
    const form = document.getElementById("owner-code");
    const status = document.getElementById("sign-in-status");
    const remember = document.getElementById("remember-method");
    const preference = document.getElementById("use-preference");
    const marker = document.getElementById("last-used");
    const passkeyMarker = document.getElementById("passkey-last-used");
    const passkey = document.getElementById("use-passkey");
    const storageKey = "harklight.last-sign-in-method";
    const params = new URLSearchParams(location.search);
    const appReturn = params.get("return") === "app";
    const transaction = params.get("transaction");
    const company = document.getElementById("use-company");
    company?.addEventListener("click", event => {
      event.preventDefault();
      const target = new URL(company.href);
      for (const key of ["return", "transaction"]) {
        if (params.has(key)) target.searchParams.set(key, params.get(key));
      }
      location.assign(target.href);
    });

    if (appReturn) {
      document.querySelector(".preferences").hidden = true;
      passkey.hidden = passkey.dataset.native !== "true";
    }

    preference.addEventListener("click", () => {
      try {
        const method = localStorage.getItem(storageKey);
        marker.hidden = method !== "owner_code";
        passkeyMarker.hidden = method !== "passkey" || passkey.hidden;
      } catch (_) {
        marker.hidden = true;
        passkeyMarker.hidden = true;
      }
    });

    const complete = method => {
      try {
        if (remember.checked && ["owner_code", "passkey"].includes(method)) {
          localStorage.setItem(storageKey, method);
        } else {
          localStorage.removeItem(storageKey);
        }
      } catch (_) {
        // The preference is optional in a profile with storage disabled.
      }
      const back = params.get("return") || "";
      location.replace(/^\/account\/agents\/connect\/[A-Za-z0-9_-]{1,64}$/.test(back)
        ? back
        : form.dataset.connections === "true" ? "/connections" : "/inbox");
    };

    passkey.addEventListener("harklight-passkey-complete", () => complete("passkey"));

    form.addEventListener("submit", async event => {
      event.preventDefault();
      status.textContent = "";
      if (appReturn && !transaction) {
        status.textContent = "Return to the app and start sign-in again.";
        return;
      }

      const body = {code: document.getElementById("code").value};
      if (appReturn) body.transaction = transaction;

      try {
        const response = await fetch(form.action, {
          method: "POST",
          headers: {"content-type": "application/json"},
          body: JSON.stringify(body)
        });
        if (!response.ok) {
          status.textContent = response.status === 401
            ? "That code was refused. Ask the owner for a fresh code."
            : "Sign-in is unavailable. Try again.";
          return;
        }

        const result = await response.json();
        if (appReturn) {
          if (result.transaction !== transaction) throw new Error("Unexpected transaction");
          location.replace("harklight://sign-in?transaction=" + encodeURIComponent(transaction));
          return;
        }

        complete(result.method);
      } catch (_) {
        status.textContent = "Sign-in could not be completed. Try again.";
      }
    });
    """
  end

  def create_html(connections?, code_path) do
    ConnectionsSignInPage.html(
      """
      <button class="primary" id="create-passkey" data-claim="true" data-connections="#{connections?}" type="button">Create a passkey</button>
      <p class="alternatives"><a href="#{Plug.HTML.html_escape(code_path)}">Sign in with a one-time code</a></p>
      <p id="sign-in-status" role="status"></p>
      <noscript>Enable JavaScript to create your account.</noscript>
      """,
      ~s(<script src="/sign-in/passkey.js" defer></script>),
      title: "Create your Harklight account",
      heading: "Create your Harklight account"
    )
  end

  def setup_link_html(code_path) do
    ConnectionsSignInPage.html(
      """
      <p>This Server is set up from the link the installer printed. Open that link to create your account.</p>
      <p class="alternatives"><a href="#{Plug.HTML.html_escape(code_path)}">Sign in with a one-time code</a></p>
      """,
      "",
      title: "Create your Harklight account",
      heading: "Create your Harklight account"
    )
  end

  def setup_html do
    ConnectionsSignInPage.html(
      """
      <button class="primary" id="create-passkey" type="button">Create passkey</button>
      <p id="sign-in-status" role="status"></p>
      <p class="alternatives"><a href="/connections">Back to Connections</a></p>
      """,
      ~s(<script src="/sign-in/passkey.js" defer></script>),
      title: "Set up a passkey",
      heading: "Set up a passkey"
    )
  end

  def passkey_script do
    ~S"""
    (() => {
      const registration = document.getElementById("create-passkey");
      const button = registration || document.getElementById("use-passkey");
      const status = document.getElementById("sign-in-status");
      const query = new URLSearchParams(location.search);
      const appReturn = !registration && query.get("return") === "app";
      const transaction = appReturn ? query.get("transaction") : null;

      const decode = value => {
        const base64 = value.replace(/-/g, "+").replace(/_/g, "/");
        return Uint8Array.from(atob(base64), byte => byte.charCodeAt(0));
      };

      const encode = buffer => {
        let bytes = "";
        for (const byte of new Uint8Array(buffer)) bytes += String.fromCharCode(byte);
        return btoa(bytes).replace(/=/g, "").replace(/\+/g, "-").replace(/\//g, "_");
      };

      const post = async (path, body) => {
        const response = await fetch(path, {
          method: "POST",
          headers: {"content-type": "application/json"},
          body: JSON.stringify(body)
        });
        if (!response.ok) throw new Error("Passkey request was refused");
        return response.json();
      };

      if (button && !window.PublicKeyCredential) button.hidden = true;
      if (button) button.addEventListener("click", async () => {
        if (appReturn && !transaction) {
          status.textContent = "Return to the app and start sign-in again.";
          return;
        }
        button.disabled = true;
        status.textContent = "";
        const claim = registration?.dataset.claim === "true";
        const path = claim ? "/sign-in/create" : registration ? "/devices/passkey" : "/sign-in/passkey";
        try {
          // The installer's private link carries the setup secret for the first passkey.
          const setup = claim && query.has("setup") ? {setup: query.get("setup")} : {};
          const {reference, publicKey} = await post(path + "/options", transaction ? {transaction} : setup);
          publicKey.challenge = decode(publicKey.challenge);

          let credential;
          if (registration) {
            publicKey.user.id = decode(publicKey.user.id);
            credential = await navigator.credentials.create({publicKey});
          } else {
            credential = await navigator.credentials.get({publicKey});
          }

          const payload = {
            reference,
            client_data: encode(credential.response.clientDataJSON),
            ...setup
          };
          if (registration) {
            payload.attestation = encode(credential.response.attestationObject);
          } else {
            payload.credential_id = encode(credential.rawId);
            payload.authenticator_data = encode(credential.response.authenticatorData);
            payload.signature = encode(credential.response.signature);
          }

          const result = await post(path + "/finish", payload);
          if (claim && result.method === "passkey") {
            const back = query.get("return") || "";
            location.replace(/^\/account\/agents\/connect\/[A-Za-z0-9_-]{1,64}$/.test(back)
              ? back : registration.dataset.connections === "true" ? "/connections" : "/inbox");
          } else if (registration && result.registered) {
            status.textContent = "Passkey saved.";
          } else if (transaction && result.transaction === transaction) {
            location.replace("harklight://sign-in?transaction=" + encodeURIComponent(transaction));
          } else if (result.method === "passkey") {
            button.dispatchEvent(new CustomEvent("harklight-passkey-complete"));
          }
        } catch (_) {
          status.textContent = registration
            ? "Passkey setup could not be completed."
            : "Passkey sign-in could not be completed. You can use a one-time code.";
        } finally {
          button.disabled = false;
        }
      });
    })();
    """
  end
end
