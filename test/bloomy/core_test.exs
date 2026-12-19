defmodule Bloomy.CoreTest do
  use ExUnit.Case, async: true

  alias Bloomy.{BitArray, Hash, Params}

  describe "Bloomy.Hash" do
    test "produces deterministic hashes within 0..m-1" do
      h1 = Hash.hash("deterministic", 7, 1000) |> Nx.to_list()
      h2 = Hash.hash("deterministic", 7, 1000) |> Nx.to_list()

      assert h1 == h2
      assert length(h1) == 7
      assert Enum.all?(h1, &(&1 >= 0 and &1 < 1000))
    end

    test "hash_batch matches individual hash calls" do
      items = ["alpha", :beta, 42, 3.14, {:tuple, 1}]
      batch = Hash.hash_batch(items, 5, 500) |> Nx.to_list()

      individual = Enum.map(items, fn item -> Hash.hash(item, 5, 500) |> Nx.to_list() end)
      assert batch == individual
    end

    test "hash_batch handles empty list" do
      tensor = Hash.hash_batch([], 5, 500)
      assert Nx.shape(tensor) == {0, 0}
    end

    test "double_hash handles h2 being a multiple of m without collapsing slots" do
      m = Nx.tensor(100, type: :s64)
      indices = Nx.iota({5}, type: :s64)
      hashes = Hash.double_hash(Nx.tensor(7, type: :s64), Nx.tensor(200, type: :s64), indices, m)

      assert Nx.to_list(hashes) == [7, 8, 9, 10, 11]
    end

    test "to_binary prevents cross-type collisions and supports bigints" do
      assert Hash.to_binary("apple") != Hash.to_binary(:apple)
      assert Hash.to_binary(0) != Hash.to_binary(<<0::little-64>>)
      assert Hash.to_binary(-0.0) == Hash.to_binary(0.0)

      big1 = 1_000_000_000_000_000_000_000_000_001
      big2 = 1_000_000_000_000_000_000_000_000_002
      assert Hash.to_binary(big1) != Hash.to_binary(big2)
    end

    test "murmur3_hash and fnv1a_hash always return unsigned 32-bit integers" do
      for len <- [0, 1, 2, 3, 4, 5, 7, 8, 15, 64] do
        bin = :binary.copy(<<0xAB>>, len)
        m = Hash.murmur3_hash(bin)
        f = Hash.fnv1a_hash(bin)

        assert m >= 0 and m <= 0xFFFFFFFF
        assert f >= 0 and f <= 0xFFFFFFFF
      end
    end
  end

  describe "Bloomy.BitArray" do
    test "set, get, all_set?, count, fill_ratio, and clear" do
      ba = BitArray.new(100)
      assert BitArray.count(ba) == 0
      assert BitArray.fill_ratio(ba) == 0.0

      # Empty list is a no-op
      assert BitArray.set(ba, []) == ba
      assert BitArray.get(ba, []) == []
      assert BitArray.all_set?(ba, []) == true

      ba = BitArray.set(ba, [0, 10, 99])
      assert BitArray.get(ba, 0) == true
      assert BitArray.get(ba, 1) == false
      assert BitArray.get(ba, [0, 1, 10, 99]) == [true, false, true, true]
      assert BitArray.all_set?(ba, [0, 10, 99]) == true
      assert BitArray.all_set?(ba, [0, 1, 99]) == false
      assert BitArray.count(ba) == 3
      assert_in_delta BitArray.fill_ratio(ba), 0.03, 1.0e-6

      cleared = BitArray.clear(ba)
      assert BitArray.count(cleared) == 0
    end

    test "batch_all_set? evaluates 2D index tensors" do
      ba = BitArray.new(50) |> BitArray.set([1, 2, 3, 10, 20])
      indices_2d = Nx.tensor([[1, 2, 3], [1, 2, 4], [10, 20, 1]], type: :s64)

      assert BitArray.batch_all_set?(ba, indices_2d) == [true, false, true]
    end

    test "raises on out-of-bounds indices" do
      ba = BitArray.new(10)

      assert_raise ArgumentError, ~r/out of bounds/, fn -> BitArray.get(ba, -1) end
      assert_raise ArgumentError, ~r/out of bounds/, fn -> BitArray.get(ba, 10) end
      assert_raise ArgumentError, ~r/out of bounds/, fn -> BitArray.set(ba, [1, 10]) end
    end

    test "union and intersect work across different sizes error and cross-backend" do
      ba1 = BitArray.new(20) |> BitArray.set([1, 2, 3])
      ba2 = BitArray.new(20) |> BitArray.set([2, 3, 4])

      u = BitArray.union(ba1, ba2)
      assert BitArray.count(u) == 4
      assert BitArray.get(u, [1, 2, 3, 4]) == [true, true, true, true]

      i = BitArray.intersect(ba1, ba2)
      assert BitArray.count(i) == 2
      assert BitArray.get(i, [1, 2, 3, 4]) == [false, true, true, false]

      ba_other = BitArray.new(30)
      assert_raise ArgumentError, fn -> BitArray.union(ba1, ba_other) end
      assert_raise ArgumentError, fn -> BitArray.intersect(ba1, ba_other) end

      # Cross-backend union/intersect
      ba_exla = BitArray.new(20, backend: EXLA.Backend) |> BitArray.set([3, 4, 5])
      u_cross = BitArray.union(ba1, ba_exla)
      assert BitArray.count(u_cross) == 5
    end
  end

  describe "Bloomy.Params" do
    test "calculates, validates, and summarizes parameters accurately" do
      params = Params.calculate(1000, 0.01)
      assert {:ok, ^params} = Params.validate(params)
      assert params.size == 9586
      assert params.hash_functions == 7
      assert_in_delta params.actual_false_positive_rate, 0.01, 0.001

      summary = Params.summary(params)
      assert summary.capacity == 1000
      assert summary.size == 9586
      assert is_binary(summary.memory)
      assert is_binary(summary.theoretical_bit_packed_memory)
    end

    test "validate rejects invalid parameters" do
      base = Params.calculate(1000, 0.01)
      assert {:error, _} = Params.validate(%{base | size: 0})
      assert {:error, _} = Params.validate(%{base | hash_functions: 0})
      assert {:error, _} = Params.validate(%{base | hash_functions: 101})
      assert {:error, _} = Params.validate(%{base | capacity: 0})
      assert {:error, _} = Params.validate(%{base | false_positive_rate: 1.0})
      assert {:error, _} = Params.validate(%{base | size: 2_000_000_000})
    end

    test "estimate_item_count handles empty, partial, and saturated filters" do
      assert Params.estimate_item_count(1000, 7, 0.0) == 0
      assert Params.estimate_item_count(9586, 7, 0.5) > 900
      assert Params.estimate_item_count(1000, 7, 1.0) == round(1000 / 7)
    end
  end
end
