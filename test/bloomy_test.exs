defmodule BloomyTest do
  use ExUnit.Case, async: true

  doctest Bloomy
  doctest Bloomy.BitArray
  doctest Bloomy.Hash
  doctest Bloomy.Params
  doctest Bloomy.Standard
  doctest Bloomy.Counting
  doctest Bloomy.Scalable
  doctest Bloomy.Learned
  doctest Bloomy.Operations
  doctest Bloomy.Serialization

  describe "Bloomy top-level API" do
    test "raises on unknown filter type" do
      assert_raise ArgumentError, ~r/Unknown bloom filter type/, fn ->
        Bloomy.new(100, type: :unknown)
      end
    end

    test "remove/2 raises for non-counting filters" do
      filter = Bloomy.new(100)

      assert_raise ArgumentError, ~r/only supported for counting/, fn ->
        Bloomy.remove(filter, "item")
      end
    end

    test "train/3 raises for non-learned filters" do
      filter = Bloomy.new(100)

      assert_raise ArgumentError, ~r/only supported for learned/, fn ->
        Bloomy.train(filter, %{positive: ["a"], negative: ["b"]})
      end
    end

    test "Bloomy.Behaviour.implements?/1 detects behaviour modules" do
      assert Bloomy.Behaviour.implements?(Bloomy.Standard)
      assert Bloomy.Behaviour.implements?(Bloomy.Counting)
      assert Bloomy.Behaviour.implements?(Bloomy.Scalable)
      assert Bloomy.Behaviour.implements?(Bloomy.Learned)
      refute Bloomy.Behaviour.implements?(Bloomy.Hash)
      refute Bloomy.Behaviour.implements?(:nonexistent_module_xyz)
    end
  end

  describe "EXLA backend support" do
    test "Standard filter works on EXLA.Backend" do
      filter =
        Bloomy.new(500, backend: EXLA.Backend)
        |> Bloomy.add("one")
        |> Bloomy.add_all(["two", "three", "four"])

      assert Bloomy.info(filter).backend == EXLA.Backend
      assert Bloomy.member?(filter, "one")
      assert Bloomy.member?(filter, "four")
      refute Bloomy.member?(filter, "missing")

      results = Bloomy.batch_member?(filter, ["one", "three", "missing"])
      assert results == %{"one" => true, "three" => true, "missing" => false}
    end

    test "Counting filter works on EXLA.Backend" do
      filter =
        Bloomy.new(500, type: :counting, backend: EXLA.Backend)
        |> Bloomy.add("alpha")
        |> Bloomy.add_all(["beta", "gamma"])

      assert Bloomy.member?(filter, "alpha")
      assert Bloomy.member?(filter, "gamma")

      filter = Bloomy.remove(filter, "alpha")
      refute Bloomy.member?(filter, "alpha")
      assert Bloomy.member?(filter, "beta")
    end

    test "Scalable filter works on EXLA.Backend" do
      filter =
        Bloomy.new(10, type: :scalable, backend: EXLA.Backend)
        |> Bloomy.add_all(Enum.map(1..35, &"exla_#{&1}"))

      assert Bloomy.info(filter).slices_count > 1
      assert Bloomy.member?(filter, "exla_1")
      assert Bloomy.member?(filter, "exla_35")
    end

    test "Learned filter works on EXLA.Backend" do
      training = %{
        positive: Enum.map(1..10, &"user_#{&1}"),
        negative: Enum.map(1..10, &"spam_#{&1}")
      }

      filter =
        Bloomy.new(200, type: :learned, backend: EXLA.Backend)
        |> Bloomy.train(training)
        |> Bloomy.add("user_1")
        |> Bloomy.add("spam_99")

      assert Bloomy.member?(filter, "user_1")
      assert Bloomy.member?(filter, "spam_99")
    end

    test "Serialization loads directly onto EXLA.Backend" do
      binary =
        Bloomy.new(200)
        |> Bloomy.add_all(["a", "b", "c"])
        |> Bloomy.to_binary(compress: true)

      {:ok, loaded} = Bloomy.from_binary(binary, backend: EXLA.Backend)
      assert Bloomy.info(loaded).backend == EXLA.Backend
      assert Bloomy.member?(loaded, "b")
    end
  end
end
