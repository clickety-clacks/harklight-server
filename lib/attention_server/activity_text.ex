defmodule AttentionServer.ActivityText do
  @moduledoc """
  How a line of `AttentionServer.ActivityLog` reads: one plain sentence, on the
  Activity page and in the saved copy.
  """

  @doc "\"Not known\" only when the Server could not tell who it was."
  def who(row), do: known(row.actor_name, row.actor_person_id) || "Not known"

  # A known person without a name is told apart by the start of their id.
  defp known(nil, nil), do: nil
  defp known(nil, id), do: "No name yet " <> String.slice(id, 0, 8)
  defp known(name, _id), do: name

  def sentence(%{kind: "sign_in"} = row), do: signed_in(row.method, row.detail)
  def sentence(%{kind: "sign_in_failed"} = row), do: "Sign-in failed: " <> failure(row.method, row.detail)
  def sentence(%{kind: "device_approved"} = row), do: named("Approved a new device", row.target_device_name)
  def sentence(%{kind: "device_declined"} = row), do: named("Declined a new device", row.target_device_name)
  def sentence(%{kind: "device_removed"} = row), do: named("Removed a device", row.target_device_name)

  def sentence(%{kind: "device_renamed"} = row) do
    was = if row.detail, do: " (" <> row.detail <> ")", else: ""
    named("Renamed a device", row.target_device_name) <> was
  end

  def sentence(%{kind: "settings_changed"} = row),
    do: named("Changed a setting", row.detail && capitalize(row.detail))

  def sentence(%{kind: "person_invited"} = row), do: "Invited " <> person(row)
  def sentence(%{kind: "invitation_cancelled"} = row), do: "Cancelled the invitation for " <> person(row)
  def sentence(%{kind: "person_joined"}), do: "Joined from an invitation"
  def sentence(%{kind: "person_renamed"} = row), do: "Changed " <> person(row) <> "’s name"
  def sentence(%{kind: "person_locked_out"} = row), do: "Locked out " <> person(row)
  def sentence(%{kind: "person_let_back_in"} = row), do: "Let " <> person(row) <> " back in"
  def sentence(%{kind: "person_deleted"} = row), do: "Deleted " <> person(row) <> "’s account"
  def sentence(%{kind: "administrator_added"} = row), do: "Made " <> person(row) <> " an administrator"

  def sentence(%{kind: "administrator_removed"} = row),
    do: "Removed " <> person(row) <> " as an administrator"

  # A kind added later still reads as words.
  def sentence(row),
    do: named(capitalize(String.replace(row.kind, "_", " ")), about(row) || row.detail)

  defp named(text, nil), do: text
  defp named(text, name), do: text <> ": " <> name

  @doc "The person a line is about, or nil."
  def about(row), do: known(row.target_name, row.target_person_id)

  defp person(row), do: about(row) || "a person"

  defp capitalize(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp capitalize(text), do: text

  defp signed_in("passkey", _), do: "Signed in with a passkey"
  defp signed_in("one-time code", _), do: "Signed in with a one-time code"
  defp signed_in("first passkey set-up", _), do: "Signed in by setting up a first passkey"
  defp signed_in("one-use link", _), do: "Signed in with a one-use link"
  defp signed_in("app", nil), do: "Signed in on the app"
  defp signed_in("app", how), do: "Signed in on the app " <> how
  defp signed_in(method, _), do: named("Signed in", method)

  defp failure("one-time code", "refused"), do: "wrong one-time code"
  defp failure("passkey", "refused"), do: "passkey not accepted"
  defp failure("first passkey set-up", "refused"), do: "passkey set-up not accepted"
  defp failure("one-use link", "expired or used"), do: "one-use link expired or already used"
  defp failure("app", "refused"), do: "app sign-in not accepted"

  defp failure("passkey", "refused in the app's sign-in"), do: "passkey not accepted in the app"

  defp failure("one-time code", "refused in the app's sign-in"),
    do: "wrong one-time code in the app"

  defp failure(method, detail),
    do: [method, detail] |> Enum.reject(&is_nil/1) |> Enum.join(", ")
end
