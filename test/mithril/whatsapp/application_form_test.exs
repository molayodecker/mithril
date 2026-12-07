defmodule Mithril.WhatsApp.Recruitment.ApplicationFormTest do
  use ExUnit.Case, async: true

  alias Mithril.WhatsApp.Recruitment.ApplicationForm

  test "a cleaner is asked for cleaning experience, equipment, and office cleaning" do
    payload = payload(["cleaner"])

    assert ApplicationForm.after_roles(payload) == "experience_has_cleaned"
    assert ApplicationForm.after_guarantors(payload) == "client_description"
    assert ApplicationForm.after_services(payload) == "equipment"
    assert ApplicationForm.after_work_areas(payload) == "office_cleaning_skill"
    refute "drivers_license" in ApplicationForm.skill_chain(payload)
    refute "cpr_trained" in ApplicationForm.skill_chain(payload)
  end

  test "a driver skips cleaner questions and equipment" do
    payload = payload(["driver"])

    assert ApplicationForm.after_roles(payload) == "ref1_name"
    assert ApplicationForm.after_guarantors(payload) == "certifications"
    assert ApplicationForm.after_services(payload) == "availability_days"
    assert ApplicationForm.skill_chain(payload) == ["drivers_license", "local_languages"]
    assert ApplicationForm.after_optional_training("cpr_trained", payload, true) == "cpr_provider"
  end

  test "a nanny is asked about childcare before languages and CPR after" do
    chain = ApplicationForm.skill_chain(payload(["nanny"]))

    assert Enum.find_index(chain, &(&1 == "childcare_experience")) <
             Enum.find_index(chain, &(&1 == "local_languages"))

    assert Enum.find_index(chain, &(&1 == "cpr_trained")) >
             Enum.find_index(chain, &(&1 == "local_languages"))

    refute "equipment" == ApplicationForm.after_services(payload(["nanny"]))
  end

  test "a chef is asked for chef training and a chef association" do
    payload = payload(["chef"])
    chain = ApplicationForm.skill_chain(payload)

    assert "cook_trained" in chain
    assert "chef_association" in chain
    assert ApplicationForm.continue_prompt("cook_trained", payload) |> elem(1) =~ "Chef training"
    assert ApplicationForm.after_services(payload) == "equipment"
  end

  test "bookable services stay inside the selected role" do
    payload = payload(["driver"])

    catalog = [
      %{id: 1, name: "Home cleaning", category: "Cleaning"},
      %{id: 2, name: "Chauffeur", category: "Drivers"}
    ]

    assert [%{id: 2}] =
             catalog
             |> then(fn items -> ApplicationForm.services_for(payload, items) end)
             |> Enum.map(&%{id: &1.id})
  end

  test "a role with no catalog match gets that role's own services" do
    services = ApplicationForm.services_for(payload(["nanny"]), [])
    assert Enum.any?(services, &(&1["name"] == "Babysitter"))
    refute Enum.any?(services, &(&1["name"] =~ "Chef"))
  end

  defp payload(roles) do
    %{
      "services" => %{
        "workerRoles" => roles,
        "specializations" => ApplicationForm.specializations_for(roles)
      }
    }
  end

  test "legacy cleaning labels retain the full service catalog" do
    payload = %{"services" => %{"specializations" => ["Residential", "Window cleaning"]}}
    catalog = [%{name: "Home cleaning", category: "Cleaning"}]

    assert ApplicationForm.services_for(payload, catalog) == catalog
  end
end
