defmodule Mithril.DirectContractsTest do
  use ExUnit.Case, async: false

  alias Mithril.DirectAdminMoneyFixtures, as: Fixtures
  alias Mithril.DirectContracts
  alias Mithril.DirectContracts.Calendar
  alias Mithril.DirectContracts.Letter
  alias Mithril.Repo
  alias Mithril.WhatsApp.ContractLetterTemplate
  alias Mithril.WhatsApp.WorkerAddedTemplate
  alias Mithril.WhatsApp.WorkerRemovedTemplate

  setup do
    Fixtures.checkout!()
    install_contracts!()
    :ok
  end

  test "a note cannot overflow saved custom wording" do
    clauses =
      for i <- 1..24 do
        %{"title" => "Clause #{i}", "body" => "Agreed term #{i}"}
      end

    content = %{"preamble" => "Custom agreement", "clauses" => clauses}

    assert {:error, :invalid_request} =
             Letter.resolve_wording(nil, content, {:set, "Breakfast included"}, :keep)

    assert {:ok, {nil, ^content}} =
             Letter.resolve_wording(nil, content, :keep, :keep)
  end

  test "an additional term longer than storage limit is rejected" do
    content = %{
      "preamble" => "Custom agreement",
      "clauses" => [%{"title" => "Additional term", "body" => String.duplicate("x", 501)}]
    }

    assert {:error, :invalid_request} =
             Letter.resolve_wording(nil, nil, :keep, {:set, content})

    accepted = put_in(content, ["clauses", Access.at(0), "body"], String.duplicate("x", 500))

    assert {:ok, {note, _}} = Letter.resolve_wording(nil, nil, :keep, {:set, accepted})
    assert String.length(note) == 500
  end

  test "the service agreement can leave out invoices" do
    contract = %{
      created_at: ~U[2026-01-02 08:00:00Z],
      include_invoices: false,
      name: "Client",
      monthly_fee_minor: 400_000,
      currency: "GHS",
      billing_contact: nil,
      phone: nil,
      email: nil
    }

    preview = Letter.preview(contract, [])
    refute Enum.any?(preview["clauses"], &(&1["title"] == "Invoices"))
    assert length(preview["clauses"]) == 11

    whole = Enum.find(preview["clauses"], &(&1["title"] == "The whole agreement"))
    refute whole["body"] =~ "invoices issued"
  end

  test "an extra sentence is inserted before the whole agreement" do
    contract = %{
      created_at: ~U[2026-01-02 08:00:00Z],
      name: "Client",
      monthly_fee_minor: 400_000,
      currency: "GHS",
      billing_contact: nil,
      phone: nil,
      email: nil,
      letter_note: "  The worker also cooks breakfast.  "
    }

    preview = Letter.preview(contract, [])
    titles = Enum.map(preview["clauses"], & &1["title"])
    note = Enum.find(preview["clauses"], &(&1["title"] == "Additional term"))

    assert Enum.at(titles, -2) == "Additional term"
    assert List.last(titles) == "The whole agreement"
    assert note["body"] == "The worker also cooks breakfast."

    blank = Letter.preview(%{contract | letter_note: "   "}, [])
    refute Enum.any?(blank["clauses"], &(&1["title"] == "Additional term"))

    worker = %{
      started_at: ~D[2026-10-15],
      worker_name: "Ama Owusu",
      role_label: "Househelp",
      phone: nil,
      email: nil,
      monthly_pay_minor: 120_000,
      weekly_advance_minor: 0
    }

    engagement = Letter.worker_letter(contract, worker)
    refute Enum.any?(engagement["clauses"], &(&1["title"] == "Additional term"))
  end

  test "the service agreement uses the chosen start date" do
    contract = %{
      created_at: ~U[2026-01-02 08:00:00Z],
      start_on: ~D[2026-03-15],
      name: "Client",
      monthly_fee_minor: 400_000,
      currency: "GHS",
      billing_contact: nil,
      phone: nil,
      email: nil
    }

    preview = Letter.preview(contract, [])
    assert preview["startOn"] == "2026-03-15"
    assert Enum.any?(preview["clauses"], &String.contains?(&1["body"], "15 Mar 2026"))
  end

  test "removing an earlier invoice does not reuse an existing invoice number" do
    admin_id = Fixtures.insert_user!("admin")

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Numbered Invoice Client",
               "kind" => "person",
               "monthlyFeeMinor" => 100_000
             })

    for {month, number} <- [{~D[2026-01-01], "INV-2026-001"}, {~D[2026-02-01], "INV-2026-002"}] do
      Repo.query!(
        """
        INSERT INTO public.direct_contract_invoices
          (contract_id, period_month, invoice_no, public_token, issued_on, due_on, style, total_minor, created_by)
        VALUES ($1, $2, $3, $4, CURRENT_DATE, CURRENT_DATE, 'one_line', 100000, $5)
        """,
        [
          Ecto.UUID.dump!(contract_id),
          month,
          number,
          Ecto.UUID.generate(),
          Ecto.UUID.dump!(admin_id)
        ]
      )
    end

    # Simulate the migration initializing the counter from pre-existing invoices.
    Repo.query!("SELECT setval('public.direct_contract_invoice_no_seq', 2)")

    %{rows: [[old_id]]} =
      Repo.query!(
        "SELECT id::text FROM public.direct_contract_invoices WHERE invoice_no = 'INV-2026-001'"
      )

    assert {:ok, _} = DirectContracts.remove_invoice(admin_id, contract_id, old_id)

    # This exercises the allocator without depending on a configured outbound provider.
    assert {:error, :missing_email} =
             DirectContracts.send_invoice(admin_id, contract_id, %{
               "month" => "2026-01",
               "style" => "one_line",
               "channel" => "email"
             })

    %{rows: [[new_number]]} =
      Repo.query!(
        "SELECT invoice_no FROM public.direct_contract_invoices WHERE contract_id = $1 AND period_month = '2026-01-01'",
        [Ecto.UUID.dump!(contract_id)]
      )

    refute new_number in ["INV-2026-001", "INV-2026-002"]
  end

  test "an invoice cannot be removed while delivery is claimed" do
    admin_id = Fixtures.insert_user!("admin")

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Delivery Client",
               "kind" => "person",
               "monthlyFeeMinor" => 100_000
             })

    invoice_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO public.direct_contract_invoices
        (id, contract_id, period_month, invoice_no, public_token, issued_on, due_on, style, total_minor, created_by, sending_at)
      VALUES ($1, $2, CURRENT_DATE, $3, $4, CURRENT_DATE, CURRENT_DATE, 'one_line', 100000, $5, now())
      """,
      [
        Ecto.UUID.dump!(invoice_id),
        Ecto.UUID.dump!(contract_id),
        "INV-CLAIM-#{invoice_id}",
        Ecto.UUID.generate(),
        Ecto.UUID.dump!(admin_id)
      ]
    )

    assert {:error, :invoice_delivery_in_progress} =
             DirectContracts.remove_invoice(admin_id, contract_id, invoice_id)

    assert Repo.query!("SELECT count(*) FROM public.direct_contract_invoices WHERE id = $1", [
             Ecto.UUID.dump!(invoice_id)
           ]).rows == [[1]]
  end

  test "the service agreement starts on the day the contract was created when no start date is set" do
    contract = %{
      created_at: ~U[2026-01-02 08:00:00Z],
      start_on: nil,
      name: "Client",
      monthly_fee_minor: 400_000,
      currency: "GHS",
      billing_contact: nil,
      phone: nil,
      email: nil
    }

    preview = Letter.preview(contract, [])
    assert preview["startOn"] == "2026-01-02"
    assert Enum.any?(preview["clauses"], &String.contains?(&1["body"], "2 Jan 2026"))
  end

  test "worker letter starts on assignment date, not original contract date" do
    contract = %{created_at: ~D[2026-01-01], name: "Client", currency: "GHS"}

    worker = %{
      started_at: ~D[2026-10-15],
      worker_name: "Ama Owusu",
      role_label: "Househelp",
      phone: nil,
      email: nil,
      monthly_pay_minor: 120_000,
      weekly_advance_minor: 0
    }

    letter = Letter.worker_letter(contract, worker)
    assert letter["startOn"] == "2026-10-15"
    assert Enum.any?(letter["clauses"], &String.contains?(&1["body"], "15 Oct 2026"))
  end

  test "the service agreement whatsapp template opens the client letter" do
    previous = Application.get_env(:mithril, :direct_public_url)
    Application.put_env(:mithril, :direct_public_url, "https://direct.tryinstaclean.com")

    on_exit(fn ->
      if previous == nil do
        Application.delete_env(:mithril, :direct_public_url)
      else
        Application.put_env(:mithril, :direct_public_url, previous)
      end
    end)

    definition = ContractLetterTemplate.definition()
    action = hd(definition["types"]["twilio/call-to-action"]["actions"])
    token = "a1b2c3d4e5f6789012345678abcdef0123456789abcdef0123456789abcdef01"
    url = "https://direct.tryinstaclean.com/letters/contract/#{token}"

    assert definition["friendly_name"] == "instaclean_service_agreement"

    assert String.ends_with?(
             definition["types"]["twilio/call-to-action"]["body"],
             "Tap below to view it."
           )

    assert action["title"] == "View agreement"
    assert action["url"] == "https://direct.tryinstaclean.com/{{4}}"
    assert ContractLetterTemplate.path(url) == "letters/contract/#{token}"

    assert ContractLetterTemplate.path("https://direct.tryinstaclean.com/letters/worker/#{token}") ==
             nil

    assert ContractLetterTemplate.variables(%{
             "customerName" => " Esi\nMensah ",
             "letterNo" => "LTR-2026-001",
             "amountLabel" => "GHS 4,000.00",
             "path" => "letters/contract/#{token}"
           }) == %{
             "1" => "Esi Mensah",
             "2" => "LTR-2026-001",
             "3" => "GHS 4,000.00",
             "4" => "letters/contract/#{token}"
           }

    assert ContractLetterTemplate.customer_name(%{
             "clientName" => "Ama Mensah",
             "billingContact" => "0243558645"
           }) == "Ama Mensah"
  end

  test "the worker added whatsapp template names the worker, role, and client" do
    definition = WorkerAddedTemplate.definition()

    assert definition["friendly_name"] == "instaclean_worker_added"
    assert definition["types"]["twilio/text"]["body"] == WorkerAddedTemplate.body()

    assert String.ends_with?(
             WorkerAddedTemplate.body(),
             "Open the Instaclean app to see your assignment."
           )

    assert WorkerAddedTemplate.variables(%{
             "workerName" => " Ama\nOwusu ",
             "roleLabel" => "Househelp",
             "clientName" => "Kofi Mensah Holdings"
           }) == %{
             "1" => "Ama Owusu",
             "2" => "Househelp",
             "3" => "Kofi Mensah Holdings"
           }
  end

  test "the worker removed whatsapp template names the worker, role, and client" do
    definition = WorkerRemovedTemplate.definition()

    assert definition["friendly_name"] == "instaclean_worker_removed"
    assert definition["types"]["twilio/text"]["body"] == WorkerRemovedTemplate.body()

    assert WorkerRemovedTemplate.readable(" Rebecca\nDompreh ", "Househelp", "SPECTRA SV GROUP") ==
             "Hello Rebecca Dompreh, Instaclean has taken you off the SPECTRA SV GROUP contract. You were the Househelp there, and your Instaclean account stays open."
  end

  test "a weekly advance credits the wallet, payday pays the remainder, and the loan book stays empty" do
    admin_id = Fixtures.insert_user!("admin")
    stranger_id = Fixtures.insert_user!()
    today = Date.utc_today()
    weekday = if Date.day_of_week(today) == 7, do: 0, else: Date.day_of_week(today)
    week = today

    worker_id = named_worker!("Ama Owusu")
    other_id = named_worker!("Abena Asante")

    assert {:error, :forbidden} =
             DirectContracts.create(stranger_id, %{
               "name" => "Kofi Mensah Holdings",
               "kind" => "company",
               "monthlyFeeMinor" => 400_000
             })

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Kofi Mensah Holdings",
               "kind" => "company",
               "billingContact" => "Esi Mensah",
               "phone" => "+233245550142",
               "email" => "accounts@kmholdings.com.gh",
               "monthlyFeeMinor" => 400_000
             })

    assert {:ok, %{"id" => ama_id}} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerId" => worker_id,
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 120_000,
               "clientRateMinor" => 200_000,
               "weeklyAdvanceMinor" => 20_000,
               "advanceWeekday" => weekday,
               "advanceMode" => "automatic"
             })

    assert {:ok, _} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerId" => other_id,
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 130_000,
               "clientRateMinor" => 200_000,
               "weeklyAdvanceMinor" => 20_000,
               "advanceWeekday" => weekday,
               "advanceMode" => "manual"
             })

    assert :ok = DirectContracts.pay_automatic_advances()

    assert {:ok, %{"paidCount" => 0, "totalMinor" => 0}} =
             DirectContracts.pay_automatic_advances() |> normalize_automatic()

    assert {:error, :advance_already_paid} =
             DirectContracts.pay_advance(admin_id, contract_id, %{
               "assignmentId" => ama_id,
               "weekOn" => Date.to_iso8601(week)
             })

    [[balance]] =
      Repo.query!("SELECT balance_subunit FROM public.wallets WHERE user_id = $1", [
        Ecto.UUID.dump!(worker_id)
      ]).rows

    assert balance == 20_000
    assert Repo.query!("SELECT count(*) FROM public.worker_loan_accounts").rows == [[0]]

    month = Calendar.month_key(Calendar.period_start(today))

    assert {:ok, payday} = DirectContracts.run_payday(admin_id, contract_id, %{"month" => month})
    assert payday["totalNetMinor"] == 120_000 - 20_000 + 130_000

    assert {:error, :payday_already_run} =
             DirectContracts.run_payday(admin_id, contract_id, %{"month" => month})

    [[balance]] =
      Repo.query!("SELECT balance_subunit FROM public.wallets WHERE user_id = $1", [
        Ecto.UUID.dump!(worker_id)
      ]).rows

    assert balance == 120_000

    assert {:ok, _} =
             DirectContracts.update_assignment(admin_id, contract_id, ama_id, %{
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 120_000,
               "clientRateMinor" => 1,
               "weeklyAdvanceMinor" => 20_000,
               "advanceWeekday" => weekday,
               "advanceMode" => "automatic"
             })

    assert {:error, :client_rates_mismatch} =
             DirectContracts.send_invoice(admin_id, contract_id, %{
               "month" => month,
               "style" => "per_worker",
               "channel" => "email"
             })

    assert {:ok, _} =
             DirectContracts.update_assignment(admin_id, contract_id, ama_id, %{
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 120_000,
               "clientRateMinor" => 200_000,
               "weeklyAdvanceMinor" => 20_000,
               "advanceWeekday" => weekday,
               "advanceMode" => "automatic"
             })

    Application.put_env(:mithril, :resend_api_key, "re_test")
    Application.put_env(:mithril, :resend_req_options, plug: {Req.Test, Mithril.DirectContracts})

    Req.Test.stub(Mithril.DirectContracts, fn conn ->
      Req.Test.json(conn, %{"id" => "email_1"})
    end)

    assert {:ok,
            %{
              "invoiceNo" => invoice_no,
              "channel" => "email",
              "sent" => true,
              "totalMinor" => 400_000
            }} =
             DirectContracts.send_invoice(admin_id, contract_id, %{
               "month" => month,
               "style" => "per_worker",
               "channel" => "email"
             })

    assert invoice_no =~ "INV-"

    assert {:error, :invoice_already_sent} =
             DirectContracts.send_invoice(admin_id, contract_id, %{
               "month" => month,
               "style" => "one_line",
               "channel" => "email"
             })

    assert {:ok, detail} = DirectContracts.show(admin_id, contract_id, month)
    assert detail["advancesPaidMinor"] == 20_000
    assert detail["marginMinor"] == 400_000 - 250_000
    assert detail["paydayClosed"] == true
    assert detail["invoiceStatus"] == "sent_email"
    assert hd(detail["advances"])["reference"] =~ "WLT-"
    assert hd(detail["advances"])["paidByName"] == "Automatic · 06:00"
    assert detail["letterPreview"]["clientName"] == "Kofi Mensah Holdings"
    assert length(detail["letterPreview"]["clauses"]) == 12
    ending = Enum.find(detail["letterPreview"]["clauses"], &(&1["title"] == "Ending"))

    after_end =
      Enum.find(detail["letterPreview"]["clauses"], &(&1["title"] == "After the letter ends"))

    assert ending["body"] =~ "2 months"
    assert after_end["body"] =~ "6 months"
  end

  test "contract reviewers can pay advances without gaining unrelated wallet credit rights" do
    admin_id = Fixtures.insert_user!("admin")
    reviewer_id = Fixtures.insert_user!("reviewer")
    restricted_id = Fixtures.insert_user!("reviewer")
    legacy_id = Fixtures.insert_user!("reviewer")
    worker_id = named_worker!("Contract worker")
    today = Date.utc_today()
    weekday = rem(Date.day_of_week(today), 7)

    for {id, desk} <- [{reviewer_id, "contracts"}, {restricted_id, "billing"}] do
      Repo.query!("INSERT INTO public.user_roles (user_id, role_id) VALUES ($1, $2)", [
        Ecto.UUID.dump!(id),
        desk
      ])
    end

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Reviewer payouts client",
               "kind" => "company",
               "monthlyFeeMinor" => 100_000
             })

    assert {:ok, %{"id" => assignment_id}} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerId" => worker_id,
               "roleLabel" => "Housekeeper",
               "monthlyPayMinor" => 50_000,
               "clientRateMinor" => 60_000,
               "weeklyAdvanceMinor" => 10_000,
               "advanceWeekday" => weekday,
               "advanceMode" => "manual"
             })

    assert {:error, :forbidden} = DirectContracts.show(restricted_id, contract_id, nil)
    assert {:ok, _} = DirectContracts.show(reviewer_id, contract_id, nil)
    assert {:ok, _} = DirectContracts.show(legacy_id, contract_id, nil)

    assert {:error, :forbidden} =
             DirectContracts.pay_advance(restricted_id, contract_id, %{
               "assignmentId" => assignment_id,
               "weekOn" => Date.to_iso8601(today)
             })

    assert {:ok, _} =
             DirectContracts.pay_advance(reviewer_id, contract_id, %{
               "assignmentId" => assignment_id,
               "weekOn" => Date.to_iso8601(today)
             })

    assert Repo.query!(
             "SELECT count(*) FROM public.admin_wallet_credits WHERE recorded_by = $1",
             [
               Ecto.UUID.dump!(reviewer_id)
             ]
           ).rows == [[1]]

    assert Repo.query!("SELECT public.admin_cash_payout_recorder_is_allowed($1::uuid)", [
             Ecto.UUID.dump!(reviewer_id)
           ]).rows == [[false]]
  end

  @signature "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

  test "Instaclean and the client can sign the service agreement" do
    admin_id = Fixtures.insert_user!("admin")
    stranger_id = Fixtures.insert_user!()
    worker_id = named_worker!("Ama Owusu")

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Signed Household",
               "kind" => "person",
               "phone" => "+233245550142",
               "email" => "signed@example.com",
               "monthlyFeeMinor" => 200_000
             })

    assert {:error, :invalid_request} =
             DirectContracts.sign_provider(admin_id, contract_id, %{
               "signerName" => "Abena Quaye",
               "signature" => "not-a-signature"
             })

    assert {:error, :forbidden} =
             DirectContracts.sign_provider(stranger_id, contract_id, %{
               "signerName" => "Abena Quaye",
               "signature" => @signature
             })

    assert {:ok, _} =
             DirectContracts.sign_provider(admin_id, contract_id, %{
               "signerName" => "Abena Quaye",
               "signature" => @signature
             })

    assert {:error, :letter_already_signed} =
             DirectContracts.sign_provider(admin_id, contract_id, %{
               "signerName" => "Someone Else",
               "signature" => @signature
             })

    assert {:ok, detail} = DirectContracts.show(admin_id, contract_id, nil)
    assert detail["letterPreview"]["providerSignature"]["signerName"] == "Abena Quaye"
    assert detail["letterPreview"]["providerSignature"]["signature"] == @signature
    assert detail["letterPreview"]["counterpartySignature"] == nil

    assert {:ok, _} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerId" => worker_id,
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 80_000,
               "clientRateMinor" => 200_000,
               "advanceMode" => "manual"
             })

    Application.put_env(:mithril, :resend_api_key, "re_test")
    Application.put_env(:mithril, :resend_req_options, plug: {Req.Test, Mithril.DirectContracts})

    Req.Test.stub(Mithril.DirectContracts, fn conn ->
      Req.Test.json(conn, %{"id" => "email_signed_letter"})
    end)

    assert {:ok, %{"viewUrl" => view_url}} =
             DirectContracts.send_letter(admin_id, contract_id, %{"channel" => "email"})

    token = view_url |> String.split("/") |> List.last()
    assert {:ok, letter} = DirectContracts.public_letter(token)
    assert letter["providerSignature"]["signerName"] == "Abena Quaye"
    assert letter["counterpartySignature"] == nil

    assert {:ok, signed} =
             DirectContracts.sign_public_letter(token, %{
               "signerName" => "Signed Household",
               "signature" => @signature
             })

    assert signed["counterpartySignature"]["signerName"] == "Signed Household"

    assert {:ok, signed_detail} = DirectContracts.show(admin_id, contract_id, nil)

    assert signed_detail["letterPreview"]["counterpartySignature"]["signerName"] ==
             "Signed Household"

    assert hd(signed_detail["letters"])["clientSigned"] == true
    assert hd(signed_detail["letters"])["clientSignerName"] == "Signed Household"

    # Sending the same agreement again keeps the signature she already gave.
    assert {:ok, %{"viewUrl" => resent_url}} =
             DirectContracts.send_letter(admin_id, contract_id, %{"channel" => "email"})

    resent_token = resent_url |> String.split("/") |> List.last()
    assert {:ok, resent} = DirectContracts.public_letter(resent_token)
    assert resent["counterpartySignature"]["signerName"] == "Signed Household"

    assert {:ok, resent_detail} = DirectContracts.show(admin_id, contract_id, nil)

    assert resent_detail["letterPreview"]["counterpartySignature"]["signerName"] ==
             "Signed Household"

    # Saving the same agreement again keeps this letter and the signature on it.
    assert {:ok, _} = DirectContracts.save_letter(admin_id, contract_id)
    assert {:ok, draft_detail} = DirectContracts.show(admin_id, contract_id, nil)

    assert draft_detail["letterPreview"]["counterpartySignature"]["signerName"] ==
             "Signed Household"

    assert hd(draft_detail["letters"])["clientSigned"] == true

    # Editing live terms must not imply that the client signed the new terms.
    assert {:ok, _} =
             DirectContracts.update_client(admin_id, contract_id, %{
               "name" => "Signed Household",
               "kind" => "person",
               "phone" => "+233245550142",
               "email" => "signed@example.com",
               "monthlyFeeMinor" => 250_000
             })

    assert {:ok, edited_detail} = DirectContracts.show(admin_id, contract_id, nil)
    assert edited_detail["letterPreview"]["monthlyFeeMinor"] == 250_000
    assert edited_detail["letterPreview"]["counterpartySignature"] == nil
    assert hd(edited_detail["letters"])["clientSigned"] == true

    # A subsequent unsigned snapshot supersedes the earlier signed letter.
    assert {:ok, _} = DirectContracts.save_letter(admin_id, contract_id)
    assert {:ok, newer_detail} = DirectContracts.show(admin_id, contract_id, nil)
    assert newer_detail["letterPreview"]["counterpartySignature"] == nil
    assert hd(newer_detail["letters"])["clientSigned"] == false

    # Lexicographic ordering puts 999 after 1000; creation order must win.
    Repo.query!(
      """
      UPDATE public.direct_contract_letters AS letter
      SET letter_no = numbered.letter_no
      FROM (
        SELECT id,
               CASE
                 WHEN id = (
                   SELECT id
                   FROM public.direct_contract_letters
                   WHERE contract_id = $1 AND client_signed_at IS NULL
                   ORDER BY created_at DESC
                   LIMIT 1
                 ) THEN 'LTR-2099-1000'
                 ELSE 'LTR-2099-' || lpad(row_number() OVER (ORDER BY created_at, id)::text, 3, '0')
               END AS letter_no
        FROM public.direct_contract_letters
        WHERE contract_id = $1
      ) AS numbered
      WHERE letter.id = numbered.id
      """,
      [Ecto.UUID.dump!(contract_id)]
    )

    assert {:ok, numbered_detail} = DirectContracts.show(admin_id, contract_id, nil)
    assert hd(numbered_detail["letters"])["letterNo"] == "LTR-2099-1000"
    assert numbered_detail["letterPreview"]["counterpartySignature"] == nil

    assert {:error, :letter_already_signed} =
             DirectContracts.sign_public_letter(token, %{
               "signerName" => "Signed Household",
               "signature" => @signature
             })

    [[worker_token]] =
      Repo.query!(
        """
        SELECT public_token FROM public.direct_contract_worker_letters
        WHERE contract_id = $1 AND sent_at IS NOT NULL
        ORDER BY created_at, id
        LIMIT 1
        """,
        [Ecto.UUID.dump!(contract_id)]
      ).rows

    assert {:ok, worker_letter} = DirectContracts.public_worker_letter(worker_token)
    assert worker_letter["providerSignature"]["signerName"] == "Abena Quaye"

    assert {:ok, signed_worker} =
             DirectContracts.sign_public_worker_letter(worker_token, %{
               "signerName" => "Ama Owusu",
               "signature" => @signature
             })

    assert signed_worker["counterpartySignature"]["signerName"] == "Ama Owusu"
  end

  test "a contract letter names the client, the workers, and the monthly fee" do
    admin_id = Fixtures.insert_user!("admin")
    stranger_id = Fixtures.insert_user!()
    today = Date.utc_today()
    weekday = if Date.day_of_week(today) == 7, do: 0, else: Date.day_of_week(today)

    assert {:ok, %{"id" => empty_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Empty Household",
               "kind" => "person",
               "monthlyFeeMinor" => 100_000
             })

    assert {:error, :letter_needs_worker} =
             DirectContracts.send_letter(admin_id, empty_id, %{"channel" => "email"})

    worker_id = named_worker!("Ama Owusu")
    other_id = named_worker!("Abena Asante")

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Kofi Mensah Holdings",
               "kind" => "company",
               "billingContact" => "Esi Mensah",
               "phone" => "+233245550142",
               "email" => "accounts@kmholdings.com.gh",
               "monthlyFeeMinor" => 400_000
             })

    assert {:error, :forbidden} =
             DirectContracts.send_letter(stranger_id, contract_id, %{"channel" => "email"})

    assert {:ok, %{"id" => househelp_assignment_id}} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerId" => worker_id,
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 120_000,
               "clientRateMinor" => 200_000,
               "weeklyAdvanceMinor" => 20_000,
               "advanceWeekday" => weekday,
               "advanceMode" => "manual"
             })

    assert {:ok, %{"id" => cook_assignment_id}} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerId" => other_id,
               "roleLabel" => "Cook",
               "monthlyPayMinor" => 130_000,
               "clientRateMinor" => 200_000,
               "advanceMode" => "manual"
             })

    Application.put_env(:mithril, :resend_api_key, "")

    assert {:error, :email_not_configured} =
             DirectContracts.send_letter(admin_id, contract_id, %{"channel" => "email"})

    assert {:ok, %{"letters" => []}} = DirectContracts.list_for_customer(worker_id)

    Application.put_env(:mithril, :resend_api_key, "re_test")
    Application.put_env(:mithril, :resend_req_options, plug: {Req.Test, Mithril.DirectContracts})

    Req.Test.stub(Mithril.DirectContracts, fn conn ->
      Req.Test.json(conn, %{"id" => "email_letter"})
    end)

    assert {:ok, %{"letterNo" => first_no, "sent" => true, "viewUrl" => view_url}} =
             DirectContracts.send_letter(admin_id, contract_id, %{"channel" => "email"})

    assert first_no =~ "LTR-"
    token = view_url |> String.split("/") |> List.last()
    assert {:ok, letter} = DirectContracts.public_letter(token)
    assert letter["clientName"] == "Kofi Mensah Holdings"
    assert letter["monthlyFeeMinor"] == 400_000

    assert Enum.sort_by(letter["workers"], & &1["workerName"]) == [
             %{"roleLabel" => "Cook", "workerName" => "Abena Asante"},
             %{"roleLabel" => "Househelp", "workerName" => "Ama Owusu"}
           ]

    encoded = Jason.encode!(letter)
    refute encoded =~ "120000"
    refute encoded =~ "monthlyPay"
    refute encoded =~ "weeklyAdvance"
    assert Enum.any?(letter["clauses"], &String.contains?(&1["body"], "GHS 4000.00"))

    assert {:ok, %{"letters" => [worker_letter]}} = DirectContracts.list_for_customer(worker_id)
    assert worker_letter["kind"] == "worker"
    assert worker_letter["workerName"] == "Ama Owusu"
    assert worker_letter["monthlyPayMinor"] == 120_000
    assert worker_letter["weeklyAdvanceMinor"] == 20_000
    assert worker_letter["active"] == true
    assert Enum.any?(worker_letter["clauses"], &String.contains?(&1["body"], "GHS 1200.00"))
    refute Enum.any?(worker_letter["clauses"], &String.contains?(&1["body"], "GHS 4000.00"))

    Enum.each(1..10, fn _ ->
      assert {:ok, %{"letterNo" => ^first_no, "viewUrl" => ^view_url}} =
               DirectContracts.send_letter(admin_id, contract_id, %{"channel" => "email"})
    end)

    contract_uid = Ecto.UUID.dump!(contract_id)

    assert Repo.query!(
             "SELECT count(*) FROM public.direct_contract_letters WHERE contract_id = $1",
             [contract_uid]
           ).rows == [[1]]

    assert Repo.query!(
             "SELECT count(*) FROM public.direct_contract_worker_letters WHERE contract_id = $1",
             [contract_uid]
           ).rows == [[2]]

    assert {:ok, detail} = DirectContracts.show(admin_id, contract_id, nil)
    assert Enum.map(detail["letters"], & &1["letterNo"]) == [first_no]
    assert hd(detail["letters"])["status"] == "sent_email"

    assert {:ok, _} =
             DirectContracts.update_client(admin_id, contract_id, %{
               "name" => "Kofi Mensah Holdings",
               "kind" => "company",
               "billingContact" => "Esi Mensah",
               "phone" => "+233245550142",
               "email" => "accounts@kmholdings.com.gh",
               "monthlyFeeMinor" => 450_000
             })

    assert {:ok, %{"letterNo" => revised_no, "viewUrl" => revised_url}} =
             DirectContracts.send_letter(admin_id, contract_id, %{"channel" => "email"})

    assert revised_no != first_no
    assert revised_url != view_url

    assert {:ok, revised_detail} = DirectContracts.show(admin_id, contract_id, nil)
    assert Enum.map(revised_detail["letters"], & &1["letterNo"]) == [revised_no, first_no]

    assert {:ok, _} =
             DirectContracts.end_assignment(admin_id, contract_id, househelp_assignment_id)

    assert {:ok, %{"letters" => ended_worker_letters}} =
             DirectContracts.list_for_customer(worker_id)

    assert ended_worker_letters != []
    assert Enum.all?(ended_worker_letters, &(&1["active"] == false))

    client_id = Fixtures.insert_user!()
    set_contact!(client_id, "+233245550142", nil)

    assert {:ok, %{"letters" => []}} = DirectContracts.list_for_customer(client_id)
    assert {:ok, %{"active" => true}} = DirectContracts.public_letter(token)

    assert {:ok, _} = DirectContracts.end_assignment(admin_id, contract_id, cook_assignment_id)

    assert {:ok, %{"letters" => []}} = DirectContracts.list_for_customer(client_id)
    assert {:ok, %{"active" => false}} = DirectContracts.public_letter(token)
  end

  test "a contract contact must be a Ghana number and a real email" do
    admin_id = Fixtures.insert_user!("admin")

    assert {:error, :invalid_phone} =
             DirectContracts.create(admin_id, %{
               "name" => "Dede",
               "kind" => "company",
               "phone" => "+23350000000",
               "monthlyFeeMinor" => 300_000
             })

    assert {:error, :invalid_email} =
             DirectContracts.create(admin_id, %{
               "name" => "Dede",
               "kind" => "company",
               "email" => "not-an-email",
               "monthlyFeeMinor" => 300_000
             })

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Dede",
               "kind" => "company",
               "phone" => "024 000 0000",
               "email" => "accounts@example.com",
               "monthlyFeeMinor" => 300_000
             })

    [[phone, email]] =
      Repo.query!(
        """
        SELECT cl.phone, cl.email
        FROM public.direct_contract_clients cl
        JOIN public.direct_contracts c ON c.client_id = cl.id
        WHERE c.id = $1
        """,
        [Ecto.UUID.dump!(contract_id)]
      ).rows

    assert phone == "+233240000000"
    assert email == "accounts@example.com"
  end

  test "unverified contact matches cannot expose client agreements" do
    admin_id = Fixtures.insert_user!("admin")
    customer_id = Fixtures.insert_user!()
    stranger_id = Fixtures.insert_user!()
    set_contact!(customer_id, "+233244123456", "someone-else@example.com")
    set_contact!(stranger_id, "+233201112233", "stranger@example.com")

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Dede",
               "kind" => "person",
               "phone" => "0244123456",
               "email" => "dede@example.com",
               "monthlyFeeMinor" => 300_000
             })

    insert_letter!(contract_id, admin_id, %{
      number: "LTR-2026-901",
      token: String.duplicate("ab", 32),
      phone: "+233244123456",
      email: "dede@example.com",
      sent: true
    })

    insert_letter!(contract_id, admin_id, %{
      number: "LTR-2026-902",
      token: String.duplicate("cd", 32),
      phone: "+233244123456",
      email: "dede@example.com",
      sent: false
    })

    assert {:ok, %{"letters" => []}} = DirectContracts.list_for_customer(customer_id)

    email_match_id = Fixtures.insert_user!()
    set_contact!(email_match_id, nil, "Dede@Example.com")

    assert {:ok, %{"letters" => []}} = DirectContracts.list_for_customer(email_match_id)

    assert {:ok, %{"letters" => []}} = DirectContracts.list_for_customer(stranger_id)
  end

  defp set_contact!(user_id, phone, email) do
    Repo.query!("UPDATE public.users SET phone = $2, email = $3 WHERE id = $1", [
      Ecto.UUID.dump!(user_id),
      phone,
      email
    ])
  end

  defp insert_letter!(contract_id, admin_id, attrs) do
    Repo.query!(
      """
      INSERT INTO public.direct_contract_letters (
        contract_id, letter_no, public_token, issued_on, start_on, monthly_fee_minor,
        client_name, phone, email, preamble, workers, clauses, channel, sent_at, created_by
      ) VALUES (
        $1, $2, $3, CURRENT_DATE, CURRENT_DATE, 300000,
        'Dede', $4, $5, 'Agreement', $6::jsonb, $7::jsonb, 'email', $8, $9
      )
      """,
      [
        Ecto.UUID.dump!(contract_id),
        attrs.number,
        attrs.token,
        attrs.phone,
        attrs.email,
        [%{"roleLabel" => "Househelp", "workerName" => "Ama"}],
        [%{"number" => 7, "title" => "Ending", "body" => "2 months"}],
        if(attrs.sent, do: DateTime.utc_now(), else: nil),
        Ecto.UUID.dump!(admin_id)
      ]
    )
  end

  test "a phone number creates a worker who is not on the roster" do
    admin_id = Fixtures.insert_user!("admin")

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Kofi Mensah Holdings",
               "kind" => "company",
               "monthlyFeeMinor" => 400_000
             })

    assert DirectContracts.worker_added_message("Ama\nOwusu", "Househelp", "Kofi Mensah Holdings") ==
             "Hello Ama Owusu, Instaclean has added you as Househelp for Kofi Mensah Holdings. Open the Instaclean app to see your assignment."

    assert {:ok, %{"id" => assignment_id, "notified" => false}} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerPhone" => "0245550142",
               "workerName" => "Ama Owusu",
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 120_000,
               "clientRateMinor" => 200_000
             })

    [[worker_id, phone, name]] =
      Repo.query!(
        """
        SELECT a.worker_id::text, u.phone, p.fullname
        FROM public.direct_contract_assignments a
        JOIN public.users u ON u.id = a.worker_id
        JOIN public.profiles p ON p.id = a.worker_id
        JOIN public.cleaner_data cd ON cd.user_id = a.worker_id
        WHERE a.id = $1::uuid
        """,
        [Ecto.UUID.dump!(assignment_id)]
      ).rows

    assert phone == "+233245550142"
    assert name == "Ama Owusu"

    assert {:error, :worker_already_assigned} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerPhone" => "+233245550142",
               "workerName" => "Someone Else",
               "roleLabel" => "Cook",
               "monthlyPayMinor" => 100_000,
               "clientRateMinor" => 100_000
             })

    assert {:ok, %{"id" => second_contract}} =
             DirectContracts.create(admin_id, %{
               "name" => "Second Client",
               "kind" => "person",
               "monthlyFeeMinor" => 100_000
             })

    assert {:ok, %{"notified" => false}} =
             DirectContracts.add_assignment(admin_id, second_contract, %{
               "workerPhone" => "+233245550142",
               "workerName" => "Someone Else",
               "roleLabel" => "Cook",
               "monthlyPayMinor" => 100_000,
               "clientRateMinor" => 100_000
             })

    assert Repo.query!("SELECT count(*) FROM public.users WHERE phone = '+233245550142'").rows ==
             [[1]]

    assert Repo.query!("SELECT fullname FROM public.profiles WHERE id = $1", [
             Ecto.UUID.dump!(worker_id)
           ]).rows == [["Ama Owusu"]]

    assert {:error, :invalid_phone} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerPhone" => "not-a-phone",
               "workerName" => "Ama Owusu",
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 120_000,
               "clientRateMinor" => 200_000
             })

    assert {:error, :invalid_request} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerPhone" => "+233245550142",
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 120_000,
               "clientRateMinor" => 200_000
             })
  end

  test "a local-format customer phone reuses the account and grants cleaner payouts" do
    admin_id = Fixtures.insert_user!("admin")
    customer_id = Fixtures.insert_user!()
    Repo.query!("CREATE TABLE IF NOT EXISTS public.roles (id text PRIMARY KEY)")

    Repo.query!("UPDATE public.users SET phone = $2 WHERE id = $1", [
      Ecto.UUID.dump!(customer_id),
      "0245550142"
    ])

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Customer reuse client",
               "kind" => "company",
               "monthlyFeeMinor" => 100_000
             })

    assert {:ok, %{"id" => assignment_id, "notified" => false}} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerPhone" => "+233245550142",
               "workerName" => "Existing Customer",
               "roleLabel" => "Housekeeper",
               "monthlyPayMinor" => 50_000,
               "clientRateMinor" => 60_000
             })

    assert Repo.query!(
             "SELECT worker_id FROM public.direct_contract_assignments WHERE id = $1",
             [Ecto.UUID.dump!(assignment_id)]
           ).rows == [[Ecto.UUID.dump!(customer_id)]]

    assert Repo.query!(
             "SELECT role_id FROM public.user_roles WHERE user_id = $1 AND role_id = 'cleaner'",
             [Ecto.UUID.dump!(customer_id)]
           ).rows == [["cleaner"]]

    assert Repo.query!("SELECT count(*) FROM public.users").rows == [[2]]
  end

  test "a mistaken assignment can be removed until a payment exists" do
    admin_id = Fixtures.insert_user!("admin")
    worker_id = named_worker!("Emilia Agyei")

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Maame Dede Buckman",
               "kind" => "person",
               "monthlyFeeMinor" => 350_000
             })

    assert {:ok, %{"id" => assignment_id}} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerId" => worker_id,
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 160_000,
               "clientRateMinor" => 160_000
             })

    assert {:ok, _} = DirectContracts.end_assignment(admin_id, contract_id, assignment_id)

    assert {:ok, stuck} = DirectContracts.show(admin_id, contract_id, nil)
    assert Enum.map(stuck["workers"], & &1["workerName"]) == ["Emilia Agyei"]
    assert stuck["netDueMinor"] == 160_000

    assert {:ok, %{"id" => ^assignment_id}} =
             DirectContracts.remove_assignment(admin_id, contract_id, assignment_id)

    assert {:ok, cleared} = DirectContracts.show(admin_id, contract_id, nil)
    assert cleared["workers"] == []
    assert cleared["netDueMinor"] == 0

    assert {:ok, %{"id" => again_id}} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerId" => worker_id,
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 160_000,
               "clientRateMinor" => 160_000
             })

    %{rows: [[payday_id]]} =
      Repo.query!(
        """
        INSERT INTO public.direct_contract_paydays (contract_id, period_month, paid_by, total_net_minor)
        VALUES ($1, date_trunc('month', CURRENT_DATE)::date, $2, 0)
        RETURNING id
        """,
        [Ecto.UUID.dump!(contract_id), Ecto.UUID.dump!(admin_id)]
      )

    Repo.query!(
      """
      INSERT INTO public.direct_contract_payday_lines (
        payday_id, assignment_id, gross_minor, advances_minor, net_minor
      ) VALUES ($1, $2, 0, 0, 0)
      """,
      [payday_id, Ecto.UUID.dump!(again_id)]
    )

    assert {:error, :assignment_has_payments} =
             DirectContracts.remove_assignment(admin_id, contract_id, again_id)
  end

  test "an unsent engagement letter does not keep a worker on the contract" do
    admin_id = Fixtures.insert_user!("admin")
    worker_id = named_worker!("Rebecca Dompreh")

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "SPECTRA SV GROUP",
               "kind" => "company",
               "monthlyFeeMinor" => 240_000
             })

    assert {:ok, %{"id" => assignment_id}} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerId" => worker_id,
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 10_000,
               "clientRateMinor" => 80_000
             })

    assert {:ok, _} = DirectContracts.save_letter(admin_id, contract_id)

    assert Repo.query!(
             "SELECT count(*) FROM public.direct_contract_worker_letters WHERE assignment_id = $1",
             [Ecto.UUID.dump!(assignment_id)]
           ).rows == [[1]]

    Repo.query!(
      "UPDATE public.direct_contract_letters SET sending_at = now() WHERE contract_id = $1",
      [Ecto.UUID.dump!(contract_id)]
    )

    assert {:error, :letter_in_progress} =
             DirectContracts.remove_assignment(admin_id, contract_id, assignment_id)

    assert Repo.query!(
             "SELECT count(*) FROM public.direct_contract_worker_letters WHERE assignment_id = $1",
             [Ecto.UUID.dump!(assignment_id)]
           ).rows == [[1]]

    Repo.query!(
      "UPDATE public.direct_contract_letters SET sending_at = NULL WHERE contract_id = $1",
      [Ecto.UUID.dump!(contract_id)]
    )

    previous_key = Application.get_env(:mithril, :resend_api_key)
    Application.put_env(:mithril, :resend_api_key, "")

    on_exit(fn ->
      restore_env(:resend_api_key, previous_key)
    end)

    assert {:ok, %{"id" => ^assignment_id, "notified" => false}} =
             DirectContracts.remove_assignment(admin_id, contract_id, assignment_id)

    assert Repo.query!(
             "SELECT count(*) FROM public.direct_contract_assignments WHERE id = $1",
             [Ecto.UUID.dump!(assignment_id)]
           ).rows == [[0]]

    assert Repo.query!(
             "SELECT count(*) FROM public.direct_contract_worker_letters WHERE worker_id = $1",
             [Ecto.UUID.dump!(worker_id)]
           ).rows == [[0]]
  end

  test "a sent engagement letter is kept and the worker is told they were taken off" do
    admin_id = Fixtures.insert_user!("admin")
    worker_id = named_worker!("Rebecca Dompreh")

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "SPECTRA SV GROUP",
               "kind" => "company",
               "email" => "accounts@spectra.test",
               "monthlyFeeMinor" => 240_000
             })

    assert {:ok, %{"id" => assignment_id}} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerId" => worker_id,
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 10_000,
               "clientRateMinor" => 80_000
             })

    previous_key = Application.get_env(:mithril, :resend_api_key)
    previous_options = Application.get_env(:mithril, :resend_req_options)
    Application.put_env(:mithril, :resend_api_key, "re_test")
    Application.put_env(:mithril, :resend_req_options, plug: {Req.Test, Mithril.DirectContracts})

    on_exit(fn ->
      restore_env(:resend_api_key, previous_key)
      restore_env(:resend_req_options, previous_options)
    end)

    {:ok, sent_mail} = Agent.start_link(fn -> [] end)

    Req.Test.stub(Mithril.DirectContracts, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)

      if body["subject"] == "You have been taken off the SPECTRA SV GROUP contract" do
        assert Repo.query!(
                 "SELECT count(*) FROM public.direct_contract_assignments WHERE id = $1",
                 [Ecto.UUID.dump!(assignment_id)]
               ).rows == [[0]]
      end

      Agent.update(sent_mail, fn bodies -> [body | bodies] end)
      Req.Test.json(conn, %{"id" => "email_removed"})
    end)

    assert {:ok, %{"sent" => true}} =
             DirectContracts.send_letter(admin_id, contract_id, %{"channel" => "email"})

    [[token]] =
      Repo.query!(
        """
        SELECT public_token
        FROM public.direct_contract_worker_letters
        WHERE assignment_id = $1 AND sent_at IS NOT NULL
        """,
        [Ecto.UUID.dump!(assignment_id)]
      ).rows

    assert {:ok, %{"id" => ^assignment_id, "notified" => true}} =
             DirectContracts.remove_assignment(admin_id, contract_id, assignment_id)

    assert Repo.query!(
             "SELECT count(*) FROM public.direct_contract_assignments WHERE id = $1",
             [Ecto.UUID.dump!(assignment_id)]
           ).rows == [[0]]

    assert Repo.query!(
             "SELECT assignment_id FROM public.direct_contract_worker_letters WHERE public_token = $1",
             [token]
           ).rows == [[nil]]

    assert {:ok, %{"active" => false, "workerName" => "Rebecca Dompreh"}} =
             DirectContracts.public_worker_letter(token)

    assert {:ok, %{"letters" => [%{"active" => false}]}} =
             DirectContracts.list_for_customer(worker_id)

    bodies = Agent.get(sent_mail, & &1)

    assert Enum.any?(bodies, fn body ->
             body["subject"] == "You have been taken off the SPECTRA SV GROUP contract"
           end)

    Application.put_env(:mithril, :resend_api_key, "")

    assert {:ok, %{"id" => kept_id}} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerId" => worker_id,
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 10_000,
               "clientRateMinor" => 80_000
             })

    assert {:ok, _} = DirectContracts.save_letter(admin_id, contract_id)

    Repo.query!(
      """
      UPDATE public.direct_contract_worker_letters
      SET sent_at = now(), channel = 'email'
      WHERE assignment_id = $1
      """,
      [Ecto.UUID.dump!(kept_id)]
    )

    assert {:error, :email_not_configured} =
             DirectContracts.remove_assignment(admin_id, contract_id, kept_id)

    assert Repo.query!(
             "SELECT count(*) FROM public.direct_contract_assignments WHERE id = $1",
             [Ecto.UUID.dump!(kept_id)]
           ).rows == [[1]]
  end

  test "a draft invoice line prevents removal with an actionable conflict" do
    admin_id = Fixtures.insert_user!("admin")
    worker_id = named_worker!("Draft Invoice Worker")

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Draft Invoice Client",
               "kind" => "person",
               "monthlyFeeMinor" => 100_000
             })

    assert {:ok, %{"id" => assignment_id}} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerId" => worker_id,
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 50_000,
               "clientRateMinor" => 50_000
             })

    invoice_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO public.direct_contract_invoices
        (id, contract_id, period_month, invoice_no, public_token, issued_on,
         due_on, style, total_minor, created_by)
      VALUES ($1, $2, CURRENT_DATE, $3, $4, CURRENT_DATE, CURRENT_DATE,
              'per_worker', 50000, $5)
      """,
      [
        Ecto.UUID.dump!(invoice_id),
        Ecto.UUID.dump!(contract_id),
        "INV-DRAFT-#{invoice_id}",
        "token-#{invoice_id}",
        Ecto.UUID.dump!(admin_id)
      ]
    )

    Repo.query!(
      """
      INSERT INTO public.direct_contract_invoice_lines
        (invoice_id, position, description, amount_minor, assignment_id)
      VALUES ($1, 0, 'Draft worker line', 50000, $2)
      """,
      [Ecto.UUID.dump!(invoice_id), Ecto.UUID.dump!(assignment_id)]
    )

    assert {:error, :assignment_has_invoice} =
             DirectContracts.remove_assignment(admin_id, contract_id, assignment_id)

    assert Repo.query!(
             "SELECT count(*) FROM public.direct_contract_assignments WHERE id = $1",
             [Ecto.UUID.dump!(assignment_id)]
           ).rows == [[1]]

    assert {:ok, %{"id" => other_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Other Invoice Client",
               "kind" => "person",
               "monthlyFeeMinor" => 100_000
             })

    assert {:error, :contract_invoice_not_found} =
             DirectContracts.remove_invoice(admin_id, other_id, invoice_id)

    assert {:ok, %{"id" => ^invoice_id}} =
             DirectContracts.remove_invoice(admin_id, contract_id, invoice_id)

    assert Repo.query!(
             "SELECT count(*) FROM public.direct_contract_invoices WHERE id = $1",
             [Ecto.UUID.dump!(invoice_id)]
           ).rows == [[0]]

    assert Repo.query!(
             "SELECT count(*) FROM public.direct_contract_invoice_lines WHERE invoice_id = $1",
             [Ecto.UUID.dump!(invoice_id)]
           ).rows == [[0]]

    assert {:error, :contract_invoice_not_found} =
             DirectContracts.remove_invoice(admin_id, contract_id, invoice_id)

    assert {:ok, %{"id" => ^assignment_id}} =
             DirectContracts.remove_assignment(admin_id, contract_id, assignment_id)
  end

  test "edited wording replaces the standard letter and can be cleared" do
    admin_id = Fixtures.insert_user!("admin")
    worker_id = named_worker!("Ama Owusu")

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Edited Client",
               "kind" => "person",
               "monthlyFeeMinor" => 100_000,
               "letterNote" => "The worker also cooks breakfast."
             })

    wording = %{
      "preamble" => "This letter is for the Edited Client household.",
      "clauses" => [
        %{"title" => "Service", "body" => "Instaclean provides one cook."},
        %{"title" => "Fee", "body" => "The Client pays the agreed monthly fee."},
        %{"title" => "The whole agreement", "body" => "This letter is the whole agreement."}
      ]
    }

    assert {:ok, _} =
             DirectContracts.update_client(admin_id, contract_id, %{
               "name" => "Edited Client",
               "kind" => "person",
               "monthlyFeeMinor" => 100_000,
               "letterContent" => wording
             })

    assert {:ok, edited} = DirectContracts.show(admin_id, contract_id, nil)
    assert edited["letterPreview"]["customWording"] == true

    assert edited["letterPreview"]["preamble"] ==
             "This letter is for the Edited Client household."

    assert Enum.map(edited["letterPreview"]["clauses"], & &1["title"]) == [
             "Service",
             "Fee",
             "The whole agreement"
           ]

    assert {:ok, _} =
             DirectContracts.update_client(admin_id, contract_id, %{
               "name" => "Edited Client",
               "kind" => "person",
               "monthlyFeeMinor" => 100_000,
               "letterNote" => "Breakfast is included on weekdays."
             })

    assert {:ok, noted} = DirectContracts.show(admin_id, contract_id, nil)

    assert Enum.map(noted["letterPreview"]["clauses"], & &1["title"]) == [
             "Service",
             "Fee",
             "Additional term",
             "The whole agreement"
           ]

    assert additional_term(noted) == "Breakfast is included on weekdays."

    assert {:ok, _} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerId" => worker_id,
               "roleLabel" => "Cook",
               "monthlyPayMinor" => 80_000,
               "clientRateMinor" => 100_000,
               "advanceMode" => "manual"
             })

    assert {:ok, %{"viewUrl" => view_url}} = DirectContracts.save_letter(admin_id, contract_id)
    token = view_url |> String.split("/") |> List.last()
    assert {:ok, letter} = DirectContracts.public_letter(token)
    assert letter["preamble"] == "This letter is for the Edited Client household."
    assert Enum.any?(letter["clauses"], &(&1["body"] == "Instaclean provides one cook."))

    assert {:ok, _} =
             DirectContracts.update_client(admin_id, contract_id, %{
               "name" => "Edited Client",
               "kind" => "person",
               "monthlyFeeMinor" => 100_000,
               "letterContent" => nil
             })

    assert {:ok, restored} = DirectContracts.show(admin_id, contract_id, nil)
    assert restored["letterPreview"]["customWording"] == false
    assert additional_term(restored) == "Breakfast is included on weekdays."
    assert Enum.any?(restored["letterPreview"]["clauses"], &(&1["title"] == "Service"))
  end

  test "an extra sentence is stored on the agreement and the saved letter" do
    admin_id = Fixtures.insert_user!("admin")
    worker_id = named_worker!("Ama Owusu")
    sentence = "The worker also cooks breakfast."

    assert {:error, :invalid_request} =
             DirectContracts.create(admin_id, %{
               "name" => "Note Client",
               "kind" => "person",
               "monthlyFeeMinor" => 100_000,
               "letterNote" => String.duplicate("a", 501)
             })

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Note Client",
               "kind" => "person",
               "monthlyFeeMinor" => 100_000,
               "letterNote" => "  #{sentence}  "
             })

    assert {:ok, created} = DirectContracts.show(admin_id, contract_id, nil)
    assert additional_term(created) == sentence

    assert {:ok, _} =
             DirectContracts.update_client(admin_id, contract_id, %{
               "name" => "Note Client",
               "kind" => "person",
               "monthlyFeeMinor" => 120_000
             })

    assert {:ok, kept} = DirectContracts.show(admin_id, contract_id, nil)
    assert kept["letterPreview"]["monthlyFeeMinor"] == 120_000
    assert additional_term(kept) == sentence

    assert {:ok, _} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerId" => worker_id,
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 80_000,
               "clientRateMinor" => 120_000,
               "advanceMode" => "manual"
             })

    assert {:ok, %{"viewUrl" => view_url}} = DirectContracts.save_letter(admin_id, contract_id)
    token = view_url |> String.split("/") |> List.last()
    assert {:ok, letter} = DirectContracts.public_letter(token)
    assert Enum.find(letter["clauses"], &(&1["title"] == "Additional term"))["body"] == sentence

    assert {:ok, _} =
             DirectContracts.update_client(admin_id, contract_id, %{
               "name" => "Note Client",
               "kind" => "person",
               "monthlyFeeMinor" => 120_000,
               "letterNote" => "   "
             })

    assert {:ok, cleared} = DirectContracts.show(admin_id, contract_id, nil)
    refute additional_term(cleared)
  end

  test "a letterhead line is shown on the agreement" do
    admin_id = Fixtures.insert_user!("admin")

    assert {:ok, %{"letterhead" => nil}} = DirectContracts.letterhead(admin_id)

    assert {:error, :invalid_request} =
             DirectContracts.save_letterhead(admin_id, %{
               "letterhead" => String.duplicate("a", 181)
             })

    assert {:ok,
            %{
              "letterhead" => "Accra office",
              "fromName" => "InstacleanPro Limited",
              "fromAddress" => "148 West Legon Road\nGulf Estate, Accra",
              "clientName" => "Ama Mensah",
              "clientAddress" => "East Legon",
              "body" => "Please confirm the start date."
            }} =
             DirectContracts.save_letterhead(admin_id, %{
               "letterhead" => "  Accra   office  ",
               "fromName" => " InstacleanPro Limited ",
               "fromAddress" => "148 West Legon Road\n  Gulf Estate, Accra  ",
               "clientName" => "Ama Mensah",
               "clientAddress" => "East Legon",
               "body" => "Please confirm the start date."
             })

    assert {:ok, loaded} = DirectContracts.letterhead(admin_id)
    assert loaded["clientName"] == "Ama Mensah"
    assert loaded["body"] == "Please confirm the start date."

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Letterhead Client",
               "kind" => "person",
               "monthlyFeeMinor" => 100_000
             })

    assert {:ok, shown} = DirectContracts.show(admin_id, contract_id, nil)
    assert shown["letterPreview"]["letterhead"] == "Accra office"

    assert {:ok, %{"letterhead" => nil, "fromName" => nil, "body" => nil}} =
             DirectContracts.save_letterhead(admin_id, %{
               "letterhead" => "   ",
               "fromName" => nil,
               "fromAddress" => nil,
               "clientName" => nil,
               "clientAddress" => nil,
               "body" => nil
             })

    assert {:ok, cleared} = DirectContracts.show(admin_id, contract_id, nil)
    assert cleared["letterPreview"]["letterhead"] == nil
  end

  test "staff can create a letter or open one they already drafted" do
    admin_id = Fixtures.insert_user!("admin")
    stranger_id = Fixtures.insert_user!()

    assert {:error, :forbidden} = DirectContracts.list_office_letters(stranger_id)

    assert {:ok, _} =
             DirectContracts.save_letterhead(admin_id, %{
               "letterhead" => "Accra office",
               "fromName" => "InstacleanPro Limited",
               "fromAddress" => "148 West Legon Road",
               "clientName" => "Ama Mensah",
               "clientAddress" => "East Legon",
               "body" => "Please confirm the start date."
             })

    assert {:ok, %{"letters" => [legacy], "page" => 1, "total" => 1}} =
             DirectContracts.list_office_letters(admin_id)

    assert legacy["clientName"] == "Ama Mensah"
    assert legacy["body"] == "Please confirm the start date."
    assert is_binary(legacy["id"])
    assert is_binary(legacy["updatedAt"])

    assert {:error, :invalid_request} =
             DirectContracts.create_office_letter(admin_id, %{
               "letterhead" => String.duplicate("a", 181),
               "fromName" => nil,
               "fromAddress" => nil,
               "clientName" => nil,
               "clientAddress" => nil,
               "body" => nil
             })

    assert {:ok, created} =
             DirectContracts.create_office_letter(admin_id, %{
               "letterhead" => "East Legon office",
               "fromName" => nil,
               "fromAddress" => nil,
               "clientName" => "Kofi Mensah",
               "clientAddress" => nil,
               "body" => "The supplies are ready."
             })

    assert created["clientName"] == "Kofi Mensah"

    assert {:ok, %{"letters" => [first, second]}} =
             DirectContracts.list_office_letters(admin_id)

    assert first["id"] == created["id"]
    assert second["id"] == legacy["id"]

    assert {:ok, updated} =
             DirectContracts.update_office_letter(admin_id, legacy["id"], %{
               "letterhead" => "Airport office",
               "fromName" => "InstacleanPro Limited",
               "fromAddress" => "148 West Legon Road",
               "clientName" => "Ama Mensah",
               "clientAddress" => "East Legon",
               "body" => "Updated wording."
             })

    assert updated["body"] == "Updated wording."
    assert updated["id"] == legacy["id"]
    assert updated["updatedAt"] > created["updatedAt"]

    assert {:ok, %{"letters" => [newest | _]}} =
             DirectContracts.list_office_letters(admin_id)

    assert newest["id"] == updated["id"]

    assert {:ok, first_page} =
             DirectContracts.list_office_letters(admin_id, %{"page" => "1", "limit" => "1"})

    assert first_page["total"] == 2
    assert first_page["totalPages"] == 2
    assert first_page["limit"] == 1
    assert Enum.map(first_page["letters"], & &1["id"]) == [updated["id"]]

    assert {:ok, %{"letters" => [older], "page" => 2}} =
             DirectContracts.list_office_letters(admin_id, %{"page" => 2, "limit" => 1})

    assert older["id"] == created["id"]

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Letterhead Client",
               "kind" => "person",
               "monthlyFeeMinor" => 100_000
             })

    assert {:ok, shown} = DirectContracts.show(admin_id, contract_id, nil)
    assert shown["letterPreview"]["letterhead"] == "Airport office"

    assert {:error, :office_letter_not_found} =
             DirectContracts.update_office_letter(admin_id, Ecto.UUID.generate(), %{
               "letterhead" => nil,
               "fromName" => nil,
               "fromAddress" => nil,
               "clientName" => nil,
               "clientAddress" => nil,
               "body" => nil
             })

    assert {:ok, detail_after_failed_update} = DirectContracts.show(admin_id, contract_id, nil)
    assert detail_after_failed_update["letterPreview"]["letterhead"] == "Airport office"

    assert {:error, :invalid_request} =
             DirectContracts.update_office_letter(admin_id, "not-a-letter", %{
               "letterhead" => nil,
               "fromName" => nil,
               "fromAddress" => nil,
               "clientName" => nil,
               "clientAddress" => nil,
               "body" => nil
             })
  end

  test "saving a contract letter assigns a number without sending it" do
    admin_id = Fixtures.insert_user!("admin")
    worker_id = named_worker!("Ama Owusu")

    assert {:ok, %{"id" => contract_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Saved Household",
               "kind" => "person",
               "monthlyFeeMinor" => 100_000
             })

    assert {:error, :letter_needs_worker} = DirectContracts.save_letter(admin_id, contract_id)

    assert {:ok, _} =
             DirectContracts.add_assignment(admin_id, contract_id, %{
               "workerId" => worker_id,
               "roleLabel" => "Househelp",
               "monthlyPayMinor" => 80_000,
               "clientRateMinor" => 100_000,
               "advanceMode" => "manual"
             })

    assert {:ok,
            %{"letterNo" => number, "sent" => false, "channel" => nil, "viewUrl" => view_url}} =
             DirectContracts.save_letter(admin_id, contract_id)

    assert number =~ "LTR-"
    token = view_url |> String.split("/") |> List.last()
    assert {:ok, letter} = DirectContracts.public_letter(token)
    assert letter["letterNo"] == number
    assert letter["clientName"] == "Saved Household"

    assert {:ok, detail} = DirectContracts.show(admin_id, contract_id, nil)
    assert hd(detail["letters"])["letterNo"] == number
    assert hd(detail["letters"])["status"] == "saved"
    assert {:ok, %{"letters" => []}} = DirectContracts.list_for_customer(worker_id)

    assert {:ok, %{"letterNo" => ^number, "sent" => false}} =
             DirectContracts.save_letter(admin_id, contract_id)
  end

  test "an active contract is billed once before month end, then reminded like billing" do
    admin_id = Fixtures.insert_user!("admin")
    install_payment_requests!()

    previous =
      Map.new(
        [
          :twilio_http,
          :twilio_template_payment_request,
          :twilio_whatsapp_admin_from,
          :twilio_payment_status_callback_url,
          :direct_public_url
        ],
        fn key -> {key, Application.get_env(:mithril, key)} end
      )

    Application.put_env(:mithril, :twilio_http, :noop)
    Application.put_env(:mithril, :twilio_template_payment_request, "HXpayment")
    Application.put_env(:mithril, :twilio_whatsapp_admin_from, "+233559100642")

    Application.put_env(
      :mithril,
      :twilio_payment_status_callback_url,
      "https://api.tryinstaclean.com/webhooks/twilio/payment-status"
    )

    Application.put_env(:mithril, :direct_public_url, "https://direct.tryinstaclean.com")

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:mithril, key)
        {key, value} -> Application.put_env(:mithril, key, value)
      end)
    end)

    assert {:ok, %{"id" => billed_id}} =
             DirectContracts.create(admin_id, %{
               "name" => "Maame Dede Buckman",
               "kind" => "person",
               "phone" => "0241234567",
               "monthlyFeeMinor" => 350_000,
               "startOn" => "2026-11-01"
             })

    Repo.query!(
      "UPDATE public.direct_contracts SET created_at = '2026-11-01 00:00:00+00' WHERE id = $1",
      [Ecto.UUID.dump!(billed_id)]
    )

    assert {:ok, _} =
             DirectContracts.create(admin_id, %{
               "name" => "December Client",
               "kind" => "person",
               "phone" => "0241234588",
               "monthlyFeeMinor" => 200_000,
               "startOn" => "2026-12-01"
             })

    assert {:ok, _} =
             DirectContracts.create(admin_id, %{
               "name" => "No Phone Client",
               "kind" => "person",
               "monthlyFeeMinor" => 200_000
             })

    assert {:ok, _} =
             DirectContracts.create(admin_id, %{
               "name" => "Tiny Fee Client",
               "kind" => "person",
               "phone" => "0247654321",
               "monthlyFeeMinor" => 50
             })

    assert {:ok, _} =
             DirectContracts.create(admin_id, %{
               "name" => "A Client With Bad Phone",
               "kind" => "person",
               "phone" => "0241234577",
               "monthlyFeeMinor" => 200_000,
               "startOn" => "2026-11-01"
             })

    Repo.query!("UPDATE public.direct_contract_clients SET phone = 'invalid' WHERE name = $1", [
      "A Client With Bad Phone"
    ])

    assert :ok = DirectContracts.request_monthly_payments(~D[2026-11-15])
    assert payment_request_count!() == 0

    assert {:error, :contract_payment_requests_failed} =
             DirectContracts.request_monthly_payments(~D[2026-11-30])

    assert payment_request_count!() == 1

    Repo.query!("UPDATE public.direct_contract_clients SET phone = NULL WHERE name = $1", [
      "A Client With Bad Phone"
    ])

    assert :ok = DirectContracts.request_monthly_payments(~D[2026-11-30])
    assert payment_request_count!() == 1

    Repo.query!("""
    UPDATE public.direct_payment_requests
    SET sent_at = NULL, delivery_claimed_at = NULL, twilio_message_sid = NULL,
        delivery_error = 'sms_not_configured'
    """)

    assert {:ok, _} =
             DirectContracts.update_client(admin_id, billed_id, %{
               "name" => "Maame Dede Buckman",
               "kind" => "person",
               "phone" => "0241234599",
               "monthlyFeeMinor" => 375_000
             })

    assert :ok = DirectContracts.request_monthly_payments(~D[2026-11-30])
    assert payment_request_count!() == 1

    %{rows: [[name, phone, amount, description, remind, sent_at, status, contract_id]]} =
      Repo.query!("""
      SELECT customer_name, phone_e164, amount_minor, description, remind_if_unpaid, sent_at, status, contract_id::text
      FROM public.direct_payment_requests
      """)

    assert name == "Maame Dede Buckman"
    assert phone == "+233241234599"
    assert amount == 375_000
    assert description == "November 2026 service fee"
    assert remind == true
    assert sent_at
    assert status == "unpaid"
    assert contract_id == billed_id

    assert {:ok, detail} = DirectContracts.show(admin_id, billed_id, "2026-11")

    november = Enum.find(detail["invoices"], &(&1["month"] == "2026-11"))
    assert november["paymentRequestStatus"] == "unpaid"
    assert november["amountMinor"] == 375_000
  end

  defp payment_request_count! do
    %{rows: [[count]]} =
      Repo.query!("SELECT count(*) FROM public.direct_payment_requests")

    count
  end

  defp install_payment_requests! do
    for relative <- [
          "../../priv/repo/sql/direct/20261028023000_direct_payment_requests.sql",
          "../../priv/repo/sql/direct/20261130140000_contract_payment_requests.sql"
        ] do
      path = Path.expand(relative, __DIR__)

      path
      |> File.read!()
      |> String.split("\n")
      |> Enum.reject(&(String.trim(&1) |> String.starts_with?("--")))
      |> Enum.join("\n")
      |> String.split(";", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.each(&Repo.query!/1)
    end
  end

  defp additional_term(detail) do
    case Enum.find(detail["letterPreview"]["clauses"], &(&1["title"] == "Additional term")) do
      nil -> nil
      clause -> clause["body"]
    end
  end

  defp normalize_automatic(:ok), do: {:ok, %{"paidCount" => 0, "totalMinor" => 0}}
  defp normalize_automatic(other), do: other

  test "the app login can credit a contract wallet when it belongs to the function owner" do
    admin_id = Fixtures.insert_user!("admin")
    worker_id = Fixtures.insert_worker!()
    role = "mithril_contract_probe_#{System.unique_integer([:positive])}"

    Repo.query!("CREATE ROLE #{role} NOLOGIN")

    Repo.query!("SELECT set_config('mithril.actor_id', $1, true)", [admin_id])
    Repo.query!("SET LOCAL SESSION AUTHORIZATION #{role}")

    assert {:error, %Postgrex.Error{postgres: %{message: blocked}}} =
             Repo.query(
               """
               SELECT public.record_contract_wallet_credit($1::uuid, $2::integer, $3::uuid, $4::text)
               """,
               [Ecto.UUID.dump!(worker_id), 1_400, Ecto.UUID.dump!(admin_id), "Contract payday"]
             )

    assert blocked =~ "recorded_by_not_authorized"

    Repo.query!("RESET SESSION AUTHORIZATION")

    %{rows: [[grant_sql]]} =
      Repo.query!("SELECT format('GRANT %I TO %I', current_user, $1::text)", [role])

    Repo.query!(grant_sql)
    Repo.query!("SELECT set_config('mithril.actor_id', $1, true)", [admin_id])
    Repo.query!("SET LOCAL SESSION AUTHORIZATION #{role}")

    assert {:ok, %{rows: [[payload]]}} =
             Repo.query(
               """
               SELECT public.record_contract_wallet_credit($1::uuid, $2::integer, $3::uuid, $4::text)
               """,
               [Ecto.UUID.dump!(worker_id), 1_400, Ecto.UUID.dump!(admin_id), "Contract payday"]
             )

    assert payload["new_balance_subunit"] == 1_400

    Repo.query!("RESET SESSION AUTHORIZATION")

    %{rows: [[revoke_sql]]} =
      Repo.query!("SELECT format('REVOKE %I FROM %I', current_user, $1::text)", [role])

    Repo.query!(revoke_sql)
    Repo.query!("DROP ROLE #{role}")
  end

  defp named_worker!(name) do
    id = Fixtures.insert_worker!()

    Repo.query!("INSERT INTO public.profiles (id, fullname) VALUES ($1, $2)", [
      Ecto.UUID.dump!(id),
      name
    ])

    id
  end

  defp install_contracts! do
    sql =
      File.read!(
        Path.expand("../../priv/repo/sql/direct/20261030120000_direct_contracts.sql", __DIR__)
      )

    [ddl, function] = String.split(sql, "-- FUNCTION\n", parts: 2)

    for statement <- String.split(ddl, ";\n"),
        statement = String.trim(statement),
        statement != "" do
      Repo.query!(statement)
    end

    Repo.query!(String.trim(function))
    install_sql!("../../priv/repo/sql/direct/20261101120000_direct_contract_letters.sql")
    install_sql!("../../priv/repo/sql/direct/20261101130000_direct_contract_worker_letters.sql")
    install_sql!("../../priv/repo/sql/direct/20261101140000_direct_contract_letter_numbers.sql")
    install_sql!("../../priv/repo/sql/direct/20261101150000_direct_contract_letter_sending.sql")
    install_sql!("../../priv/repo/sql/direct/20261103150000_direct_contract_start_on.sql")
    install_sql!("../../priv/repo/sql/direct/20261103170000_direct_contract_include_invoices.sql")
    install_sql!("../../priv/repo/sql/direct/20261123170000_direct_contract_letter_note.sql")
    install_sql!("../../priv/repo/sql/direct/20261123180000_direct_contract_letter_content.sql")
    install_sql!("../../priv/repo/sql/direct/20261123190000_direct_letterhead.sql")
    install_sql!("../../priv/repo/sql/direct/20261123200000_direct_letter_draft.sql")
    install_sql!("../../priv/repo/sql/direct/20261130210000_direct_office_letters.sql")
    install_sql!("../../priv/repo/sql/direct/20261103180000_direct_contract_signatures.sql")
    install_sql!("../../priv/repo/sql/direct/20261103160000_direct_contract_invoice_delivery.sql")

    install_sql!(
      "../../priv/repo/sql/direct/20261211150000_direct_contract_worker_letter_release.sql"
    )
  end

  defp restore_env(key, nil), do: Application.delete_env(:mithril, key)
  defp restore_env(key, value), do: Application.put_env(:mithril, key, value)

  defp install_sql!(relative) do
    sql = File.read!(Path.expand(relative, __DIR__))

    for statement <- String.split(sql, ";\n"),
        statement = String.trim(statement),
        statement != "" do
      Repo.query!(statement)
    end
  end
end
