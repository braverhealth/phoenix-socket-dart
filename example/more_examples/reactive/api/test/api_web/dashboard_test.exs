defmodule ApiWeb.DashboardTest do
  use ApiWeb.ConnCase, async: true

  test "renders the dashboard home page", %{conn: conn} do
    dashboard = get(conn, "/dashboard")
    home_path = redirected_to(dashboard)

    assert conn |> get(home_path) |> html_response(200) =~ "Phoenix LiveDashboard"
  end
end
