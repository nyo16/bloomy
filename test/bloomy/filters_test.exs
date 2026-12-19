defmodule Bloomy.FiltersTest do
  use ExUnit.Case, async: true

  alias Bloomy.{Counting, Learned, Scalable, Standard}

  describe "Standard Bloom Filter" do
    test "vectorized add_all and batch_member? match single operations" do
      items = Enum.map(1..200, &"item_#{&1}")
      absent = Enum.map(201..250, &"item_#{&1}")

      filter = Standard.new(500, false_positive_rate: 0.01) |> Standard.add_all(items)
      assert filter.items_count == 200
      assert Standard.add_all(filter, []) == filter
      assert Standard.batch_member?(filter, []) == %{}

      # Zero false negatives
      results = Standard.batch_member?(filter, items ++ absent)
      assert Enum.all?(items, &(results[&1] == true))

      # Empirical false positive rate stays low
      fps = Enum.count(absent, &(results[&1] == true))
      assert fps <= 5
    end

    test "union estimates overlapping items_count and preserves membership" do
      f1 = Standard.new(1000) |> Standard.add_all(["a", "b", "c"])
      f2 = Standard.new(1000) |> Standard.add_all(["b", "c", "d"])

      merged = Standard.union(f1, f2)
      for item <- ["a", "b", "c", "d"], do: assert(Standard.member?(merged, item))
      assert merged.items_count in 3..5
    end

    test "intersect keeps shared items" do
      f1 = Standard.new(1000) |> Standard.add_all(["a", "b", "c"])
      f2 = Standard.new(1000) |> Standard.add_all(["b", "c", "d"])

      inter = Standard.intersect(f1, f2)
      assert Standard.member?(inter, "b")
      assert Standard.member?(inter, "c")
      refute Standard.member?(inter, "a")
      refute Standard.member?(inter, "d")
    end

    test "info reports integer memory_bytes" do
      info = Standard.new(1000) |> Standard.info()
      assert info.memory_bytes == info.size
      assert is_integer(info.memory_bytes)
    end
  end

  describe "Counting Bloom Filter" do
    test "supports 8, 16, and 32-bit counters and reports integer memory_bytes" do
      for width <- [8, 16, 32] do
        f = Counting.new(200, counter_width: width) |> Counting.add_all(["x", "y", "z"])
        info = Counting.info(f)
        assert info.counter_width == width
        assert info.memory_bytes == info.size * div(width, 8)
        assert is_integer(info.memory_bytes)
        assert Counting.member?(f, "x")
      end

      assert_raise ArgumentError, ~r/counter_width/, fn ->
        Counting.new(100, counter_width: 64)
      end
    end

    test "removing a non-member does not corrupt other items or items_count" do
      f = Counting.new(200) |> Counting.add("present")
      before_counters = Nx.to_flat_list(f.counters)

      f2 = Counting.remove(f, "never_added")
      assert f2.items_count == 1
      assert Nx.to_flat_list(f2.counters) == before_counters
      assert Counting.member?(f2, "present")
    end

    test "handles repeated add/remove and saturates at counter max without wrap-around" do
      f = Counting.new(10, counter_width: 8)
      # Add same item 260 times in one vectorized batch -> must saturate at 255, never wrap to 4!
      f = Counting.add_all(f, List.duplicate("hot_key", 260))
      info = Counting.info(f)
      assert info.max_counter == 255
      assert info.overflow_risk == true
      assert Counting.member?(f, "hot_key")
    end

    test "union sums counters so deleting one item preserves colliding items" do
      # Small filter to ensure bucket collisions, plus identical item in both filters
      f1 = Counting.new(100) |> Counting.add("shared") |> Counting.add("only_1")
      f2 = Counting.new(100) |> Counting.add("shared") |> Counting.add("only_2")

      merged = Counting.union(f1, f2)
      assert Counting.member?(merged, "shared")
      assert Counting.member?(merged, "only_1")
      assert Counting.member?(merged, "only_2")

      # Removing "shared" once leaves count >= 1 because it was in BOTH filters
      after_one_remove = Counting.remove(merged, "shared")
      assert Counting.member?(after_one_remove, "shared")

      after_two_removes = Counting.remove(after_one_remove, "shared")
      refute Counting.member?(after_two_removes, "shared")
      assert Counting.member?(after_two_removes, "only_1")
      assert Counting.member?(after_two_removes, "only_2")
    end

    test "batch_member? matches individual member? queries" do
      f = Counting.new(200) |> Counting.add_all(["a", "b", "c"])
      assert Counting.batch_member?(f, []) == %{}

      assert Counting.batch_member?(f, ["a", "c", "missing"]) == %{
               "a" => true,
               "c" => true,
               "missing" => false
             }
    end
  end

  describe "Scalable Bloom Filter" do
    test "auto-scales with vectorized add_all and maintains Almeida FPR bound" do
      items = Enum.map(1..150, &"scale_item_#{&1}")
      filter = Scalable.new(20, false_positive_rate: 0.01) |> Scalable.add_all(items)

      info = Scalable.info(filter)
      assert info.slices_count > 1
      assert info.items_count == 150
      # Combined FPR stays bounded by target 0.01 (Almeida et al.)
      assert info.combined_false_positive_rate <= 0.011
      assert info.total_memory_bytes == info.total_size

      # Zero false negatives via both member? and batch_member?
      results = Scalable.batch_member?(filter, items ++ ["not_present_1", "not_present_2"])
      assert Enum.all?(items, &(results[&1] == true))
      assert results["not_present_1"] == false
    end

    test "validates growth_factor, error_tightening_ratio, and false_positive_rate" do
      assert_raise ArgumentError, ~r/growth_factor/, fn ->
        Scalable.new(100, growth_factor: 1)
      end

      assert_raise ArgumentError, ~r/error_tightening_ratio/, fn ->
        Scalable.new(100, error_tightening_ratio: 1.0)
      end

      assert_raise ArgumentError, ~r/false_positive_rate/, fn ->
        Scalable.new(100, false_positive_rate: 0.0)
      end
    end

    test "clear resets to single empty slice and add_slice adds a slice" do
      filter = Scalable.new(10) |> Scalable.add_all(Enum.map(1..30, &"x_#{&1}"))
      assert length(Scalable.all_slices(filter)) > 1

      cleared = Scalable.clear(filter)
      assert length(Scalable.all_slices(cleared)) == 1
      assert cleared.items_count == 0
      refute Scalable.member?(cleared, "x_1")

      grown = Scalable.add_slice(cleared)
      assert length(Scalable.all_slices(grown)) == 2
      assert Scalable.current_slice(grown) == hd(Scalable.all_slices(grown))
    end
  end

  describe "Learned Bloom Filter" do
    test "guarantees zero false negatives even for low-scoring added items" do
      training = %{
        positive: Enum.map(1..30, &"valid_user_#{&1}"),
        negative: Enum.map(1..30, &"spam_bot_#{&1}")
      }

      filter =
        Learned.new(200, confidence_threshold: 0.7)
        |> Learned.train(training, epochs: 80, learning_rate: 0.2)

      assert filter.trained == true

      # Add both positive-looking and negative-looking items
      added = ["valid_user_999", "spam_bot_999", "completely_random_key"]
      filter = Learned.add_all(filter, added)

      # Zero false negatives guaranteed!
      for item <- added do
        assert Learned.member?(filter, item) == true
      end

      # Batch member? agrees and rejects unseen negatives
      batch = Learned.batch_member?(filter, added ++ ["spam_bot_1", "spam_bot_2"])
      for item <- added, do: assert(batch[item] == true)
      assert batch["spam_bot_1"] == false
      assert batch["spam_bot_2"] == false

      # Model should have offloaded positive-looking items from the backup filter
      assert filter.backup_filter.items_count < length(added)
    end

    test "items added before training remain members after training" do
      filter = Learned.new(200) |> Learned.add("early_item")
      assert Learned.member?(filter, "early_item")

      training = %{
        positive: ["good_1", "good_2", "good_3"],
        negative: ["bad_1", "bad_2", "bad_3"]
      }

      trained = Learned.train(filter, training)
      assert Learned.member?(trained, "early_item")
    end

    test "validates options and training data" do
      assert_raise ArgumentError, ~r/confidence_threshold/, fn ->
        Learned.new(100, confidence_threshold: 1.5)
      end

      assert_raise ArgumentError, ~r/positive and negative/, fn ->
        Learned.new(100) |> Learned.train(%{positive: ["a"], negative: []})
      end
    end
  end
end
