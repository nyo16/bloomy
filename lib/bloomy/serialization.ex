defmodule Bloomy.Serialization do
  @moduledoc """
  Serialization and deserialization for bloom filters.

  This module provides functionality to save bloom filters to binary format
  and load them back. Supports all bloom filter types (Standard, Counting,
  Scalable, and Learned).

  ## Binary Format

  The binary format includes:
  - Magic bytes for identification (4 bytes): `"BLMY"`
  - Version (4 bytes): Format version number (`1`)
  - Type (1 byte): Filter type (`0=standard`, `1=counting`, `2=scalable`, `3=learned`)
  - Compressed flag (1 byte): `0=uncompressed`, `1=zlib-compressed`
  - Metadata size (4 bytes)
  - Tensor data size (4 bytes)
  - Metadata: Erlang external term format (decoded with `[:safe]`)
  - Tensor data: Raw (or zlib-compressed) tensor bytes

  ## Examples

      iex> filter = Bloomy.Standard.new(1000) |> Bloomy.Standard.add("test")
      iex> binary = Bloomy.Serialization.to_binary(filter)
      iex> {:ok, loaded_filter} = Bloomy.Serialization.from_binary(binary)
      iex> Bloomy.Standard.member?(loaded_filter, "test")
      true
  """

  alias Bloomy.{BitArray, Counting, Learned, Params, Scalable, Standard}

  @magic_bytes "BLMY"
  @version 1

  @type_standard 0
  @type_counting 1
  @type_scalable 2
  @type_learned 3

  @doc """
  Serialize a bloom filter to binary format.

  ## Parameters

    * `filter` - A bloom filter struct (`Standard`, `Counting`, `Scalable`, or `Learned`)
    * `opts` - Keyword list of options:
      * `:compress` - Enable zlib compression (default: `false`)

  ## Returns

  Binary data representing the serialized filter.

  ## Examples

      iex> filter = Bloomy.Standard.new(1000)
      iex> binary = Bloomy.Serialization.to_binary(filter)
      iex> is_binary(binary)
      true
  """
  def to_binary(filter, opts \\ [])

  def to_binary(%Standard{} = filter, opts) do
    compress = Keyword.get(opts, :compress, false)

    metadata = %{
      capacity: filter.params.capacity,
      false_positive_rate: filter.params.false_positive_rate,
      size: filter.params.size,
      hash_functions: filter.params.hash_functions,
      items_count: filter.items_count
    }

    tensor_data = Nx.to_binary(filter.bit_array.bits)

    build_binary(@type_standard, metadata, tensor_data, compress)
  end

  def to_binary(%Counting{} = filter, opts) do
    compress = Keyword.get(opts, :compress, false)

    metadata = %{
      capacity: filter.params.capacity,
      false_positive_rate: filter.params.false_positive_rate,
      size: filter.params.size,
      hash_functions: filter.params.hash_functions,
      items_count: filter.items_count,
      counter_width: filter.counter_width
    }

    tensor_data = Nx.to_binary(filter.counters)

    build_binary(@type_counting, metadata, tensor_data, compress)
  end

  def to_binary(%Scalable{} = filter, opts) do
    compress = Keyword.get(opts, :compress, false)

    {slices_meta, slice_binaries} =
      filter.slices
      |> Enum.map(fn slice ->
        meta = %{
          capacity: slice.params.capacity,
          false_positive_rate: slice.params.false_positive_rate,
          size: slice.params.size,
          hash_functions: slice.params.hash_functions,
          items_count: slice.items_count
        }

        {meta, Nx.to_binary(slice.bit_array.bits)}
      end)
      |> Enum.unzip()

    metadata = %{
      initial_capacity: filter.initial_capacity,
      target_false_positive_rate: filter.target_false_positive_rate,
      growth_factor: filter.growth_factor,
      error_tightening_ratio: filter.error_tightening_ratio,
      items_count: filter.items_count,
      slices: slices_meta
    }

    tensor_data = IO.iodata_to_binary(slice_binaries)

    build_binary(@type_scalable, metadata, tensor_data, compress)
  end

  def to_binary(%Learned{} = filter, opts) do
    compress = Keyword.get(opts, :compress, false)

    weights_bin = Nx.to_binary(Nx.as_type(filter.model.weights, :f32))
    bias_bin = Nx.to_binary(Nx.as_type(filter.model.bias, :f32))
    backup_bin = Nx.to_binary(filter.backup_filter.bit_array.bits)

    metadata = %{
      trained: filter.trained,
      confidence_threshold: filter.confidence_threshold,
      items_count: filter.items_count,
      feature_size: filter.model.feature_size,
      weights_bytes: byte_size(weights_bin),
      bias_bytes: byte_size(bias_bin),
      backup_filter: %{
        capacity: filter.backup_filter.params.capacity,
        false_positive_rate: filter.backup_filter.params.false_positive_rate,
        size: filter.backup_filter.params.size,
        hash_functions: filter.backup_filter.params.hash_functions,
        items_count: filter.backup_filter.items_count
      }
    }

    tensor_data = IO.iodata_to_binary([weights_bin, bias_bin, backup_bin])

    build_binary(@type_learned, metadata, tensor_data, compress)
  end

  @doc """
  Deserialize a bloom filter from binary format.

  Uses `:erlang.binary_to_term/2` with `[:safe]` and validates payload lengths
  and decompression errors, returning `{:error, reason}` on invalid input.

  ## Parameters

    * `binary` - Binary data from `to_binary/2`
    * `opts` - Keyword list of options:
      * `:backend` - Nx backend to use (default: `Nx.default_backend()`)

  ## Returns

  `{:ok, filter}` on success, or `{:error, reason}` on failure.

  ## Examples

      iex> filter = Bloomy.Standard.new(1000)
      iex> binary = Bloomy.Serialization.to_binary(filter)
      iex> {:ok, loaded} = Bloomy.Serialization.from_binary(binary)
      iex> loaded.params.capacity
      1000
  """
  def from_binary(binary, opts \\ []) when is_binary(binary) do
    backend = Keyword.get(opts, :backend, Nx.default_backend())

    with {:ok, type, metadata, tensor_data} <- parse_binary(binary) do
      reconstruct_filter(type, metadata, tensor_data, backend)
    end
  end

  @doc """
  Save a bloom filter to a file.

  ## Parameters

    * `filter` - A bloom filter struct
    * `path` - File path to save to
    * `opts` - Options passed to `to_binary/2`

  ## Returns

  `:ok` on success, or `{:error, reason}` on failure.
  """
  def save(filter, path, opts \\ []) do
    binary = to_binary(filter, opts)
    File.write(path, binary)
  end

  @doc """
  Load a bloom filter from a file.

  ## Parameters

    * `path` - File path to load from
    * `opts` - Options passed to `from_binary/2`

  ## Returns

  `{:ok, filter}` on success, or `{:error, reason}` on failure.
  """
  def load(path, opts \\ []) do
    case File.read(path) do
      {:ok, binary} ->
        from_binary(binary, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Private helper functions

  defp build_binary(type, metadata, tensor_data, compress) do
    metadata_binary = :erlang.term_to_binary(metadata)
    metadata_size = byte_size(metadata_binary)

    {tensor_data, compressed_flag} =
      if compress and byte_size(tensor_data) > 0 do
        {:zlib.compress(tensor_data), 1}
      else
        {tensor_data, 0}
      end

    tensor_size = byte_size(tensor_data)

    <<
      @magic_bytes,
      @version::32,
      type::8,
      compressed_flag::8,
      metadata_size::32,
      tensor_size::32,
      metadata_binary::binary,
      tensor_data::binary
    >>
  end

  defp parse_binary(binary) do
    case binary do
      <<
        @magic_bytes,
        version::32,
        type::8,
        compressed_flag::8,
        metadata_size::32,
        tensor_size::32,
        rest::binary
      >> ->
        with :ok <- validate_version(version),
             :ok <- validate_compressed_flag(compressed_flag),
             {:ok, metadata_binary, raw_tensor_data} <-
               split_payload(rest, metadata_size, tensor_size),
             {:ok, metadata} <- safe_decode_metadata(metadata_binary),
             {:ok, tensor_data} <- maybe_decompress(raw_tensor_data, compressed_flag) do
          {:ok, type, metadata, tensor_data}
        end

      _ ->
        {:error, "Invalid binary format"}
    end
  end

  defp validate_version(@version), do: :ok

  defp validate_version(version) do
    {:error, "Unsupported version: #{version}, expected: #{@version}"}
  end

  defp validate_compressed_flag(flag) when flag in [0, 1], do: :ok
  defp validate_compressed_flag(flag), do: {:error, "Invalid compression flag: #{flag}"}

  defp split_payload(rest, metadata_size, tensor_size) do
    case rest do
      <<metadata_binary::binary-size(^metadata_size), tensor_data::binary-size(^tensor_size)>> ->
        {:ok, metadata_binary, tensor_data}

      _ ->
        {:error, "Corrupted binary: payload size mismatch"}
    end
  end

  defp safe_decode_metadata(metadata_binary) do
    metadata = :erlang.binary_to_term(metadata_binary, [:safe])

    if is_map(metadata) do
      {:ok, metadata}
    else
      {:error, "Corrupted binary: metadata must be a map"}
    end
  rescue
    ArgumentError ->
      {:error, "Corrupted or unsafe metadata binary"}
  end

  defp maybe_decompress(tensor_data, 0), do: {:ok, tensor_data}

  defp maybe_decompress(tensor_data, 1) do
    {:ok, :zlib.uncompress(tensor_data)}
  rescue
    ErlangError ->
      {:error, "Corrupted binary: failed to decompress tensor data"}
  end

  defp reconstruct_filter(@type_standard, metadata, tensor_data, backend) do
    with {:ok, params} <- build_params(metadata),
         :ok <- validate_byte_size(tensor_data, params.size) do
      bits =
        Nx.from_binary(tensor_data, :u8)
        |> Nx.reshape({params.size})
        |> Nx.backend_transfer(backend)

      bit_array = %BitArray{
        bits: bits,
        size: params.size,
        backend: backend
      }

      {:ok,
       %Standard{
         bit_array: bit_array,
         params: params,
         items_count: metadata.items_count,
         backend: backend
       }}
    end
  end

  defp reconstruct_filter(@type_counting, metadata, tensor_data, backend) do
    with {:ok, params} <- build_params(metadata),
         {:ok, counter_type, byte_width} <- counter_spec(metadata[:counter_width]),
         :ok <- validate_byte_size(tensor_data, params.size * byte_width) do
      counters =
        Nx.from_binary(tensor_data, counter_type)
        |> Nx.reshape({params.size})
        |> Nx.backend_transfer(backend)

      {:ok,
       %Counting{
         counters: counters,
         params: params,
         items_count: metadata.items_count,
         counter_width: metadata.counter_width,
         backend: backend
       }}
    end
  end

  defp reconstruct_filter(@type_scalable, metadata, tensor_data, backend) do
    with {:ok, slices_meta} <- fetch_list(metadata, :slices),
         {:ok, slices} <- reconstruct_slices(slices_meta, tensor_data, backend) do
      {:ok,
       %Scalable{
         slices: slices,
         initial_capacity: metadata.initial_capacity,
         target_false_positive_rate: metadata.target_false_positive_rate,
         growth_factor: metadata.growth_factor,
         error_tightening_ratio: metadata.error_tightening_ratio,
         items_count: metadata.items_count,
         backend: backend
       }}
    end
  end

  defp reconstruct_filter(@type_learned, metadata, tensor_data, backend) do
    with {:ok, backup_meta} <- fetch_map(metadata, :backup_filter),
         {:ok, backup_params} <- build_params(backup_meta),
         feature_size when is_integer(feature_size) and feature_size > 0 <-
           metadata[:feature_size] || {:error, "Missing feature_size"},
         weights_bytes <- feature_size * 4,
         bias_bytes <- 4,
         backup_bytes <- backup_params.size,
         :ok <- validate_byte_size(tensor_data, weights_bytes + bias_bytes + backup_bytes) do
      <<weights_bin::binary-size(^weights_bytes), bias_bin::binary-size(^bias_bytes),
        backup_bin::binary-size(^backup_bytes)>> = tensor_data

      weights =
        Nx.from_binary(weights_bin, :f32)
        |> Nx.reshape({feature_size, 1})
        |> Nx.backend_transfer(backend)

      bias =
        Nx.from_binary(bias_bin, :f32)
        |> Nx.reshape({1})
        |> Nx.backend_transfer(backend)

      bits =
        Nx.from_binary(backup_bin, :u8)
        |> Nx.reshape({backup_params.size})
        |> Nx.backend_transfer(backend)

      backup_filter = %Standard{
        bit_array: %BitArray{bits: bits, size: backup_params.size, backend: backend},
        params: backup_params,
        items_count: backup_meta.items_count,
        backend: backend
      }

      {:ok,
       %Learned{
         model: %{weights: weights, bias: bias, feature_size: feature_size},
         backup_filter: backup_filter,
         trained: metadata.trained,
         confidence_threshold: metadata.confidence_threshold,
         items_count: metadata.items_count,
         backend: backend
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, "Invalid learned filter metadata"}
    end
  end

  defp reconstruct_filter(type, _metadata, _tensor_data, _backend) do
    {:error, "Unknown filter type: #{type}"}
  end

  defp reconstruct_slices(slices_meta, tensor_data, backend) do
    # Support both new format (concatenated tensor_data) and legacy v1 format (inline :tensor_data)
    inline? = Enum.any?(slices_meta, &Map.has_key?(&1, :tensor_data))

    if inline? do
      reconstruct_inline_slices(slices_meta, backend)
    else
      reconstruct_packed_slices(slices_meta, tensor_data, backend, [])
    end
  end

  defp reconstruct_inline_slices(slices_meta, backend) do
    Enum.reduce_while(slices_meta, {:ok, []}, fn slice_data, {:ok, acc} ->
      case build_slice(slice_data, slice_data.tensor_data, backend) do
        {:ok, slice} -> {:cont, {:ok, [slice | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, slices} -> {:ok, Enum.reverse(slices)}
      error -> error
    end
  end

  defp reconstruct_packed_slices([], <<>>, _backend, acc), do: {:ok, Enum.reverse(acc)}

  defp reconstruct_packed_slices([], _leftover, _backend, _acc) do
    {:error, "Corrupted binary: trailing tensor bytes in scalable filter"}
  end

  defp reconstruct_packed_slices([slice_data | rest_meta], tensor_data, backend, acc) do
    size = slice_data[:size]

    case tensor_data do
      <<slice_bin::binary-size(^size), remaining::binary>> when is_integer(size) and size > 0 ->
        case build_slice(slice_data, slice_bin, backend) do
          {:ok, slice} ->
            reconstruct_packed_slices(rest_meta, remaining, backend, [slice | acc])

          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        {:error, "Corrupted binary: insufficient tensor bytes for scalable slice"}
    end
  end

  defp build_slice(slice_data, slice_bin, backend) do
    with {:ok, params} <- build_params(slice_data),
         :ok <- validate_byte_size(slice_bin, params.size) do
      bits =
        Nx.from_binary(slice_bin, :u8)
        |> Nx.reshape({params.size})
        |> Nx.backend_transfer(backend)

      {:ok,
       %Standard{
         bit_array: %BitArray{bits: bits, size: params.size, backend: backend},
         params: params,
         items_count: slice_data.items_count,
         backend: backend
       }}
    end
  end

  defp build_params(metadata) do
    with size when is_integer(size) and size > 0 <- metadata[:size],
         k when is_integer(k) and k > 0 <- metadata[:hash_functions],
         cap when is_integer(cap) and cap > 0 <- metadata[:capacity],
         fpr when is_float(fpr) and fpr > 0 and fpr < 1 <- metadata[:false_positive_rate],
         items when is_integer(items) and items >= 0 <- metadata[:items_count] do
      actual_fpr = Params.calculate_false_positive_rate(size, k, cap)

      {:ok,
       %Params{
         size: size,
         hash_functions: k,
         capacity: cap,
         false_positive_rate: fpr,
         actual_false_positive_rate: actual_fpr
       }}
    else
      _ -> {:error, "Corrupted binary: invalid or missing filter parameters"}
    end
  end

  defp counter_spec(8), do: {:ok, :u8, 1}
  defp counter_spec(16), do: {:ok, :u16, 2}
  defp counter_spec(32), do: {:ok, :u32, 4}
  defp counter_spec(other), do: {:error, "Invalid counter_width: #{inspect(other)}"}

  defp validate_byte_size(binary, expected) when byte_size(binary) == expected, do: :ok

  defp validate_byte_size(binary, expected) do
    {:error, "Corrupted binary: expected #{expected} tensor bytes, got #{byte_size(binary)}"}
  end

  defp fetch_list(map, key) do
    case Map.get(map, key) do
      list when is_list(list) and list != [] -> {:ok, list}
      _ -> {:error, "Corrupted binary: missing or empty #{key}"}
    end
  end

  defp fetch_map(map, key) do
    case Map.get(map, key) do
      sub when is_map(sub) -> {:ok, sub}
      _ -> {:error, "Corrupted binary: missing #{key}"}
    end
  end
end
