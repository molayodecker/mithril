defmodule Mithril.WhatsApp.Recruitment.ApplicationForm do
  @moduledoc """
  Instaclean Pro worker application, one WhatsApp question at a time.

  Role gates match the Pro verification form: cleaner experience, guarantors,
  equipment, and extra skills are asked only for the roles the applicant picks.
  """

  @roles [
    {"cleaner", "Cleaner"},
    {"cook", "Cook"},
    {"gardener", "Gardener"},
    {"driver", "Driver"},
    {"nanny", "Nanny"},
    {"housekeeper", "Housekeeper"},
    {"chef", "Chef"}
  ]

  @cleaner_specs ~w(residential commercial window carpet pressure fumigation flooding)

  @cities [
    "Accra",
    "East Legon",
    "West Legon",
    "North Legon",
    "Airport Hills",
    "Cantoments",
    "Ridge",
    "Tse Addo",
    "Spintex",
    "Labone",
    "Airport",
    "Osu",
    "Haasto",
    "Kumasi",
    "Tamale",
    "Takoradi",
    "Tema",
    "Cape Coast",
    "Sunyani",
    "Ho",
    "Koforidua",
    "Other"
  ]

  @work_areas [
    "East Legon",
    "Airport Hills",
    "Cantoments",
    "Ridge",
    "Tse Addo",
    "Spintex",
    "Labone",
    "Airport",
    "Osu",
    "West Legon",
    "North Legon",
    "Haasto"
  ]

  @years ["Less than 1 year", "1-2 years", "3-5 years", "More than 5 years"]

  @client_descriptions [
    "Reliable and punctual",
    "Friendly and respectful",
    "Thorough and detail-oriented",
    "Professional and trustworthy",
    "Fast and efficient"
  ]

  @own_description "Add my own description"

  @days ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

  @languages [
    {"twi", "Twi"},
    {"ga", "Ga"},
    {"ewe", "Ewe"},
    {"hausa", "Hausa"}
  ]

  @lawn [
    {"very_confident", "Very confident – I regularly mow, trim, and handle outdoor yard work"},
    {"somewhat_confident", "Somewhat confident – I can handle basic lawn and outdoor tasks"},
    {"still_learning", "Still learning – I know the basics of outdoor work"}
  ]

  @equipment [
    {"yes", "Yes, I have the equipment I need"},
    {"partial", "I have some equipment"},
    {"no", "No, I need equipment provided"}
  ]

  @arrangements [{"live_out", "Stay-out"}, {"live_in", "Live-in"}]

  @duties [
    {"general_cleaning", "General cleaning"},
    {"sweeping_mopping", "Sweeping & mopping"},
    {"bathroom_cleaning", "Bathroom cleaning"},
    {"kitchen_cleaning", "Kitchen cleaning"},
    {"bed_making", "Bed making"},
    {"laundry", "Laundry"},
    {"ironing", "Ironing"},
    {"washing_dishes", "Washing dishes"},
    {"folding_organizing", "Folding & organizing clothes"},
    {"home_organization", "Home organization"},
    {"grocery_errands", "Grocery / market errands"},
    {"light_meal_prep", "Light meal preparation"},
    {"other", "Other"}
  ]

  @role_services %{
    "cook" => [
      "Line Cook",
      "Prep Cook",
      "Short-Order Cook",
      "Institution Cook"
    ],
    "gardener" => [
      "Head Gardener",
      "General Gardener",
      "Groundskeeper",
      "Landscape Gardener"
    ],
    "driver" => [
      "Chauffeur",
      "Executive Driver",
      "School-run Driver",
      "Delivery Driver"
    ],
    "nanny" => [
      "Full-Time Live-In Nanny",
      "Full-Time Live-Out Nanny",
      "Part-Time Nanny",
      "Babysitter"
    ],
    "housekeeper" => [
      "Housekeeping Supervisor",
      "Guest Room Attendant",
      "Live-in Housekeeper",
      "Stay-out Housekeeper"
    ],
    "chef" => [
      "Executive Chef",
      "Sous Chef",
      "Private Chef",
      "Pastry Chef"
    ]
  }

  @terms "Agree to the Terms of Service and Privacy Policy, including the 15% service fee on bookings made through the platform?"
  @background "Consent to a background check as part of the verification process?"

  def cities, do: @cities
  def work_areas, do: @work_areas
  def years, do: @years
  def days, do: @days
  def terms_question, do: @terms
  def background_question, do: @background
  def own_description_label, do: @own_description

  def pro_flow?(payload) do
    case get_in(payload, ["services", "workerRoles"]) do
      roles when is_list(roles) and roles != [] -> true
      _ -> false
    end
  end

  def roles(payload) do
    case get_in(payload, ["services", "workerRoles"]) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  def cleaner?(payload), do: "cleaner" in roles(payload)
  def cook?(payload), do: "cook" in roles(payload) or "chef" in roles(payload)
  def chef?(payload), do: "chef" in roles(payload)
  def chef_only?(payload), do: chef?(payload) and "cook" not in roles(payload)
  def driver?(payload), do: "driver" in roles(payload)
  def nanny?(payload), do: "nanny" in roles(payload)
  def gardener?(payload), do: "gardener" in roles(payload)
  def housekeeper?(payload), do: "housekeeper" in roles(payload)

  def asks_equipment?(payload) do
    Enum.any?(roles(payload), &(&1 in ~w(cleaner cook chef housekeeper gardener)))
  end

  def specializations_for(role_ids) do
    Enum.flat_map(role_ids, fn
      "cleaner" -> @cleaner_specs
      "cook" -> ["cook"]
      "gardener" -> ["lawn_outdoor"]
      "driver" -> ["driver"]
      "nanny" -> ["nanny"]
      "housekeeper" -> ["housekeeper"]
      "chef" -> ["chef"]
      _ -> []
    end)
  end

  def role_labels(payload) do
    selected = MapSet.new(roles(payload))

    @roles
    |> Enum.filter(fn {id, _} -> MapSet.member?(selected, id) end)
    |> Enum.map(&elem(&1, 1))
  end

  def after_bio, do: "worker_roles"

  def after_roles(payload) do
    if cleaner?(payload), do: "experience_has_cleaned", else: "ref1_name"
  end

  def after_previous_employers, do: "ref1_name"

  def after_guarantors(payload) do
    cond do
      cleaner?(payload) -> "client_description"
      pro_flow?(payload) -> "certifications"
      true -> "client_description"
    end
  end

  def after_client_description(payload) do
    if pro_flow?(payload), do: "certifications", else: "specializations"
  end

  def after_services(payload) do
    cond do
      asks_equipment?(payload) -> "equipment"
      pro_flow?(payload) -> "availability_days"
      true -> "equipment"
    end
  end

  def after_availability, do: "work_areas"

  def after_work_areas(payload) do
    if pro_flow?(payload) do
      List.first(skill_chain(payload)) || "terms_agreement"
    else
      "office_cleaning_skill"
    end
  end

  def skill_chain(payload) do
    []
    |> maybe_step(cleaner?(payload), "office_cleaning_skill")
    |> maybe_step(nanny?(payload), "childcare_experience")
    |> maybe_step(gardener?(payload), "lawn_care")
    |> maybe_step(driver?(payload), "drivers_license")
    |> maybe_step(cook?(payload), "cooking_course")
    |> Kernel.++(["local_languages"])
    |> maybe_step(nanny?(payload), "cpr_trained")
    |> maybe_step(cook?(payload), "cook_trained")
    |> maybe_step(chef?(payload), "chef_association")
    |> maybe_step(housekeeper?(payload), "housekeeper_arrangements")
    |> maybe_step(housekeeper?(payload), "housekeeper_duties")
  end

  def next_skill(step, payload) do
    chain = skill_chain(payload)

    case Enum.find_index(chain, &(&1 == step)) do
      nil -> "terms_agreement"
      index -> Enum.at(chain, index + 1) || "terms_agreement"
    end
  end

  def after_optional_training(step, _payload, true), do: training_detail(step)
  def after_optional_training(step, payload, false), do: next_skill(step, payload)

  def training_detail("cpr_trained"), do: "cpr_provider"
  def training_detail("cook_trained"), do: "cook_provider"
  def training_detail("chef_association"), do: "chef_association_name"

  def after_training_detail("cpr_provider", _payload), do: "cpr_year"
  def after_training_detail("cpr_year", payload), do: next_skill("cpr_trained", payload)
  def after_training_detail("cook_provider", _payload), do: "cook_year"
  def after_training_detail("cook_year", payload), do: next_skill("cook_trained", payload)

  def after_training_detail("chef_association_name", payload),
    do: next_skill("chef_association", payload)

  def services_for(payload, catalog) do
    case roles(payload) do
      [] -> catalog
      selected_roles -> filter_services(payload, catalog, selected_roles)
    end
  end

  defp filter_services(payload, catalog, selected_roles) do
    specs = MapSet.new(get_in(payload, ["services", "specializations"]) || [])

    matched =
      Enum.filter(catalog, fn item ->
        item
        |> specialization_ids_for_service()
        |> Enum.any?(&MapSet.member?(specs, &1))
      end)

    covered =
      matched
      |> Enum.flat_map(&specialization_ids_for_service/1)
      |> MapSet.new()

    fallback =
      selected_roles
      |> Enum.reject(&(&1 == "cleaner"))
      |> Enum.reject(fn role ->
        specializations_for([role]) |> Enum.any?(&MapSet.member?(covered, &1))
      end)
      |> Enum.flat_map(&fallback_services/1)

    matched ++ fallback
  end

  def specialization_ids_for_service(item) do
    name = down(item_field(item, :name))
    category = down(item_field(item, :category))

    cond do
      contains?(name, ["child care", "childcare", "nanny", "babysit"]) ->
        ["nanny"]

      contains?(name, ["senior", "elder"]) ->
        ["senior_care"]

      String.contains?(name, "chef") ->
        ["chef"]

      contains?(name, ["cook", "meal prep", "home cooking"]) or category == "cooks" ->
        ["cook"]

      contains?(name, ["housekeeper", "house keeper", "maid"]) ->
        ["housekeeper"]

      contains?(name, ["pet", "dog walk"]) or category == "pet care" ->
        ["pet_care"]

      contains?(name, ["lawn", "garden", "mowing", "outdoor"]) ->
        ["lawn_outdoor"]

      contains?(name, ["fumigation", "pest"]) ->
        ["fumigation"]

      contains?(name, ["flood", "water damage"]) ->
        ["flooding"]

      contains?(name, ["driver", "chauffeur", "school run"]) or category == "drivers" ->
        ["driver"]

      String.contains?(name, "pressure") ->
        ["pressure"]

      String.contains?(name, "window") ->
        ["window"]

      contains?(name, ["carpet", "upholstery"]) ->
        ["carpet"]

      contains?(name, ["office", "commercial"]) ->
        ["commercial"]

      contains?(name, ["iron", "laundry"]) or category in ["ironing", "washing"] ->
        ["ironing_laundry"]

      category in ["caregiving", "family care"] ->
        ["nanny", "senior_care"]

      String.contains?(name, "clean") or String.contains?(category, "clean") ->
        ["residential"]

      true ->
        []
    end
  end

  def continue_prompt(step, payload) do
    case step do
      "personal_first_name" ->
        {:text, "What is your first name?"}

      "personal_last_name" ->
        {:text, "What is your last name?"}

      "personal_email" ->
        {:text, "What is your email address?\n\nReply SKIP to add it later."}

      "personal_city_area" ->
        {:menu, numbered("Which city or area are you in?", @cities)}

      "personal_city_other" ->
        {:text, "Which area? (free text)"}

      "personal_bio" ->
        {:text, "Bio / about you (optional, max 500 characters).\n\nReply SKIP to add it later."}

      "worker_roles" ->
        {:multi, roles_prompt(), length(@roles)}

      "experience_has_cleaned" ->
        {:text, "Have you worked as a cleaner before?\n\n1. Yes\n2. No"}

      "years_of_experience" ->
        {:menu, numbered("Years of experience?", @years)}

      "previous_employers" ->
        {:text, "Previous employers (optional).\n\nReply SKIP if none."}

      "ref1_name" ->
        {:text,
         "Name some of your domestic guarantors (not family).\n\nGuarantor 1 — what is their name?"}

      "ref1_contact" ->
        {:text, "Guarantor 1 — what is their number?\nExample: 024 412 3456"}

      "ask_ref2" ->
        {:text, "Add a second guarantor?\n\n1. Yes\n2. No"}

      "ref2_name" ->
        {:text, "Guarantor 2 — what is their name?"}

      "ref2_contact" ->
        {:text, "Guarantor 2 — what is their number?\nExample: 024 412 3456"}

      "ask_ref3" ->
        {:text, "Add a third guarantor?\n\n1. Yes\n2. No"}

      "ref3_name" ->
        {:text, "Guarantor 3 — what is their name?"}

      "ref3_contact" ->
        {:text, "Guarantor 3 — what is their number?\nExample: 024 412 3456"}

      "client_description" ->
        {:menu, client_description_prompt()}

      "client_description_own" ->
        {:text, "How would customers describe you? Write it in your own words."}

      "certifications" ->
        {:text, "Certifications (optional).\n\nReply SKIP if none."}

      "services_offered" ->
        catalog = get_in(payload, ["_flow", "serviceCatalog"]) || []
        page = get_in(payload, ["_flow", "servicesPage"]) || 0
        {:multi, services_prompt(catalog, page), max(length(catalog), 1)}

      "equipment" ->
        {:equipment, equipment_question(payload)}

      "availability_days" ->
        {:multi, numbered("Which days are you available? Reply SKIP to decide later.", @days), 7}

      "work_areas" ->
        {:multi,
         numbered(
           "Choose all the areas you can reach by public transport.",
           @work_areas
         ), length(@work_areas)}

      "office_cleaning_skill" ->
        {:text, "Have you cleaned offices?\n\n1. Yes\n2. No"}

      "childcare_experience" ->
        {:text, "Are you comfortable with supervised childcare?\n\n1. Yes\n2. No"}

      "lawn_care" ->
        {:menu, numbered("How confident are you with lawn care / outdoor work?", lawn_labels())}

      "drivers_license" ->
        {:text, driver_license_question(payload)}

      "cooking_course" ->
        {:text, "Have you completed a cooking course?\n\n1. Yes\n2. No"}

      "local_languages" ->
        {:multi, languages_prompt(), length(@languages)}

      "cpr_trained" ->
        {:text, cpr_question()}

      "cpr_provider" ->
        {:text, "Where did you take the CPR training?"}

      "cpr_year" ->
        {:text, "What year did you complete CPR training? Reply with a 4-digit year."}

      "cook_trained" ->
        {:text, cook_training_question(payload)}

      "cook_provider" ->
        {:text, "Where did you take the training?"}

      "cook_year" ->
        {:text, "What year did you complete that training? Reply with a 4-digit year."}

      "chef_association" ->
        {:text, "Are you part of a chef association?\n\n1. Yes\n2. No"}

      "chef_association_name" ->
        {:text, "Which chef association?"}

      "housekeeper_arrangements" ->
        {:multi, numbered("Which arrangements can you work?", arrangement_labels()), 2}

      "housekeeper_duties" ->
        {:multi, numbered("Which housekeeping tasks can you do?", duty_labels()), length(@duties)}

      "terms_agreement" ->
        {:text, @terms <> "\n\n1. Accept"}

      "background_check" ->
        {:text, @background <> "\n\n1. Accept"}

      _ ->
        nil
    end
  end

  def parse_roles(message) do
    case Mithril.WhatsApp.Recruitment.Parse.parse_multi_select(message, length(@roles)) do
      sel when is_list(sel) and sel != [] ->
        sel
        |> Enum.map(fn index -> @roles |> Enum.at(index - 1) |> elem(0) end)
        |> Enum.uniq()

      _ ->
        nil
    end
  end

  def client_description_choice(message) do
    Mithril.WhatsApp.Recruitment.Parse.parse_menu_choice(
      message,
      length(@client_descriptions) + 1
    )
  end

  def client_description_at(index) when index in 1..5,
    do: Enum.at(@client_descriptions, index - 1)

  def client_description_at(6), do: @own_description
  def client_description_at(_), do: nil

  def equipment_choice(message) do
    case Mithril.WhatsApp.Recruitment.Parse.equipment_choice(message) do
      nil -> nil
      n -> Enum.at(@equipment, n - 1)
    end
  end

  def equipment_question(payload) do
    question =
      cond do
        chef_only?(payload) ->
          "Do you have your own chef equipment?"

        cook?(payload) and not cleaner?(payload) ->
          "Do you have your own cooking equipment?"

        housekeeper?(payload) and not cleaner?(payload) ->
          "Do you have your own supplies for housekeeping?"

        gardener?(payload) and not cleaner?(payload) ->
          "Do you have your own lawn / outdoor equipment?"

        true ->
          "Do you have your own equipment for the services you offer?"
      end

    numbered(question, equipment_labels())
  end

  def day_names(indexes), do: Enum.map(indexes, &Enum.at(@days, &1 - 1))

  def work_area_names(indexes), do: Enum.map(indexes, &Enum.at(@work_areas, &1 - 1))

  def language_ids(indexes) do
    indexes
    |> Enum.map(fn index -> @languages |> Enum.at(index - 1) |> elem(0) end)
  end

  def lawn_value(index) do
    case Enum.at(@lawn, index - 1) do
      {value, _label} -> value
      _ -> nil
    end
  end

  def arrangement_ids(indexes) do
    indexes |> Enum.map(fn index -> @arrangements |> Enum.at(index - 1) |> elem(0) end)
  end

  def duty_ids(indexes) do
    indexes |> Enum.map(fn index -> @duties |> Enum.at(index - 1) |> elem(0) end)
  end

  def valid_year?(message) do
    case Integer.parse(String.trim(message)) do
      {year, ""} -> year >= 1950 and year <= Date.utc_today().year
      _ -> false
    end
  end

  def roles_prompt do
    lines =
      @roles
      |> Enum.with_index(1)
      |> Enum.map(fn {{_id, label}, index} -> "#{index}. #{label}" end)
      |> Enum.join("\n")

    "What work do you do?\n\nSelect every role you want to offer. You can choose more than one.\n\n#{lines}"
  end

  defp maybe_step(steps, true, step), do: steps ++ [step]
  defp maybe_step(steps, false, _step), do: steps

  defp fallback_services(role) do
    Map.get(@role_services, role, [])
    |> Enum.map(fn name -> %{"id" => role <> ":" <> name, "name" => name, "category" => role} end)
  end

  defp client_description_prompt do
    preset = numbered("How would customers describe you?", @client_descriptions)
    preset <> "\n#{length(@client_descriptions) + 1}. #{@own_description}"
  end

  defp languages_prompt do
    labels = Enum.map(@languages, &elem(&1, 1))
    numbered("Which languages do you speak? Reply SKIP if none of these.", labels)
  end

  defp lawn_labels, do: Enum.map(@lawn, &elem(&1, 1))
  defp equipment_labels, do: Enum.map(@equipment, &elem(&1, 1))
  defp arrangement_labels, do: Enum.map(@arrangements, &elem(&1, 1))
  defp duty_labels, do: Enum.map(@duties, &elem(&1, 1))

  defp driver_license_question(payload) do
    label =
      if driver?(payload),
        do: "Do you have a valid driver's license? Drivers need one to continue.",
        else: "Do you have a valid driver's license?"

    label <> "\n\n1. Yes\n2. No"
  end

  defp cpr_question do
    "CPR training is required for nannies.\n\nCPR (cardiopulmonary resuscitation) is emergency first aid that keeps blood and oxygen moving if someone's heart or breathing stops.\n\nDo you have CPR training?\n\n1. Yes\n2. No"
  end

  defp cook_training_question(payload) do
    {title, question} =
      if chef_only?(payload) do
        {"Chef training", "Do you have chef training?"}
      else
        {"Cook training", "Do you have cook training?"}
      end

    "#{title}\n\n#{question}\n\n1. Yes\n2. No"
  end

  defp services_prompt(catalog, page) do
    render_services_menu(
      catalog,
      page,
      "Bookable services you offer.\n\nOnly services for the roles you selected are listed. Customers only see you for the ones you check.",
      "No bookable services were found for the roles you selected. Reply SKIP to continue."
    )
  end

  def render_services_menu([], _page, _intro, empty), do: empty

  def render_services_menu(catalog, page, intro, _empty) do
    start = page * 8
    slice = Enum.slice(catalog, start, 8)

    lines =
      slice
      |> Enum.with_index(start + 1)
      |> Enum.map(fn {item, index} ->
        name = item_field(item, :name)
        category = item_field(item, :category) || "Services"
        "#{index}. #{name} (#{category})"
      end)
      |> Enum.join("\n")

    more = if start + 8 < length(catalog), do: "\n\nReply MORE for more services.", else: ""

    "#{intro}\n\n#{lines}#{more}"
  end

  defp numbered(title, options) do
    lines =
      options
      |> Enum.with_index(1)
      |> Enum.map(fn {option, index} -> "#{index}. #{option}" end)
      |> Enum.join("\n")

    "#{title}\n\n#{lines}"
  end

  defp item_field(item, key) when is_map(item) do
    item[key] || item[Atom.to_string(key)]
  end

  defp down(nil), do: ""
  defp down(value), do: value |> to_string() |> String.downcase()

  defp contains?(text, needles), do: Enum.any?(needles, &String.contains?(text, &1))
end
