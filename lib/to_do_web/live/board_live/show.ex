defmodule ToDoWeb.BoardLive.Show do
  use ToDoWeb, :live_view

  alias ToDo.Boards
  alias ToDo.Boards.{Category, Task}
  alias ToDo.Goals
  alias ToDoWeb.ShareDialog

  @group_presets ~w(#fbbf24 #f97316 #f43f5e #ec4899 #8b5cf6 #3b82f6 #10b981 #64748b)

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    user = socket.assigns.current_scope.user
    board = Boards.get_visible_board!(id, user.id) |> Boards.load_board()

    # Stamp this as the user's most recently viewed board so the sidebar shows
    # it next time they land on /today, /upcoming, /boards, etc.
    {:ok, _} = Boards.remember_last_board(user, board.id)

    {:ok,
     socket
     |> assign(:board, board)
     |> assign(:permission, board.permission)
     |> assign(:can_edit?, board.permission in ["owner", "edit"])
     |> assign(:is_owner?, board.permission == "owner")
     |> assign(:filter_group_id, nil)
     |> assign(:share_target, nil)
     |> assign(:group_presets, @group_presets)
     |> assign(:my_goals, Goals.list_active_goals(user.id))
     |> assign_task_goals(board)
     |> close_modal()}
  end

  # Chip data: goals tagged on every task currently on the board, batched
  # into one query. Re-run whenever the board reloads.
  defp assign_task_goals(socket, board) do
    task_ids =
      for group <- board.groups, col <- group.children, task <- col.tasks, do: task.id

    assign(socket, :task_goals, Goals.goals_by_task_ids(task_ids))
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filter =
      case params["group"] do
        nil -> nil
        "" -> nil
        v -> String.to_integer(v)
      end

    # If the URL id has changed since mount (a patch across boards, or
    # any nav path that reuses the LV instance), refetch the board so
    # @board matches the URL. Otherwise the page renders the previous
    # board's groups/columns at the new URL — which shows up as
    # "empty" or partial content until the user navigates away and back.
    socket = maybe_reload_board_for_url(socket, params["id"])

    socket =
      socket
      |> assign(:filter_group_id, filter)
      # Capture an optional return_to. When set (e.g. by smart-list "+ Add task"
      # links), close_modal/1 navigates here instead of leaving the user
      # stranded on the board's All tab. Keep this on the socket only — the
      # URL is stripped once the modal opens.
      |> assign_new(:return_to, fn -> nil end)
      |> maybe_set_return_to(params["return_to"])

    cond do
      params["edit"] not in [nil, ""] ->
        {:noreply, handle_modal_param(socket, :edit, params["edit"])}

      params["new"] not in [nil, ""] ->
        {:noreply, handle_modal_param(socket, :new, params["new"])}

      true ->
        {:noreply, socket}
    end
  end

  # Only accept internal paths to prevent the URL param from being abused as
  # an open redirect. `//host/...` would be cross-origin, `https://...` likewise.
  defp maybe_set_return_to(socket, nil), do: socket
  defp maybe_set_return_to(socket, ""), do: socket

  defp maybe_set_return_to(socket, "/" <> rest = path) when is_binary(path) do
    if String.starts_with?(rest, "/"), do: socket, else: assign(socket, :return_to, path)
  end

  defp maybe_set_return_to(socket, _), do: socket

  # Refetch @board when the URL's :id no longer matches. Handles the case
  # where the LV is reused across board ids (e.g. sidebar patch navigation
  # or any future in-place board switch): without this, @board reflects
  # the board mount saw and the page renders the wrong board's data.
  defp maybe_reload_board_for_url(socket, nil), do: socket

  defp maybe_reload_board_for_url(socket, id_str) when is_binary(id_str) do
    case Integer.parse(id_str) do
      {id, ""} when id != socket.assigns.board.id ->
        user_id = socket.assigns.current_scope.user.id
        board = Boards.get_visible_board!(id, user_id) |> Boards.load_board()

        socket
        |> assign(:board, board)
        |> assign(:permission, board.permission)
        |> assign(:can_edit?, board.permission in ["owner", "edit"])
        |> assign(:is_owner?, board.permission == "owner")
        |> assign_task_goals(board)

      _ ->
        socket
    end
  end

  # Drives both ?edit=… and ?new=… deep-links. The smart-list views
  # navigate to `/boards/<id>?new=task:<column-id>` for their per-column
  # "+ Add task" buttons; without a `:new` clause we'd silently drop the
  # param and the user lands on the All view with no modal.
  defp handle_modal_param(socket, kind, target) do
    socket =
      case kind do
        :edit -> open_modal_from_target(socket, target)
        :new -> open_new_modal_from_target(socket, target)
      end

    push_patch(socket, to: ~p"/boards/#{socket.assigns.board.id}" <> filter_qs(socket), replace: true)
  end

  # Strip the ?edit=… / ?new=… so refreshes don't re-open and the URL stays
  # clean. Preserve the active group filter if any.
  defp filter_qs(socket) do
    case socket.assigns[:filter_group_id] do
      nil -> ""
      id -> "?group=#{id}"
    end
  end

  defp open_modal_from_target(socket, target) do
    if not socket.assigns.can_edit? do
      put_flash(socket, :info, "You only have view access to this board.")
    else
      case String.split(target, ":", parts: 2) do
        ["task", id] -> try_open(socket, &maybe_edit_task/2, id)
        ["column", id] -> try_open(socket, &maybe_edit_column/2, id)
        ["group", id] -> try_open(socket, &maybe_edit_group/2, id)
        _ -> socket
      end
    end
  end

  defp open_new_modal_from_target(socket, target) do
    if not socket.assigns.can_edit? do
      put_flash(socket, :info, "You only have view access to this board.")
    else
      case String.split(target, ":", parts: 2) do
        ["task", id] -> try_open(socket, &maybe_open_new_task/2, id)
        # `?new=group` — the sidebar's + on the "Board: …" header.
        ["group"] -> open_new_group_modal(socket)
        _ -> socket
      end
    end
  end

  defp maybe_open_new_task(socket, cid) do
    category = Boards.get_category!(cid)

    if category.board_id == socket.assigns.board.id do
      open_new_task_modal(socket, cid)
    else
      # Category belongs to a different board (or doesn't exist on this one)
      # — silently no-op rather than open the modal with cross-board context.
      socket
    end
  end

  # Shared by the header "+ Add group" button (handle_event) and the
  # sidebar's `?new=group` deep-link (handle_params).
  defp open_new_group_modal(socket) do
    params = %{"name" => "", "color" => "#fbbf24", "waiting" => "false"}

    socket
    |> assign(:modal, %{kind: :group, mode: :new})
    |> assign(:form_params, params)
    |> assign(:form, to_form(Category.changeset(%Category{}, params)))
  end

  # Shared between the in-board "+ Add task" button (handle_event) and the
  # smart-list deep-link `?new=task:<cid>` (handle_params).
  defp open_new_task_modal(socket, cid) when is_integer(cid) do
    params = %{
      "title" => "",
      "notes" => "",
      "due_at" => "",
      "repeat" => "",
      "repeat_every" => "1",
      "repeat_until" => "",
      "waiting" => "false",
      "estimated_minutes" => "",
      "category_id" => Integer.to_string(cid),
      "goal_ids" => []
    }

    socket
    |> assign(:modal, %{kind: :task, mode: :new, category_id: cid})
    |> assign(:form_params, params)
    |> assign(:form, to_form(Task.changeset(%Task{}, params)))
  end

  defp try_open(socket, fun, id) do
    case Integer.parse(id) do
      {int_id, ""} -> fun.(socket, int_id)
      _ -> socket
    end
  rescue
    Ecto.NoResultsError -> socket
  end

  defp maybe_edit_task(socket, id) do
    task = Boards.get_task!(id)
    board_id = socket.assigns.board.id
    category = Boards.get_category!(task.category_id)

    if category.board_id == board_id do
      open_task_edit_modal(socket, task)
    else
      socket
    end
  end

  defp maybe_edit_column(socket, id) do
    category = Boards.get_category!(id)

    if category.board_id == socket.assigns.board.id and not is_nil(category.parent_id) do
      open_column_edit_modal(socket, category)
    else
      socket
    end
  end

  defp maybe_edit_group(socket, id) do
    category = Boards.get_category!(id)

    if category.board_id == socket.assigns.board.id and is_nil(category.parent_id) do
      open_group_edit_modal(socket, category)
    else
      socket
    end
  end

  @impl true
  def handle_info({ShareDialog, :closed}, socket) do
    {:noreply, assign(socket, :share_target, nil)}
  end

  # -- share dialog --

  @impl true
  def handle_event("open_share_board", _params, socket) do
    {:noreply, assign(socket, :share_target, {:board, socket.assigns.board})}
  end

  def handle_event("open_share_task", %{"id" => id}, socket) do
    task = Boards.get_task!(id)

    {:noreply,
     socket
     |> close_modal()
     |> assign(:share_target, {:tasks, [task]})}
  end

  # -- task checkbox + sort handlers (no modal) --

  def handle_event("toggle_done", %{"id" => id}, socket) do
    require_edit!(socket)
    task = Boards.get_task!(id)
    {:ok, _} = Boards.toggle_task_done(task)
    {:noreply, reload_board(socket)}
  end

  def handle_event("reorder_tasks", %{"category_id" => category_id, "task_ids" => task_ids}, socket) do
    require_edit!(socket)
    category_id = String.to_integer(category_id)
    task_ids = Enum.map(task_ids, &String.to_integer/1)
    {:ok, _} = Boards.reorder_tasks(category_id, task_ids)
    {:noreply, reload_board(socket)}
  end

  def handle_event("reorder_categories", %{"scope" => scope, "scope_id" => scope_id, "category_ids" => ids}, socket) do
    require_edit!(socket)
    ids = Enum.map(ids, &String.to_integer/1)
    scope_id = String.to_integer(scope_id)

    board_id = socket.assigns.board.id

    scope_tuple =
      case scope do
        "board" ->
          if scope_id == board_id, do: {:board, board_id}

        "parent" ->
          parent = Boards.get_category!(scope_id)
          if parent.board_id == board_id, do: {:parent, scope_id}
      end

    if scope_tuple, do: Boards.reorder_categories(scope_tuple, ids)
    {:noreply, reload_board(socket)}
  end

  def handle_event(
        "move_category",
        %{
          "category_id" => category_id,
          "to_scope" => "parent",
          "to_scope_id" => to_parent_id,
          "from_category_ids" => from_ids,
          "to_category_ids" => to_ids
        },
        socket
      ) do
    require_edit!(socket)
    board_id = socket.assigns.board.id
    category_id = String.to_integer(category_id)
    to_parent_id = String.to_integer(to_parent_id)
    from_ids = Enum.map(from_ids, &String.to_integer/1)
    to_ids = Enum.map(to_ids, &String.to_integer/1)

    to_parent = Boards.get_category!(to_parent_id)
    moved = Boards.get_category!(category_id)

    if to_parent.board_id == board_id and moved.board_id == board_id and not is_nil(moved.parent_id) do
      Boards.move_column_between_parents(board_id, category_id, to_parent_id, from_ids, to_ids)
    end

    {:noreply, reload_board(socket)}
  end

  def handle_event("move_category", _params, socket),
    do: {:noreply, reload_board(socket)}

  # -- modal open/close --

  def handle_event("close_modal", _params, socket), do: {:noreply, close_modal(socket)}

  def handle_event("show_new_group", _params, socket) do
    require_edit!(socket)
    {:noreply, open_new_group_modal(socket)}
  end

  def handle_event("edit_group", %{"id" => id}, socket) do
    require_edit!(socket)
    category = Boards.get_category!(id)

    if category.board_id == socket.assigns.board.id and is_nil(category.parent_id) do
      {:noreply, open_group_edit_modal(socket, category)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("show_new_column", params, socket) do
    require_edit!(socket)

    preset_parent =
      case params["parent_id"] do
        nil -> nil
        "" -> nil
        v -> v
      end

    form_params = %{"name" => "", "parent_id" => preset_parent || "", "waiting" => "false"}

    {:noreply,
     socket
     |> assign(:modal, %{kind: :column, mode: :new})
     |> assign(:form_params, form_params)
     |> assign(:form, to_form(Category.changeset(%Category{}, form_params)))}
  end

  def handle_event("edit_column", %{"id" => id}, socket) do
    require_edit!(socket)
    category = Boards.get_category!(id)

    if category.board_id == socket.assigns.board.id and not is_nil(category.parent_id) do
      {:noreply, open_column_edit_modal(socket, category)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("show_new_task", %{"category_id" => cid}, socket) do
    require_edit!(socket)
    {:noreply, open_new_task_modal(socket, String.to_integer(cid))}
  end

  def handle_event("edit_task", %{"id" => id}, socket) do
    require_edit!(socket)
    task = Boards.get_task!(id)
    {:noreply, open_task_edit_modal(socket, task)}
  end

  # -- modal validation (live preview + error feedback) --

  def handle_event("validate_group", %{"category" => params}, socket) do
    subject = modal_subject(socket) || %Category{}

    changeset =
      subject
      |> Category.changeset(Map.put(params, "board_id", socket.assigns.board.id))
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(:form_params, Map.merge(socket.assigns.form_params, params))
     |> assign(:form, to_form(changeset))}
  end

  def handle_event("validate_column", %{"category" => params}, socket) do
    subject = modal_subject(socket) || %Category{}

    changeset =
      subject
      |> Category.changeset(Map.put(params, "board_id", socket.assigns.board.id))
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(:form_params, Map.merge(socket.assigns.form_params, params))
     |> assign(:form, to_form(changeset))}
  end

  def handle_event("validate_task", %{"task" => params}, socket) do
    subject = modal_subject(socket) || %Task{}

    changeset =
      subject
      |> Task.changeset(normalize_due_at(params))
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(:form_params, Map.merge(socket.assigns.form_params, params))
     |> assign(:form, to_form(changeset))}
  end

  # -- color preset picker (groups only) --

  def handle_event("pick_color", %{"color" => color}, socket) do
    params = Map.put(socket.assigns.form_params, "color", color)
    subject = modal_subject(socket) || %Category{}

    changeset =
      subject
      |> Category.changeset(Map.put(params, "board_id", socket.assigns.board.id))
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(:form_params, params)
     |> assign(:form, to_form(changeset))}
  end

  # -- estimate quick-pick (tasks only) --

  # `minutes` is "" for the Clear button, which cast/3 turns into nil.
  def handle_event("pick_estimate", %{"minutes" => minutes}, socket) do
    params = Map.put(socket.assigns.form_params, "estimated_minutes", minutes)
    subject = modal_subject(socket) || %Task{}

    changeset =
      subject
      |> Task.changeset(normalize_due_at(params))
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(:form_params, params)
     |> assign(:form, to_form(changeset))}
  end

  # -- save handlers --

  def handle_event("save_group", %{"category" => params}, socket) do
    require_edit!(socket)
    board_id = socket.assigns.board.id

    case socket.assigns.modal do
      %{kind: :group, mode: :new} ->
        attrs =
          params
          |> Map.put("board_id", board_id)
          |> Map.put("parent_id", nil)

        case Boards.create_category(attrs) do
          {:ok, _} -> {:noreply, socket |> close_modal() |> reload_board()}
          {:error, cs} -> {:noreply, assign(socket, :form, to_form(cs))}
        end

      %{kind: :group, mode: :edit, subject: subject} ->
        case Boards.update_category(subject, params) do
          {:ok, _} -> {:noreply, socket |> close_modal() |> reload_board()}
          {:error, cs} -> {:noreply, assign(socket, :form, to_form(cs))}
        end
    end
  end

  def handle_event("save_column", %{"category" => params}, socket) do
    require_edit!(socket)
    board_id = socket.assigns.board.id

    parent_id_str = params["parent_id"]

    cond do
      parent_id_str in [nil, ""] ->
        cs =
          (modal_subject(socket) || %Category{})
          |> Category.changeset(Map.put(params, "board_id", board_id))
          |> Ecto.Changeset.add_error(:parent_id, "is required")
          |> Map.put(:action, :validate)

        {:noreply,
         socket
         |> assign(:form_params, Map.merge(socket.assigns.form_params, params))
         |> assign(:form, to_form(cs))}

      true ->
        parent = Boards.get_category!(String.to_integer(parent_id_str))

        if parent.board_id != board_id do
          {:noreply, put_flash(socket, :error, "Invalid group.")}
        else
          case socket.assigns.modal do
            %{kind: :column, mode: :new} ->
              attrs =
                params
                |> Map.put("board_id", board_id)
                |> Map.put("parent_id", parent_id_str)

              case Boards.create_category(attrs) do
                {:ok, _} -> {:noreply, socket |> close_modal() |> reload_board()}
                {:error, cs} -> {:noreply, assign(socket, :form, to_form(cs))}
              end

            %{kind: :column, mode: :edit, subject: subject} ->
              case Boards.update_category(subject, params) do
                {:ok, _} -> {:noreply, socket |> close_modal() |> reload_board()}
                {:error, cs} -> {:noreply, assign(socket, :form, to_form(cs))}
              end
          end
        end
    end
  end

  def handle_event("save_task", %{"task" => params}, socket) do
    require_edit!(socket)
    user_id = socket.assigns.current_scope.user.id
    params = normalize_due_at(params)

    case socket.assigns.modal do
      %{kind: :task, mode: :new, category_id: cid} ->
        attrs =
          params
          |> Map.put("category_id", Integer.to_string(cid))
          |> Map.put("created_by_id", user_id)

        case Boards.create_task(attrs) do
          {:ok, task} ->
            :ok = Goals.replace_user_goal_tags(task, user_id, params["goal_ids"])
            {:noreply, socket |> close_modal() |> reload_board()}

          {:error, cs} ->
            {:noreply, assign(socket, :form, to_form(cs))}
        end

      %{kind: :task, mode: :edit, subject: subject} ->
        case Boards.update_task(subject, params) do
          {:ok, task} ->
            :ok = Goals.replace_user_goal_tags(task, user_id, params["goal_ids"])
            {:noreply, socket |> close_modal() |> reload_board()}

          {:error, cs} ->
            {:noreply, assign(socket, :form, to_form(cs))}
        end
    end
  end

  # -- deletes (fired from modal) --

  def handle_event("delete_task", %{"id" => id}, socket) do
    require_edit!(socket)
    task = Boards.get_task!(id)
    {:ok, _} = Boards.delete_task(task)
    {:noreply, socket |> close_modal() |> reload_board()}
  end

  def handle_event("delete_category", %{"id" => id}, socket) do
    require_edit!(socket)
    category = Boards.get_category!(id)

    if category.board_id == socket.assigns.board.id do
      {:ok, _} = Boards.delete_category(category)
    end

    {:noreply, socket |> close_modal() |> reload_board()}
  end

  # -- helpers --

  defp open_group_edit_modal(socket, %Category{} = category) do
    params = %{
      "name" => category.name,
      "color" => category.color || "#fbbf24",
      "waiting" => to_string(category.waiting)
    }

    socket
    |> assign(:modal, %{kind: :group, mode: :edit, subject: category})
    |> assign(:form_params, params)
    |> assign(:form, to_form(Category.changeset(category, params)))
  end

  defp open_column_edit_modal(socket, %Category{} = category) do
    params = %{
      "name" => category.name,
      "parent_id" => Integer.to_string(category.parent_id),
      "waiting" => to_string(category.waiting)
    }

    socket
    |> assign(:modal, %{kind: :column, mode: :edit, subject: category})
    |> assign(:form_params, params)
    |> assign(:form, to_form(Category.changeset(category, params)))
  end

  defp open_task_edit_modal(socket, %Task{} = task) do
    user_id = socket.assigns.current_scope.user.id

    params = %{
      "title" => task.title || "",
      "notes" => task.notes || "",
      "due_at" => due_input_value(task.due_at),
      "repeat" => task.repeat || "",
      "repeat_every" => to_string(task.repeat_every || 1),
      "repeat_until" => due_input_value(task.repeat_until),
      "waiting" => to_string(task.waiting),
      "estimated_minutes" => if(task.estimated_minutes, do: Integer.to_string(task.estimated_minutes), else: ""),
      "category_id" => Integer.to_string(task.category_id),
      "goal_ids" => Goals.user_goal_ids_for_task(task.id, user_id) |> Enum.map(&to_string/1)
    }

    socket
    |> assign(:modal, %{kind: :task, mode: :edit, subject: task})
    |> assign(:form_params, params)
    |> assign(:form, to_form(Task.changeset(task, params)))
  end

  defp close_modal(socket) do
    socket =
      socket
      |> assign(:modal, nil)
      |> assign(:form_params, %{})
      |> assign(:form, nil)

    # If we got here from a smart-list deep link (`?return_to=/today`),
    # navigate the user back. Clear the assign so subsequent in-board
    # close_modal calls don't bounce them away unexpectedly.
    case socket.assigns[:return_to] do
      nil ->
        socket

      path ->
        socket
        |> assign(:return_to, nil)
        |> push_navigate(to: path)
    end
  end

  defp modal_subject(%{assigns: %{modal: %{subject: subject}}}), do: subject
  defp modal_subject(_), do: nil

  defp normalize_due_at(params) do
    params
    |> normalize_datetime_field("due_at")
    |> normalize_datetime_field("repeat_until")
  end

  defp normalize_datetime_field(params, key) do
    case Map.get(params, key) do
      "" -> Map.put(params, key, nil)
      val when is_binary(val) -> Map.put(params, key, val <> ":00Z")
      _ -> params
    end
  end

  defp format_due(nil), do: nil

  defp format_due(%DateTime{} = dt) do
    Calendar.strftime(dt, "%a %d %b %Y · %H:%M")
  end

  defp due_input_value(nil), do: ""

  defp due_input_value(%DateTime{} = dt) do
    Calendar.strftime(dt, "%Y-%m-%dT%H:%M")
  end

  defp visible_groups(groups, nil), do: groups
  defp visible_groups(groups, id), do: Enum.filter(groups, &(&1.id == id))

  defp repeat_options do
    [
      {"No repeat", ""},
      {"Day(s)", "day"},
      {"Week(s)", "week"},
      {"Month(s)", "month"},
      {"Year(s)", "year"}
    ]
  end

  defp repeat_label(nil, _), do: nil
  defp repeat_label("", _), do: nil
  defp repeat_label(unit, every) when is_binary(unit) do
    every = if is_integer(every) and every > 0, do: every, else: 1

    case {unit, every} do
      {"day", 1} -> "Daily"
      {"week", 1} -> "Weekly"
      {"month", 1} -> "Monthly"
      {"year", 1} -> "Yearly"
      {u, n} -> "Every #{n} #{plural_unit(u)}"
    end
  end

  defp plural_unit("day"), do: "days"
  defp plural_unit("week"), do: "weeks"
  defp plural_unit("month"), do: "months"
  defp plural_unit("year"), do: "years"
  defp plural_unit(other), do: other

  defp require_edit!(socket) do
    if not socket.assigns.can_edit? do
      raise "unauthorized: view-only access"
    end
  end

  defp reload_board(socket) do
    user = socket.assigns.current_scope.user
    board = Boards.get_visible_board!(socket.assigns.board.id, user.id) |> Boards.load_board()

    socket
    |> assign(:board, board)
    |> assign_task_goals(board)
    # Tagging/untagging or ticking a task shifts goal done/total fractions.
    |> ToDoWeb.UserAuth.refresh_sidebar_goals()
  end

  defp find_group_by_id(_, nil), do: nil
  defp find_group_by_id(_, ""), do: nil

  defp find_group_by_id(groups, id) when is_binary(id) do
    case Integer.parse(id) do
      {int, ""} -> Enum.find(groups, &(&1.id == int))
      _ -> nil
    end
  end

  defp find_group_by_id(groups, id) when is_integer(id) do
    Enum.find(groups, &(&1.id == id))
  end

  defp column_accent_color(groups, parent_id) do
    case find_group_by_id(groups, parent_id) do
      nil -> "#64748b"
      %{color: nil} -> "#64748b"
      %{color: c} -> c
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.shell flash={@flash} current_scope={@current_scope} page_title={@board.name} active={:board} current_board={@board} current_group_id={@filter_group_id} unread_notifications={@unread_notifications} recent_notifications={@recent_notifications} sidebar_goals={@sidebar_goals} sidebar_goal_progress={@sidebar_goal_progress} inbox_count={@inbox_count}>
      <:actions>
        <span :if={!@is_owner?} class="badge badge-info">{@permission}</span>
        <button
          :if={@is_owner?}
          phx-click="open_share_board"
          class="btn btn-outline btn-sm"
        >
          Share
        </button>
        <button
          :if={@can_edit?}
          phx-click="show_new_group"
          class="btn btn-primary btn-sm"
        >
          + Add group
        </button>
        <button
          :if={@can_edit? && @board.groups != []}
          phx-click="show_new_column"
          class="btn btn-primary btn-sm"
        >
          + Add column
        </button>
      </:actions>

      <%!-- Modals live in a permanent, keyed slot. If a modal were inserted
           directly ahead of the board, the DOM patch would re-create (or
           move) the board's scroll container to make room, and a re-created
           container starts back at scrollLeft 0 — the board jumped to its
           start every time a task was opened. With a fixed slot, opening a
           modal only changes this div's children.

           Each modal's first field carries phx-mounted={JS.focus()} as well
           as autofocus: the browser only honours autofocus when nothing
           else has focus, and the card that was clicked to open the modal
           now survives the patch and keeps it. --%>
      <div id="board-modals">
      <%!-- Group modal --%>
      <.form_modal
        :if={@modal && @modal.kind == :group}
        id="group-modal"
        title={if @modal.mode == :new, do: "Create a group", else: "Edit group"}
        accent_color={@form_params["color"] || "#fbbf24"}
        on_cancel="close_modal"
      >
        <.form
          for={@form}
          phx-change="validate_group"
          phx-submit="save_group"
          class="space-y-5"
        >
          <.input
            field={@form[:name]}
            label="Name"
            placeholder="e.g. Functional, Operational, Waiting"
            required
            autofocus
            phx-mounted={JS.focus()}
          />

          <div>
            <label class="label pb-1.5">
              <span class="label-text font-medium">Color</span>
            </label>
            <.color_picker
              presets={@group_presets}
              selected={@form_params["color"] || "#fbbf24"}
              on_pick="pick_color"
              color_field="category[color]"
            />
          </div>

          <.input
            field={@form[:waiting]}
            type="checkbox"
            label="Treat this group as Waiting (its tasks show in the Waiting smart list)"
          />

          <div class="pt-2">
            <div class="text-xs font-semibold uppercase tracking-wide text-base-content/60 mb-2">
              Preview
            </div>
            <div
              class="px-3 py-2 rounded font-semibold text-white flex items-center gap-2"
              style={"background:#{@form_params["color"] || "#fbbf24"}"}
            >
              <span>
                {if @form_params["name"] in [nil, ""], do: "Group name", else: @form_params["name"]}
              </span>
              <span :if={@form_params["waiting"] == "true"} class="text-xs opacity-80">⏳ Waiting</span>
            </div>
          </div>

          <.modal_footer>
            <:destructive>
              <button
                :if={@modal.mode == :edit}
                type="button"
                phx-click="delete_category"
                phx-value-id={@modal.subject.id}
                data-confirm="Delete this group and everything in it? This cannot be undone."
                class="btn btn-ghost text-error"
              >
                Delete
              </button>
            </:destructive>
            <:secondary>
              <button type="button" phx-click="close_modal" class="btn btn-ghost">Cancel</button>
            </:secondary>
            <:primary>
              <.button type="submit" variant="primary">
                {if @modal.mode == :new, do: "Create group", else: "Save changes"}
              </.button>
            </:primary>
          </.modal_footer>
        </.form>
      </.form_modal>

      <%!-- Column modal --%>
      <.form_modal
        :if={@modal && @modal.kind == :column}
        id="column-modal"
        title={if @modal.mode == :new, do: "Create a column", else: "Edit column"}
        accent_color={column_accent_color(@board.groups, @form_params["parent_id"])}
        on_cancel="close_modal"
      >
        <.form
          for={@form}
          phx-change="validate_column"
          phx-submit="save_column"
          class="space-y-5"
        >
          <.input
            name="category[parent_id]"
            value={@form_params["parent_id"] || ""}
            label="Group"
            type="select"
            options={[{"Select a group…", ""} | Enum.map(@board.groups, &{&1.name, &1.id})]}
            required
          />

          <.input
            field={@form[:name]}
            label="Name"
            placeholder="e.g. Backlog, In Progress, Done"
            required
            autofocus
            phx-mounted={JS.focus()}
          />

          <.input
            field={@form[:waiting]}
            type="checkbox"
            label="Treat this column as Waiting (its tasks show in the Waiting smart list)"
          />

          <div class="pt-2">
            <div class="text-xs font-semibold uppercase tracking-wide text-base-content/60 mb-2">
              Preview
            </div>
            <div class="w-64 bg-base-100 rounded-lg shadow-sm border border-base-300">
              <div class="px-3 py-2 border-b border-base-300 font-medium text-sm bg-base-200 rounded-t-lg flex items-center justify-between gap-2">
                <span>
                  {if @form_params["name"] in [nil, ""],
                    do: "Column name",
                    else: @form_params["name"]}
                </span>
                <span :if={@form_params["waiting"] == "true"} class="text-xs text-base-content/60">
                  ⏳
                </span>
              </div>
              <div class="p-2 text-xs text-base-content/50">
                {case find_group_by_id(@board.groups, @form_params["parent_id"]) do
                  nil -> "No group selected"
                  g -> "In group: #{g.name}"
                end}
              </div>
            </div>
          </div>

          <.modal_footer>
            <:destructive>
              <button
                :if={@modal.mode == :edit}
                type="button"
                phx-click="delete_category"
                phx-value-id={@modal.subject.id}
                data-confirm="Delete this column and all its tasks? This cannot be undone."
                class="btn btn-ghost text-error"
              >
                Delete
              </button>
            </:destructive>
            <:secondary>
              <button type="button" phx-click="close_modal" class="btn btn-ghost">Cancel</button>
            </:secondary>
            <:primary>
              <.button type="submit" variant="primary">
                {if @modal.mode == :new, do: "Create column", else: "Save changes"}
              </.button>
            </:primary>
          </.modal_footer>
        </.form>
      </.form_modal>

      <%!-- Task modal --%>
      <.form_modal
        :if={@modal && @modal.kind == :task}
        id="task-modal"
        title={if @modal.mode == :new, do: "Create a task", else: "Edit task"}
        on_cancel="close_modal"
        max_width="max-w-xl"
      >
        <.form
          for={@form}
          phx-change="validate_task"
          phx-submit="save_task"
          class="space-y-4"
        >
          <.input
            field={@form[:title]}
            label="Title"
            placeholder="Task title"
            required
            autofocus
            phx-mounted={JS.focus()}
          />

          <.input
            field={@form[:notes]}
            type="textarea"
            label="Notes"
            rows="3"
            placeholder="Optional notes"
          />

          <div>
            <div class="flex gap-1 mb-1">
              <button type="button" data-due-set="0" class="btn btn-ghost btn-xs">Today</button>
              <button type="button" data-due-set="1" class="btn btn-ghost btn-xs">Tomorrow</button>
              <button type="button" data-due-set="clear" class="btn btn-ghost btn-xs">Clear</button>
            </div>
            <.input
              name="task[due_at]"
              value={@form_params["due_at"] || ""}
              type="datetime-local"
              label="Due"
            />
          </div>

          <div>
            <label class="label pb-1">
              <span class="label-text font-medium">Repeat</span>
            </label>
            <div class="flex items-end gap-2">
              <div class="shrink-0 w-20">
                <.input
                  name="task[repeat_every]"
                  value={@form_params["repeat_every"] || "1"}
                  type="number"
                  min="1"
                  label="Every"
                  disabled={@form_params["repeat"] in [nil, ""]}
                />
              </div>
              <div class="flex-1">
                <.input
                  name="task[repeat]"
                  value={@form_params["repeat"] || ""}
                  type="select"
                  label="Unit"
                  options={repeat_options()}
                />
              </div>
            </div>
          </div>

          <.input
            :if={@form_params["repeat"] not in [nil, ""]}
            name="task[repeat_until]"
            value={@form_params["repeat_until"] || ""}
            type="datetime-local"
            label="Repeat until (optional)"
          />

          <div>
            <div class="flex flex-wrap gap-1 mb-1">
              <button
                :for={{label, mins} <- [{"15m", "15"}, {"30m", "30"}, {"1h", "60"}, {"2h", "120"}, {"Half day", "240"}]}
                type="button"
                phx-click="pick_estimate"
                phx-value-minutes={mins}
                class={[
                  "btn btn-xs",
                  @form_params["estimated_minutes"] == mins && "btn-primary",
                  @form_params["estimated_minutes"] != mins && "btn-ghost"
                ]}
              >
                {label}
              </button>
              <button
                type="button"
                phx-click="pick_estimate"
                phx-value-minutes=""
                class="btn btn-ghost btn-xs"
              >
                Clear
              </button>
            </div>
            <.input
              name="task[estimated_minutes]"
              value={@form_params["estimated_minutes"] || ""}
              type="number"
              min="5"
              step="5"
              label="Estimate (minutes, optional)"
              placeholder="e.g. 45"
            />
          </div>

          <%!-- Goal tags: the current user's active goals as a checkbox
               group. Only YOUR tags are shown and managed here — a
               collaborator's tags on this task are untouched by saving.
               The hidden "" sentinel keeps task[goal_ids] present in the
               submit even when every box is unchecked, so un-tagging
               works (absent key would mean "no change" after the
               form_params merge). --%>
          <div :if={@my_goals != []}>
            <label class="label pb-1.5">
              <span class="label-text font-medium">Goals (optional)</span>
            </label>
            <input type="hidden" name="task[goal_ids][]" value="" />
            <div class="space-y-1.5">
              <label
                :for={goal <- @my_goals}
                class="flex items-center gap-2.5 cursor-pointer text-sm py-0.5"
              >
                <input
                  type="checkbox"
                  name="task[goal_ids][]"
                  value={goal.id}
                  checked={to_string(goal.id) in (@form_params["goal_ids"] || [])}
                  class="checkbox checkbox-sm"
                />
                <span class="w-2 h-2 rounded shrink-0" style={"background:#{goal.color || "#3b82f6"}"} />
                <span class="truncate">{goal.name}</span>
              </label>
            </div>
          </div>

          <.input
            field={@form[:waiting]}
            type="checkbox"
            label="Mark this task as Waiting (blocked / waiting on someone else)"
          />

          <.modal_footer>
            <:destructive>
              <button
                :if={@modal.mode == :edit}
                type="button"
                phx-click="delete_task"
                phx-value-id={@modal.subject.id}
                data-confirm="Delete this task?"
                class="btn btn-ghost text-error"
              >
                Delete
              </button>
              <button
                :if={@modal.mode == :edit and @is_owner?}
                type="button"
                phx-click="open_share_task"
                phx-value-id={@modal.subject.id}
                class="btn btn-ghost"
                title="Share this task with someone else"
              >
                <.icon name="hero-share" class="size-4" /> Share
              </button>
            </:destructive>
            <:secondary>
              <button type="button" phx-click="close_modal" class="btn btn-ghost">Cancel</button>
            </:secondary>
            <:primary>
              <.button type="submit" variant="primary">
                {if @modal.mode == :new, do: "Create task", else: "Save changes"}
              </.button>
            </:primary>
          </.modal_footer>
        </.form>
      </.form_modal>
      </div>

      <div id="board-body" class="space-y-4">
        <%!-- overflow-x-auto scopes horizontal kanban scroll to this
             region so it doesn't propagate up to <main> and drag the
             board header sideways. md:min-h-… stretches this container
             so its bottom (where the horizontal scrollbar lives)
             reaches the viewport floor even when columns are short.
             The negative bottom margin cancels <main>'s p-6 padding
             so the scrollbar sits at the viewport edge.

             The id keeps this element across patches and KeepScroll puts
             its horizontal position back if a patch disturbs it. --%>
        <div
          id={"board-#{@board.id}-scroll"}
          phx-hook="KeepScroll"
          class="pb-8 overflow-x-auto md:min-h-[calc(100vh-7rem)] md:-mb-6"
        >
          <%!--
            Layout pivot at the `md` breakpoint:
              * Mobile (< md): groups stack vertically full-width, columns
                inside each group also stack vertically. Each group fills
                the viewport width so it's actually readable; no
                horizontal scroll.
              * Desktop (≥ md): the classic kanban — groups arranged in a
                horizontally-scrolling row, columns inside each group also
                horizontal. `pr-4 sm:pr-6` lives ON the `min-w-max` flex
                (not on a parent wrapper) so the trailing right gutter is
                part of the scrollable content width and the rightmost
                column doesn't sit flush against the viewport edge.
          --%>
          <div
            id={"board-#{@board.id}-groups"}
            phx-hook={@can_edit? && "SortableCategories"}
            data-sort-scope="board"
            data-sort-scope-id={@board.id}
            class="flex flex-col gap-6 md:flex-row md:items-start md:min-w-max md:pr-6"
          >
            <div
              :for={group <- visible_groups(@board.groups, @filter_group_id)}
              id={"group-#{group.id}"}
              data-category-id={group.id}
              class="flex flex-col gap-2 w-full md:w-auto group/grp scroll-mt-20"
            >
              <%!-- Group header as a folder tab: a sheet with the group's
                   colour along its top edge and a drawing-sheet label. --%>
              <div
                class="min-w-[200px] flex items-stretch bg-base-100 border border-base-300 border-t-4"
                style={"border-top-color:#{group.color || "#64748b"}"}
              >
                <span
                  :if={@can_edit?}
                  data-category-drag-handle
                  class="cursor-grab select-none text-base-content/40 hover:text-base-content/70 px-3 py-2 flex items-center"
                  title="Drag to reorder group"
                >⋮⋮</span>
                <button
                  :if={@can_edit?}
                  phx-click="edit_group"
                  phx-value-id={group.id}
                  class="flex-1 text-left px-3 py-2 hover:bg-base-200 transition cursor-pointer flex items-center gap-2 uppercase text-xs font-semibold"
                  title="Click to edit group"
                >
                  <span class="flex-1">{group.name}</span>
                  <span :if={group.waiting} class="text-xs opacity-80" title="Waiting group">⏳</span>
                </button>
                <div :if={!@can_edit?} class="flex-1 px-3 py-2 flex items-center gap-2 uppercase text-xs font-semibold">
                  <span class="flex-1">{group.name}</span>
                  <span :if={group.waiting} class="text-xs opacity-80" title="Waiting group">⏳</span>
                </div>
              </div>

              <div
                id={"group-#{group.id}-cols"}
                phx-hook={@can_edit? && "SortableCategories"}
                data-sort-scope="parent"
                data-sort-scope-id={group.id}
                class="flex flex-col gap-2 md:flex-row md:items-start min-h-[80px]"
              >
                <div
                  :for={sub <- group.children}
                  data-category-id={sub.id}
                  class="w-full md:w-64 bg-base-100 border border-base-300 flex flex-col group/col"
                >
                  <div class="border-b border-base-300 bg-base-200 flex items-stretch">
                    <span
                      :if={@can_edit?}
                      data-category-drag-handle
                      class="cursor-grab select-none text-base-content/40 hover:text-base-content/70 px-3 py-2 flex items-center"
                      title="Drag to reorder column"
                    >⋮⋮</span>
                    <button
                      :if={@can_edit?}
                      phx-click="edit_column"
                      phx-value-id={sub.id}
                      class="flex-1 text-left font-medium text-sm px-3 py-2 hover:bg-base-300/60 transition cursor-pointer flex items-center gap-2"
                      title="Click to edit column"
                    >
                      <span class="flex-1">{sub.name}</span>
                      <span :if={sub.waiting} class="text-xs text-base-content/60" title="Waiting column">⏳</span>
                    </button>
                    <div :if={!@can_edit?} class="flex-1 font-medium text-sm px-3 py-2 flex items-center gap-2">
                      <span class="flex-1">{sub.name}</span>
                      <span :if={sub.waiting} class="text-xs text-base-content/60" title="Waiting column">⏳</span>
                    </div>
                  </div>

                  <ul
                    id={"category-#{sub.id}"}
                    phx-hook={@can_edit? && "SortableTasks"}
                    data-category-id={sub.id}
                    class="flex flex-col gap-1 p-2 min-h-[60px]"
                  >
                    <li
                      :for={task <- sub.tasks}
                      data-task-id={task.id}
                      class="relative bg-base-100 border border-base-300 rounded p-2 pt-2.5 text-sm hover:border-base-content/40 transition group"
                    >
                      <%!-- Folder tab in the group's colour along the card's top-left edge. --%>
                      <span class="pointer-events-none absolute -top-px -left-px h-1 w-9" style={"background:#{group.color || "#64748b"}"} />
                      <div class="flex items-start gap-2">
                        <span :if={@can_edit?} data-drag-handle class="cursor-grab select-none text-base-content/40 pt-0.5">⋮⋮</span>
                        <input
                          type="checkbox"
                          checked={task.done}
                          disabled={!@can_edit?}
                          phx-click={@can_edit? && "toggle_done"}
                          phx-value-id={task.id}
                          class="checkbox checkbox-xs mt-1"
                        />
                        <button
                          :if={@can_edit?}
                          type="button"
                          phx-click="edit_task"
                          phx-value-id={task.id}
                          class="flex-1 min-w-0 text-left cursor-pointer flex flex-col items-stretch"
                          title="Click to edit task"
                        >
                          <div class={["break-words leading-tight", task.done && "line-through text-base-content/50"]}>
                            {task.title}
                          </div>
                          <div :if={task.notes && task.notes != ""} class="text-xs text-base-content/60 leading-tight whitespace-pre-line">{task.notes}</div>
                          <div :if={task.due_at || task.estimated_minutes || repeat_label(task.repeat, task.repeat_every) || task.waiting} class="text-xs mt-2 flex flex-wrap items-center gap-x-2 gap-y-1 text-base-content/70">
                            <span :if={task.due_at} class="inline-flex items-center gap-1">
                              <.icon name="hero-clock" class="size-3.5" />
                              <span>{format_due(task.due_at)}</span>
                            </span>
                            <.estimate_chip minutes={task.estimated_minutes} />
                            <span :if={repeat_label(task.repeat, task.repeat_every)} class="inline-flex items-center gap-1" title="Repeats">
                              <.icon name="hero-arrow-path" class="size-3.5" />
                              <span>{repeat_label(task.repeat, task.repeat_every)}</span>
                            </span>
                            <span :if={task.waiting} class="inline-flex items-center gap-1" title="Waiting">
                              <span>⏳</span>
                              <span>Waiting</span>
                            </span>
                          </div>
                          <.goal_chips goals={@task_goals[task.id]} linked={false} />
                        </button>
                        <div :if={!@can_edit?} class="flex-1 min-w-0">
                          <div class={["break-words leading-tight", task.done && "line-through text-base-content/50"]}>
                            {task.title}
                          </div>
                          <div :if={task.notes && task.notes != ""} class="text-xs text-base-content/60 leading-tight whitespace-pre-line">{task.notes}</div>
                          <div :if={task.due_at || task.estimated_minutes || repeat_label(task.repeat, task.repeat_every) || task.waiting} class="text-xs mt-2 flex flex-wrap items-center gap-x-2 gap-y-1 text-base-content/70">
                            <span :if={task.due_at} class="inline-flex items-center gap-1">
                              <.icon name="hero-clock" class="size-3.5" />
                              <span>{format_due(task.due_at)}</span>
                            </span>
                            <.estimate_chip minutes={task.estimated_minutes} />
                            <span :if={repeat_label(task.repeat, task.repeat_every)} class="inline-flex items-center gap-1" title="Repeats">
                              <.icon name="hero-arrow-path" class="size-3.5" />
                              <span>{repeat_label(task.repeat, task.repeat_every)}</span>
                            </span>
                            <span :if={task.waiting} class="inline-flex items-center gap-1" title="Waiting">
                              <span>⏳</span>
                              <span>Waiting</span>
                            </span>
                          </div>
                          <.goal_chips goals={@task_goals[task.id]} />
                        </div>
                      </div>
                    </li>
                  </ul>

                  <div :if={@can_edit?} class="p-2 border-t border-base-300">
                    <button
                      phx-click="show_new_task"
                      phx-value-category_id={sub.id}
                      class="btn btn-ghost btn-xs w-full justify-start"
                    >
                      + Add task
                    </button>
                  </div>
                </div>

              </div>
            </div>
          </div>
        </div>

        <div :if={@board.groups == []} class="text-center text-base-content/60 py-16">
          No groups yet.
          <%= if @can_edit? do %>
            Click "Add group" to start (e.g. Functional, Operational, Waiting).
          <% end %>
        </div>
      </div>

      <.live_component
        :if={@share_target}
        module={ShareDialog}
        id="share-dialog"
        current_user={@current_scope.user}
        subject={@share_target}
      />
    </Layouts.shell>
    """
  end
end
