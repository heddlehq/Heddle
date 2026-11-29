defmodule HeddleUI.Components.RunTrigger do
  @moduledoc """
  What started a run, as `HeddleCore.Executions.trigger/1` names it: its name in the
  reader's language, its icon, and a chip with both.
  """
  use HeddleUI, :html

  @doc "The name of `trigger`, in the language of the person reading it."
  def label("manual"), do: gettext("Manual")
  def label("api"), do: gettext("API")
  def label("webhook"), do: gettext("Webhook")
  def label("schedule"), do: gettext("Schedule")
  def label("form"), do: gettext("Form")
  def label("poll"), do: gettext("Polling")
  def label("hook"), do: gettext("Integration event")
  def label("error"), do: gettext("Error flow")
  def label("subflow"), do: gettext("Subflow")
  def label("section"), do: gettext("Section")
  def label("package"), do: gettext("Integration")
  def label(other), do: to_string(other)

  def icon_name("api"), do: "hero-code-bracket-micro"
  def icon_name("webhook"), do: "hero-globe-alt-micro"
  def icon_name("schedule"), do: "hero-clock-micro"
  def icon_name("form"), do: "hero-document-text-micro"
  def icon_name("poll"), do: "hero-arrow-path-rounded-square-micro"
  def icon_name("hook"), do: "hero-bolt-micro"
  def icon_name("error"), do: "hero-exclamation-triangle-micro"
  def icon_name("subflow"), do: "hero-arrow-turn-down-right-micro"
  def icon_name("section"), do: "hero-rectangle-group-micro"
  def icon_name("package"), do: "hero-puzzle-piece-micro"
  def icon_name(_manual), do: "hero-cursor-arrow-rays-micro"

  attr :trigger, :string, required: true
  attr :class, :any, default: nil

  def chip(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center gap-1 rounded-md bg-gray-100 px-1.5 py-0.5 text-[11px] font-medium text-gray-600 dark:bg-slate-800 dark:text-gray-300",
      @class
    ]}>
      <.icon name={icon_name(@trigger)} class="size-3" />
      {label(@trigger)}
    </span>
    """
  end
end
