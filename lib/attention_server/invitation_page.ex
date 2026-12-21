defmodule AttentionServer.InvitationPage do
  @moduledoc false

  # The page an invited person's link opens. Each way to sign in is its own
  # section: the invitation names the account, the section proves who they are.

  alias AttentionServer.ConnectionsSignInPage

  def html(company? \\ false) do
    ConnectionsSignInPage.html(
      """
      <p id="invitation" role="status">Checking your invitation…</p>
      <button class="primary" id="join-passkey" type="button" hidden>Create a passkey</button>
      #{if company?, do: ~s(<button class="primary" id="join-company" type="button" hidden>Join with company sign-in</button>), else: ""}
      <p id="join-status" role="status"></p>
      <noscript>Enable JavaScript to create your account.</noscript>
      """,
      ~s(<script src="/invitation.js" defer></script>),
      title: "Create your Harklight account",
      heading: "Create your Harklight account"
    )
  end

  def script do
    ~S"""
    (() => {
      const invitation = document.getElementById("invitation");
      const passkey = document.getElementById("join-passkey");
      const company = document.getElementById("join-company");
      const status = document.getElementById("join-status");
      const token = location.hash.slice(1);
      const gone = "This invitation was already used or cancelled. Ask your administrator for a new one.";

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
          body: JSON.stringify({token, ...body})
        });
        if (response.status === 410) throw new Error(gone);
        if (!response.ok) throw new Error("");
        return response.json();
      };

      post("/invitation/open", {}).then(({name}) => {
        invitation.textContent = "You are joining as " + name + ".";
        if (company) company.hidden = false;
        if (window.PublicKeyCredential) {
          passkey.hidden = false;
        } else {
          status.textContent = company ? "Use company sign-in, or open the link in a browser that supports passkeys." : "This browser can’t create a passkey. Open the link in another browser.";
        }
      }).catch(error => {
        invitation.textContent = error.message || "The invitation could not be checked. Open the link again.";
      });

      company?.addEventListener("click", async () => {
        status.textContent = "";
        try {
          const {url} = await post("/invitation/company", {});
          location.assign(url);
        } catch (error) {
          status.textContent = error.message || "Company sign-in could not start. Try again.";
        }
      });

      passkey.addEventListener("click", async () => {
        passkey.disabled = true;
        status.textContent = "";
        try {
          const {reference, publicKey} = await post("/invitation/passkey/options", {});
          publicKey.challenge = decode(publicKey.challenge);
          publicKey.user.id = decode(publicKey.user.id);
          const credential = await navigator.credentials.create({publicKey});
          await post("/invitation/passkey/finish", {
            reference,
            client_data: encode(credential.response.clientDataJSON),
            attestation: encode(credential.response.attestationObject)
          });
          location.replace("/inbox");
        } catch (error) {
          status.textContent = error.message === gone ? gone : "Passkey setup could not be completed. Try again.";
        } finally {
          passkey.disabled = false;
        }
      });
    })();
    """
  end
end
