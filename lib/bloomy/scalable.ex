defmodule Bloomy.Scalable do
  @moduledoc """
  Scalable bloom filter that dynamically grows to maintain target false positive rate.

  Based on Almeida et al. (2007), "Scalable Bloom Filters": a scalable bloom filter
  automatically adds new slices as capacity is reached. Each new slice has a larger
  capacity (`growth_factor`) and a geometrically tightened false positive rate
  (`error_tightening_ratio`), with slice 0 initialized to `P * (1 - r)` so the
  asymptotic combined false positive rate stays bounded by the target rate `P`.

  ## Growth Strategy

  - **Initial capacity**: Configurable starting capacity
  - **Growth factor**: Each new slice is 2x the previous capacity (configurable, `> 1`)
  - **Error tightening**: Slice `i` uses error rate `P * (1 - r) * r^i` (default `r = 0.8`)
  - **Combined error rate**: Bounded by target `P` as slices grow

  ## Examples

      iex> filter = Bloomy.Scalable.new(1000, false_positive_rate: 0.01)
      iex> filter = Bloomy.Scalable.add_all(filter, Enum.map(1..2500, &"item_\#{&1}"))
      iex> info = Bloomy.Scalable.info(filter)
      iex> info.slices_count > 1
      true
  """

  @behaviour Bloomy.Behaviour

  alias Bloomy.{Params, Standard}

  @type t :: %__MODULE__{
          slices: [Standard.t()],
          initial_capacity: pos_integer(),
          target_false_positive_rate: float(),
          growth_factor: number(),
          error_tightening_ratio: float(),
          items_count: non_neg_integer(),
          backend: atom() | {atom(), keyword()}
        }

  defstruct [
    :slices,
    :initial_capacity,
    :target_false_positive_rate,
    :growth_factor,
    :error_tightening_ratio,
    :items_count,
    :backend
  ]

  @default_growth_factor 2
  @default_error_tightening 0.8
  @min_slice_error_rate 1.0e-9

  @doc """
  Create a new scalable bloom filter.

  ## Parameters

    * `initial_capacity` - Starting capacity for the first slice
    * `opts` - Keyword list of options:
      * `:false_positive_rate` - Target overall false positive rate (default: 0.01)
      * `:growth_factor` - Capacity multiplier for new slices, must be > 1 (default: 2)
      * `:error_tightening_ratio` - Error rate multiplier in (0, 1) (default: 0.8)
      * `:backend` - Nx backend to use (default: `Nx.default_backend()`)

  ## Returns

  A new `Bloomy.Scalable` struct.

  ## Examples

      iex> filter = Bloomy.Scalable.new(1000)
      iex> filter.initial_capacity
      1000

      iex> filter = Bloomy.Scalable.new(1000, growth_factor: 3, error_tightening_ratio: 0.5)
      iex> filter.growth_factor
      3
  """
  @impl true
  def new(initial_capacity, opts \\ [])
      when is_integer(initial_capacity) and initial_capacity > 0 do
    false_positive_rate = Keyword.get(opts, :false_positive_rate, 0.01)
    growth_factor = Keyword.get(opts, :growth_factor, @default_growth_factor)
    error_tightening_ratio = Keyword.get(opts, :error_tightening_ratio, @default_error_tightening)
    backend = Keyword.get(opts, :backend, Nx.default_backend())

    validate_options!(false_positive_rate, growth_factor, error_tightening_ratio)

    # Almeida et al.: P_0 = P * (1 - r) so sum_{i=0..inf} P_0 * r^i = P
    initial_slice_rate =
      max(false_positive_rate * (1.0 - error_tightening_ratio), @min_slice_error_rate)

    initial_slice =
      Standard.new(initial_capacity,
        false_positive_rate: initial_slice_rate,
        backend: backend
      )

    %__MODULE__{
      slices: [initial_slice],
      initial_capacity: initial_capacity,
      target_false_positive_rate: false_positive_rate,
      growth_factor: growth_factor,
      error_tightening_ratio: error_tightening_ratio,
      items_count: 0,
      backend: backend
    }
  end

  @doc """
  Add an item to the scalable bloom filter.

  Automatically creates a new slice if the current slice is at capacity.

  ## Parameters

    * `filter` - The scalable bloom filter struct
    * `item` - Item to add

  ## Returns

  Updated scalable bloom filter struct.

  ## Examples

      iex> filter = Bloomy.Scalable.new(10)
      iex> filter = Enum.reduce(1..50, filter, fn i, f -> Bloomy.Scalable.add(f, i) end)
      iex> info = Bloomy.Scalable.info(filter)
      iex> info.slices_count > 1
      true
  """
  @impl true
  def add(%__MODULE__{} = filter, item) do
    [current_slice | rest] = filter.slices

    if Standard.at_capacity?(current_slice) do
      new_slice = create_next_slice(filter)
      new_slice = Standard.add(new_slice, item)

      %{filter | slices: [new_slice, current_slice | rest], items_count: filter.items_count + 1}
    else
      updated_slice = Standard.add(current_slice, item)
      %{filter | slices: [updated_slice | rest], items_count: filter.items_count + 1}
    end
  end

  @doc """
  Add multiple items to the scalable bloom filter in vectorized per-slice batches.

  Splits items into chunks matching each slice's remaining capacity so each slice
  is updated with a single vectorized `Standard.add_all/2` call.

  ## Parameters

    * `filter` - The scalable bloom filter struct
    * `items` - List of items to add

  ## Returns

  Updated scalable bloom filter struct.

  ## Examples

      iex> filter = Bloomy.Scalable.new(1000)
      iex> filter = Bloomy.Scalable.add_all(filter, ["a", "b", "c"])
      iex> filter.items_count
      3
  """
  def add_all(%__MODULE__{} = filter, []), do: filter

  def add_all(%__MODULE__{} = filter, items) when is_list(items) do
    add_all_chunks(filter, items)
  end

  defp add_all_chunks(filter, []), do: filter

  defp add_all_chunks(%__MODULE__{slices: [current_slice | rest]} = filter, items) do
    remaining = max(0, current_slice.params.capacity - current_slice.items_count)

    if remaining == 0 do
      new_slice = create_next_slice(filter)
      add_all_chunks(%{filter | slices: [new_slice, current_slice | rest]}, items)
    else
      {chunk, tail} = Enum.split(items, remaining)
      updated_slice = Standard.add_all(current_slice, chunk)

      updated_filter = %{
        filter
        | slices: [updated_slice | rest],
          items_count: filter.items_count + length(chunk)
      }

      add_all_chunks(updated_filter, tail)
    end
  end

  @doc """
  Check if an item might be in the scalable bloom filter.

  Checks all slices - returns `true` if any slice contains the item.

  ## Parameters

    * `filter` - The scalable bloom filter struct
    * `item` - Item to check

  ## Returns

  Boolean - `true` if item might be present, `false` if definitely not present.

  ## Examples

      iex> filter = Bloomy.Scalable.new(1000)
      iex> filter = Bloomy.Scalable.add(filter, "hello")
      iex> Bloomy.Scalable.member?(filter, "hello")
      true
      iex> Bloomy.Scalable.member?(filter, "world")
      false
  """
  @impl true
  def member?(%__MODULE__{} = filter, item) do
    Enum.any?(filter.slices, fn slice ->
      Standard.member?(slice, item)
    end)
  end

  @doc """
  Test multiple items for membership across all slices in vectorized batches.

  ## Parameters

    * `filter` - The scalable bloom filter struct
    * `items` - List of items to test

  ## Returns

  Map with items as keys and boolean membership results as values.
  """
  def batch_member?(%__MODULE__{}, []), do: %{}

  def batch_member?(%__MODULE__{slices: slices}, items) when is_list(items) do
    initial = Map.new(items, &{&1, false})

    Enum.reduce(slices, initial, fn slice, acc ->
      pending = for {item, false} <- acc, do: item

      if pending == [] do
        acc
      else
        slice_results = Standard.batch_member?(slice, pending)
        Map.merge(acc, slice_results, fn _k, v1, v2 -> v1 or v2 end)
      end
    end)
  end

  @doc """
  Get information and statistics about the scalable bloom filter.

  ## Parameters

    * `filter` - The scalable bloom filter struct

  ## Returns

  Map containing filter statistics including per-slice information.

  ## Examples

      iex> filter = Bloomy.Scalable.new(1000)
      iex> info = Bloomy.Scalable.info(filter)
      iex> info.type
      :scalable
      iex> info.slices_count
      1
  """
  @impl true
  def info(%__MODULE__{} = filter) do
    slices_info = Enum.map(filter.slices, &Standard.info/1)

    total_size = Enum.sum(Enum.map(slices_info, & &1.size))
    total_capacity = Enum.sum(Enum.map(slices_info, & &1.capacity))
    avg_fill_ratio = Enum.sum(Enum.map(slices_info, & &1.fill_ratio)) / length(slices_info)

    combined_fp_rate = calculate_combined_error_rate(filter)

    %{
      type: :scalable,
      slices_count: length(filter.slices),
      items_count: filter.items_count,
      total_size: total_size,
      total_capacity: total_capacity,
      average_fill_ratio: Float.round(avg_fill_ratio, 4),
      target_false_positive_rate: filter.target_false_positive_rate,
      combined_false_positive_rate: Float.round(combined_fp_rate, 6),
      initial_capacity: filter.initial_capacity,
      growth_factor: filter.growth_factor,
      error_tightening_ratio: filter.error_tightening_ratio,
      backend: filter.backend,
      slices: slices_info,
      total_memory_bytes: total_size,
      theoretical_bit_packed_memory_bytes: Float.round(total_size / 8, 2)
    }
  end

  @doc """
  Clear the scalable bloom filter.

  Resets to initial state with a single empty slice.

  ## Parameters

    * `filter` - The scalable bloom filter struct

  ## Returns

  Cleared scalable bloom filter struct.

  ## Examples

      iex> filter = Bloomy.Scalable.new(100)
      iex> filter = Bloomy.Scalable.add_all(filter, Enum.to_list(1..200))
      iex> filter.items_count > 0
      true
      iex> filter = Bloomy.Scalable.clear(filter)
      iex> filter.items_count
      0
      iex> info = Bloomy.Scalable.info(filter)
      iex> info.slices_count
      1
  """
  @impl true
  def clear(%__MODULE__{} = filter) do
    initial_slice_rate =
      max(
        filter.target_false_positive_rate * (1.0 - filter.error_tightening_ratio),
        @min_slice_error_rate
      )

    initial_slice =
      Standard.new(
        filter.initial_capacity,
        false_positive_rate: initial_slice_rate,
        backend: filter.backend
      )

    %{filter | slices: [initial_slice], items_count: 0}
  end

  @doc """
  Get the current slice (most recent bloom filter).

  ## Parameters

    * `filter` - The scalable bloom filter struct

  ## Returns

  The current active slice.
  """
  def current_slice(%__MODULE__{slices: [current | _]}), do: current

  @doc """
  Get all slices in the scalable bloom filter.

  ## Parameters

    * `filter` - The scalable bloom filter struct

  ## Returns

  List of all bloom filter slices (most recent first).
  """
  def all_slices(%__MODULE__{slices: slices}), do: slices

  @doc """
  Force creation of a new slice even if current is not at capacity.

  Useful for manual capacity management or testing.

  ## Parameters

    * `filter` - The scalable bloom filter struct

  ## Returns

  Updated scalable bloom filter struct with a new slice.
  """
  def add_slice(%__MODULE__{} = filter) do
    new_slice = create_next_slice(filter)
    %{filter | slices: [new_slice | filter.slices]}
  end

  # Private helper functions

  defp validate_options!(false_positive_rate, growth_factor, error_tightening_ratio) do
    unless is_float(false_positive_rate) and false_positive_rate > 0.0 and
             false_positive_rate < 1.0 do
      raise ArgumentError,
            "false_positive_rate must be a float between 0 and 1, got: #{inspect(false_positive_rate)}"
    end

    unless is_number(growth_factor) and growth_factor > 1 do
      raise ArgumentError,
            "growth_factor must be a number greater than 1, got: #{inspect(growth_factor)}"
    end

    unless is_float(error_tightening_ratio) and error_tightening_ratio > 0.0 and
             error_tightening_ratio < 1.0 do
      raise ArgumentError,
            "error_tightening_ratio must be a float between 0 and 1, got: #{inspect(error_tightening_ratio)}"
    end
  end

  defp create_next_slice(%__MODULE__{} = filter) do
    slice_index = length(filter.slices)

    # Capacity grows geometrically: initial_capacity * growth_factor^slice_index
    new_capacity = round(filter.initial_capacity * :math.pow(filter.growth_factor, slice_index))

    # Almeida et al. tightening: P_i = P * (1 - r) * r^i
    p0 = filter.target_false_positive_rate * (1.0 - filter.error_tightening_ratio)

    new_error_rate =
      max(p0 * :math.pow(filter.error_tightening_ratio, slice_index), @min_slice_error_rate)

    Standard.new(new_capacity, false_positive_rate: new_error_rate, backend: filter.backend)
  end

  defp calculate_combined_error_rate(%__MODULE__{slices: slices}) do
    # Exact combined false positive probability across independent slices:
    # P_combined = 1 - prod_i (1 - P_i_actual)
    not_fp_prob =
      Enum.reduce(slices, 1.0, fn slice, acc ->
        slice_fp =
          Params.calculate_false_positive_rate(
            slice.params.size,
            slice.params.hash_functions,
            slice.items_count
          )

        acc * (1.0 - slice_fp)
      end)

    1.0 - not_fp_prob
  end
end

# Implement the Bloomy.Protocol for Scalable bloom filter
defimpl Bloomy.Protocol, for: Bloomy.Scalable do
  def add(filter, item), do: Bloomy.Scalable.add(filter, item)
  def member?(filter, item), do: Bloomy.Scalable.member?(filter, item)
  def info(filter), do: Bloomy.Scalable.info(filter)
  def clear(filter), do: Bloomy.Scalable.clear(filter)
end
