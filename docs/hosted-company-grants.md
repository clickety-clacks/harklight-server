# Hosted company grant compatibility

The trusted Hosted listener accepts `company` alongside `google`, `apple`,
`email_code` and `passkey` in existing session grants. Hosted validates the
company identity and chooses the existing person before requesting a grant.
Server performs no company identity lookup and adds no sign-in route.

Browser continuation (including agent approval) uses `POST /session-grants`
with `{"purpose":"browser","person_id":"…","transaction":"…","method":"company"}`.
The 200 response is `{"grant":"…"}`. `POST /session-grants/redeem` takes
`{"grant":"…","transaction":"…"}` and returns 200 `{"method":"company"}`
with the existing secure, HttpOnly, SameSite=Lax browser session cookie.
Transaction binding, single consumption and session persistence are unchanged.

Native continuation first creates a verifier-bound transaction through
`POST /v2/auth/transactions`. Hosted sends `POST /session-grants` with
`{"purpose":"app","person_id":"…","transaction":"…","method":"company"}`;
the 200 response is `{"transaction":"…"}`. The app redeems through the existing
`POST /v2/auth/sign-in` verifier and signed device proof request. The 200
response contains `person_id`, `device_id`, `method: "company"` and `duplicate`.
An identical retry preserves the method and device and sets `duplicate: true`.

This is grant compatibility only. Discovery defaults and configured method
visibility are unchanged; company sign-in is not activated or advertised.
App support for the new method value is a separate prerequisite before live use.
Self-hosted grants remain unavailable. No store migration is required.

Regression evidence lives in `test/browser_auth_test.exs` and
`test/native_sign_in_test.exs`: each existing and new method traverses the
Hosted grant and redemption handlers, including transaction/proof refusal,
restart, replay and session use. Existing discovery/configuration tests in
`test/native_sign_in_test.exs` retain the visible method contract.

The hosted agent connect test also exercises a stand-in Hosted company browser
grant, session resolution, and the existing agent approval continuation.

Locking a Hosted account for a company or administrator reason is described in
`docs/hosted-company-locks.md`.
