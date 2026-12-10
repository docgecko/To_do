defmodule ToDoWeb.BoardLive.ShowTest do
  use ToDoWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias ToDo.Boards

  setup :register_and_log_in_user

  setup %{user: user} do
    {:ok, board} = Boards.create_board(%{"name" => "Work", "color" => "#3b82f6", "owner_id" => user.id})
    {:ok, grp} = Boards.create_category(%{"board_id" => "#{board.id}", "name" => "Delivery"})

    {:ok, col} =
      Boards.create_category(%{"board_id" => "#{board.id}", "name" => "Now", "parent_id" => "#{grp.id}"})

    {:ok, task} = Boards.create_task(%{"title" => "Write the report", "category_id" => "#{col.id}"})
    %{board: board, col: col, task: task}
  end

  # The board's horizontal scroll position must survive opening and saving a
  # task. That depends on two things in the markup: the scroll container is
  # keyed and carries the KeepScroll hook, and modals open inside a permanent
  # slot instead of being inserted ahead of the board (which makes the DOM
  # patch re-create or move the scroll container, resetting it to the start).
  test "editing a task leaves the board's scroll container in place", %{conn: conn, board: board, task: task} do
    {:ok, lv, _html} = live(conn, ~p"/boards/#{board.id}")

    scroll = "#board-body > #board-#{board.id}-scroll[phx-hook='KeepScroll']"
    assert has_element?(lv, "#board-modals")
    assert has_element?(lv, scroll)
    assert has_element?(lv, "#{scroll} #board-#{board.id}-groups")
    refute has_element?(lv, "#board-modals form")

    # Opening the task: the modal appears inside the slot, not beside the board.
    lv |> element("button[phx-click='edit_task'][phx-value-id='#{task.id}']") |> render_click()
    assert has_element?(lv, "#board-modals #task-modal form[phx-submit='save_task']")
    refute has_element?(lv, "#board-body form[phx-submit='save_task']")
    assert has_element?(lv, scroll)
    # The clicked card now survives the patch and keeps focus, so the title
    # field is focused explicitly rather than relying on autofocus.
    assert has_element?(lv, "#task-modal input[name='task[title]'][phx-mounted]")

    # Saving closes it; the slot and the keyed scroll container are still there.
    lv
    |> form("#board-modals form[phx-submit='save_task']", task: %{title: "Write the final report"})
    |> render_submit()

    refute has_element?(lv, "#board-modals form")
    assert has_element?(lv, "#board-modals")
    assert has_element?(lv, scroll)
    assert Boards.get_task!(task.id).title == "Write the final report"
  end

  test "the group and column modals open in the same slot", %{conn: conn, board: board, col: col} do
    {:ok, lv, _html} = live(conn, ~p"/boards/#{board.id}")

    lv |> element("button[phx-click='edit_column'][phx-value-id='#{col.id}']") |> render_click()
    assert has_element?(lv, "#board-modals form")
    refute has_element?(lv, "#board-body form")
  end
end
