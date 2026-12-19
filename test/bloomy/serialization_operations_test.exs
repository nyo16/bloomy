defmodule Bloomy.SerializationOperationsTest do
  use ExUnit.Case, async: true

  alias Bloomy.{Operations, Serialization}

  describe "Bloomy.Operations" do
    test "from_list handles empty lists, all filter types, and forwards options" do
      empty = Operations.from_list([])
      assert empty.params.capacity == 1
      assert empty.items_count == 0

      counting = Operations.from_list(["a", "b"], type: :counting, counter_width: 16)
      assert counting.counter_width == 16
      assert Bloomy.member?(counting, "a")

      scalable = Operations.from_list(Enum.map(1..25, &"s_#{&1}"), type: :scalable, capacity: 10)
      assert Bloomy.info(scalable).slices_count > 1
      assert Bloomy.member?(scalable, "s_25")

      learned = Operations.from_list(["l1", "l2"], type: :learned, confidence_threshold: 0.8)
      assert learned.confidence_threshold == 0.8
      assert Bloomy.member?(learned, "l1")
    end

    test "batch_member? works for all 4 filter types" do
      for type <- [:standard, :counting, :scalable, :learned] do
        filter = Bloomy.new(100, type: type) |> Bloomy.add_all(["k1", "k2"])
        res = Bloomy.batch_member?(filter, ["k1", "k2", "k3"])
        assert res == %{"k1" => true, "k2" => true, "k3" => false}
      end
    end

    test "compatible? checks type, params, counter_width, and unsupported types" do
      s1 = Bloomy.new(100)
      s2 = Bloomy.new(100)
      s3 = Bloomy.new(200)

      assert Operations.compatible?(s1, s2) == :ok
      assert {:error, _} = Operations.compatible?(s1, s3)

      c8 = Bloomy.new(100, type: :counting, counter_width: 8)
      c16 = Bloomy.new(100, type: :counting, counter_width: 16)
      assert {:error, _} = Operations.compatible?(c8, c16)
      assert {:error, _} = Operations.compatible?(s1, c8)

      sc = Bloomy.new(100, type: :scalable)
      assert {:error, _} = Operations.compatible?(sc, sc)
    end

    test "jaccard_similarity and overlap_coefficient" do
      f1 = Bloomy.new(1000) |> Bloomy.add_all(["a", "b"])
      f2 = Bloomy.new(1000) |> Bloomy.add_all(["a", "b", "c", "d"])

      assert_in_delta Operations.jaccard_similarity(f1, f1), 1.0, 1.0e-6
      sim = Operations.jaccard_similarity(f1, f2)
      assert sim > 0.3 and sim < 0.7

      overlap = Operations.overlap_coefficient(f1, f2)
      assert_in_delta overlap, 1.0, 1.0e-6

      empty = Bloomy.new(1000)
      assert Operations.jaccard_similarity(empty, empty) == 1.0
      assert Operations.overlap_coefficient(empty, empty) == 0.0
    end
  end

  describe "Bloomy.Serialization" do
    test "round-trips all 4 filter types with and without compression" do
      standard = Bloomy.new(500) |> Bloomy.add_all(["s1", "s2", "s3"])

      counting =
        Bloomy.new(500, type: :counting, counter_width: 16) |> Bloomy.add_all(["c1", "c2"])

      scalable = Bloomy.new(20, type: :scalable) |> Bloomy.add_all(Enum.map(1..60, &"sc_#{&1}"))

      learned =
        Bloomy.new(500, type: :learned)
        |> Bloomy.train(%{positive: ["good_1", "good_2"], negative: ["bad_1", "bad_2"]})
        |> Bloomy.add_all(["good_1", "outlier_1"])

      cases = [
        {standard, ["s1", "s3"], "absent"},
        {counting, ["c1", "c2"], "absent"},
        {scalable, ["sc_1", "sc_60"], "absent"},
        {learned, ["good_1", "outlier_1"], "bad_1"}
      ]

      for {filter, present, absent} <- cases do
        raw = Serialization.to_binary(filter, compress: false)
        compressed = Serialization.to_binary(filter, compress: true)

        assert byte_size(compressed) < byte_size(raw)

        for bin <- [raw, compressed] do
          assert {:ok, loaded} = Serialization.from_binary(bin)

          for item <- present do
            assert Bloomy.member?(loaded, item) == true
          end

          refute Bloomy.member?(loaded, absent)
        end
      end
    end

    test "save and load file round-trip" do
      path =
        Path.join(System.tmp_dir!(), "bloomy_unit_#{System.unique_integer([:positive])}.bloom")

      try do
        filter = Bloomy.new(500) |> Bloomy.add_all(["file_a", "file_b"])
        assert :ok = Serialization.save(filter, path, compress: true)
        assert {:ok, loaded} = Serialization.load(path)
        assert Bloomy.member?(loaded, "file_a")
        assert Bloomy.member?(loaded, "file_b")
      after
        File.rm(path)
      end

      assert {:error, :enoent} = Serialization.load("/nonexistent/path/filter.bloom")
    end

    test "returns {:error, _} safely on corrupted, truncated, or unsafe binaries" do
      assert {:error, _} = Serialization.from_binary(<<"not a bloomy file">>)

      # Wrong version
      bad_ver = <<"BLMY", 99::32, 0::8, 0::8, 0::32, 0::32>>
      assert {:error, "Unsupported version:" <> _} = Serialization.from_binary(bad_ver)

      # Truncated payload (previously raised MatchError)
      truncated = <<"BLMY", 1::32, 0::8, 0::8, 100::32, 100::32, "short">>
      assert {:error, _} = Serialization.from_binary(truncated)

      # Invalid zlib data
      meta_bin =
        :erlang.term_to_binary(%{
          size: 10,
          hash_functions: 3,
          capacity: 5,
          false_positive_rate: 0.01,
          items_count: 0
        })

      bad_zlib =
        <<"BLMY", 1::32, 0::8, 1::8, byte_size(meta_bin)::32, 5::32, meta_bin::binary, "xxxxx">>

      assert {:error, _} = Serialization.from_binary(bad_zlib)

      # Unsafe atom in metadata binary (must be rejected by [:safe])
      # Construct ETF containing an atom that does not exist in the atom table
      unique_atom_name = "bloomy_unsafe_atom_#{System.unique_integer([:positive])}"
      # ETF: version 131, small_atom_utf8_ext (119), len, bytes
      unsafe_etf = <<131, 119, byte_size(unique_atom_name)::8, unique_atom_name::binary>>

      unsafe_bin =
        <<"BLMY", 1::32, 0::8, 0::8, byte_size(unsafe_etf)::32, 0::32, unsafe_etf::binary>>

      assert {:error, _} = Serialization.from_binary(unsafe_bin)

      # Wrong tensor byte length
      wrong_len =
        <<"BLMY", 1::32, 0::8, 0::8, byte_size(meta_bin)::32, 3::32, meta_bin::binary, 0, 0, 0>>

      assert {:error, _} = Serialization.from_binary(wrong_len)
    end
  end
end
