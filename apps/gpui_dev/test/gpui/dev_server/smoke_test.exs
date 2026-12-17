defmodule GPUI.DevServer.SmokeTest do
  use ExUnit.Case, async: true

  alias GPUI.DevServer.Smoke

  @moduletag :tmp_dir

  test "slugs are never dots or paths" do
    for name <- [".", "..", "../..", "/", "a/../b", "", "  "] do
      slug = Smoke.slug(name)
      assert slug =~ ~r/\A[a-z0-9_-]+\z/, "#{inspect(name)} gave #{inspect(slug)}"
    end

    assert Smoke.slug("Save Profile!") == "save-profile"
  end

  test "trace directories stay strictly inside the artifacts root, one per flow file",
       %{tmp_dir: root} do
    for name <- [".", "..", "../../etc", "save profile"] do
      dir = Smoke.trace_dir(root, "/flows/x.json", name, 1)
      assert Path.dirname(dir) == root
    end

    assert Smoke.trace_dir(root, "/flows/a.json", "save profile", 1) !=
             Smoke.trace_dir(root, "/flows/b.json", "save-profile", 1)

    assert Smoke.trace_dir(root, "/f.json", "x", 2) =~ ~r/-attempt-2\z/
  end

  test "only directories inside the root are removed", %{tmp_dir: root} do
    inside = Path.join(root, "flow-1234")
    File.mkdir_p!(inside)
    assert :ok = Smoke.remove_inside!(root, inside)
    refute File.exists?(inside)

    for outside <- [root, Path.join(root, ".."), Path.dirname(root), "/"] do
      assert_raise ArgumentError, ~r/refusing to delete/, fn ->
        Smoke.remove_inside!(root, outside)
      end
    end

    assert File.dir?(root)
  end
end
