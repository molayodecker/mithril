defmodule Mithril.ScheduledJobs.CleanerApplicationOpsRemindersTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Mithril.Repo
  alias Mithril.ScheduledJobs.CleanerApplicationOpsReminders

  setup do
    :ok = Sandbox.checkout(Repo)

    previous = %{
      support_ops_slack_webhook_url:
        Application.get_env(:mithril, :support_ops_slack_webhook_url),
      support_ops_req_options: Application.get_env(:mithril, :support_ops_req_options),
      support_ops_sms_enabled: Application.get_env(:mithril, :support_ops_sms_enabled),
      support_ops_emails: Application.get_env(:mithril, :support_ops_emails)
    }

    Application.put_env(
      :mithril,
      :support_ops_slack_webhook_url,
      "https://hooks.slack.com/services/test/test/test"
    )

    Application.put_env(:mithril, :support_ops_req_options, plug: {Req.Test, __MODULE__})
    Application.put_env(:mithril, :support_ops_sms_enabled, false)
    Application.put_env(:mithril, :support_ops_emails, [])

    on_exit(fn ->
      Enum.each(previous, fn {key, value} ->
        if value == nil do
          Application.delete_env(:mithril, key)
        else
          Application.put_env(:mithril, key, value)
        end
      end)
    end)

    create_tables!()
    :ok
  end

  test "slack reminders use uuid text and stamp the rows" do
    application_id = Ecto.UUID.generate()
    draft_id = Ecto.UUID.generate()
    user_id = Ecto.UUID.generate()
    old = DateTime.add(DateTime.utc_now(), -72 * 3600, :second)
    parent = self()

    Repo.query!(
      """
      INSERT INTO public.cleaner_applications
        (id, name, email, phone, status, updated_at)
      VALUES ($1, 'Ama Mensah', 'ama@example.com', '+233240000000', 'pending', $2)
      """,
      [Ecto.UUID.dump!(application_id), old]
    )

    Repo.query!(
      """
      INSERT INTO public.cleaner_application_drafts
        (id, user_id, email, current_step, updated_at)
      VALUES ($1, $2, 'draft@example.com', 'phone', $3)
      """,
      [Ecto.UUID.dump!(draft_id), Ecto.UUID.dump!(user_id), old]
    )

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      send(parent, {:slack, Jason.decode!(raw)})
      Req.Test.json(conn, %{ok: true})
    end)

    assert :ok = CleanerApplicationOpsReminders.run()

    assert_receive {:slack, pending}
    assert slack_body(pending) =~ "Application ID: #{application_id}"
    assert_receive {:slack, draft}
    assert slack_body(draft) =~ "Draft ID: #{draft_id}"
    assert slack_body(draft) =~ "User ID: #{user_id}"

    assert %{rows: [[true]]} =
             Repo.query!(
               "SELECT ops_pending_review_reminder_sent_at IS NOT NULL FROM public.cleaner_applications"
             )

    assert %{rows: [[true]]} =
             Repo.query!(
               "SELECT ops_stale_draft_reminder_sent_at IS NOT NULL FROM public.cleaner_application_drafts"
             )

    assert :ok = CleanerApplicationOpsReminders.run()
    refute_receive {:slack, _}, 50
  end

  test "a draft saved during Slack delivery remains eligible after it goes stale again" do
    draft_id = Ecto.UUID.bingenerate()
    old = DateTime.add(DateTime.utc_now(), -72 * 3600, :second)

    Repo.query!(
      "INSERT INTO public.cleaner_application_drafts (id, updated_at) VALUES ($1, $2)",
      [draft_id, old]
    )

    Req.Test.expect(__MODULE__, fn conn ->
      Repo.query!(
        "UPDATE public.cleaner_application_drafts SET updated_at = now() WHERE id = $1",
        [draft_id]
      )

      Req.Test.json(conn, %{ok: true})
    end)

    assert :ok = CleanerApplicationOpsReminders.run()

    assert %{rows: [[nil]]} =
             Repo.query!(
               """
               SELECT ops_stale_draft_reminder_sent_at
               FROM public.cleaner_application_drafts
               WHERE id = $1
               """,
               [draft_id]
             )
  end

  defp slack_body(%{"blocks" => blocks}) do
    Enum.find_value(blocks, "", fn
      %{"type" => "section", "text" => %{"text" => text}} -> text
      _other -> nil
    end)
  end

  defp create_tables! do
    Repo.query!("DROP TABLE IF EXISTS public.cleaner_applications")
    Repo.query!("DROP TABLE IF EXISTS public.cleaner_application_drafts")

    Repo.query!("""
    CREATE TABLE public.cleaner_applications (
      id uuid PRIMARY KEY,
      name text,
      email text,
      phone text,
      status text NOT NULL,
      updated_at timestamptz NOT NULL,
      ops_pending_review_reminder_sent_at timestamptz
    )
    """)

    Repo.query!("""
    CREATE TABLE public.cleaner_application_drafts (
      id uuid PRIMARY KEY,
      user_id uuid,
      email text,
      current_step text,
      updated_at timestamptz NOT NULL,
      ops_stale_draft_reminder_sent_at timestamptz
    )
    """)
  end
end
