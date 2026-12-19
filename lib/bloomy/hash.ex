defmodule Bloomy.Hash do
  @moduledoc """
  Hash function utilities for bloom filters using Nx tensors.

  This module provides efficient hash functions using the double hashing technique:
  `h_i(x) = (h1(x) + i * h2(x)) mod m`

  This allows generating k hash values from only 2 base hash computations,
  which is both efficient and provides good distribution properties.

  ## Examples

      iex> item = "hello"
      iex> hashes = Bloomy.Hash.hash(item, 5, 1000)
      iex> Nx.shape(hashes)
      {5}
  """

  import Nx.Defn

  @int64_min -9_223_372_036_854_775_808
  @int64_max 9_223_372_036_854_775_807

  @doc """
  Generate k hash values for an item using double hashing.

  ## Parameters

    * `item` - The item to hash (will be converted to binary)
    * `k` - Number of hash values to generate
    * `m` - Size of the bit array (hash values will be in range 0..m-1)

  ## Returns

  An Nx tensor of shape `{k}` containing hash indices in range `0..m-1`.

  ## Examples

      iex> hashes = Bloomy.Hash.hash("test", 3, 100)
      iex> Nx.shape(hashes)
      {3}
      iex> Nx.to_list(hashes) |> Enum.all?(&(&1 >= 0 and &1 < 100))
      true
  """
  def hash(item, k, m) when is_integer(k) and k > 0 and is_integer(m) and m > 0 do
    binary = to_binary(item)

    # Generate two base hashes using different algorithms
    h1 = murmur3_hash(binary) |> Nx.tensor(type: :s64)
    h2 = fnv1a_hash(binary) |> Nx.tensor(type: :s64)

    # Create indices tensor [0, 1, 2, ..., k-1]
    indices = Nx.iota({k}, type: :s64)

    # Use double hashing to generate k hash values
    # h_i(x) = (h1(x) + i * h2(x)) mod m
    double_hash(h1, h2, indices, Nx.tensor(m, type: :s64))
  end

  @doc """
  Generate k hash values for a batch of items in a single vectorized Nx operation.

  ## Parameters

    * `items` - Non-empty list of items to hash
    * `k` - Number of hash values per item
    * `m` - Size of the bit array (hash values will be in range 0..m-1)

  ## Returns

  An Nx tensor of shape `{length(items), k}` containing hash indices in range `0..m-1`.

  ## Examples

      iex> hashes = Bloomy.Hash.hash_batch(["a", "b", "c"], 4, 100)
      iex> Nx.shape(hashes)
      {3, 4}
  """
  def hash_batch([], _k, _m) do
    Nx.tensor([], type: :s64) |> Nx.reshape({0, 0})
  end

  def hash_batch(items, k, m)
      when is_list(items) and is_integer(k) and k > 0 and is_integer(m) and m > 0 do
    {h1_list, h2_list} =
      Enum.map(items, fn item ->
        binary = to_binary(item)
        {murmur3_hash(binary), fnv1a_hash(binary)}
      end)
      |> Enum.unzip()

    h1 = Nx.tensor(h1_list, type: :s64) |> Nx.new_axis(-1)
    h2 = Nx.tensor(h2_list, type: :s64) |> Nx.new_axis(-1)
    indices = Nx.iota({1, k}, type: :s64)

    double_hash(h1, h2, indices, Nx.tensor(m, type: :s64))
  end

  @doc """
  Generate k hash indices using double hashing technique.

  Given two base hash values (scalars or column tensors `{n, 1}`), generates k hash
  indices using: `h_i = (h1 + i * h2) mod m` for i in `0..(k-1)`.

  ## Parameters

    * `h1` - First base hash value (tensor)
    * `h2` - Second base hash value (tensor)
    * `indices` - Tensor of indices `[0, 1, 2, ..., k-1]`
    * `m` - Size of the bit array (modulo value)

  ## Returns

  An Nx tensor containing hash indices in range `0..m-1`.
  """
  defn double_hash(h1, h2, indices, m) do
    # Ensure h2 mod m is non-zero so all k hashes do not collapse to the same slot
    h2_mod = Nx.remainder(h2, m)
    h2_safe = Nx.select(h2_mod == 0, 1, h2_mod)

    # Compute hashes and ensure they're in 0..m-1
    hashes =
      h1
      |> Nx.remainder(m)
      |> Nx.add(Nx.multiply(indices, h2_safe))
      |> Nx.remainder(m)

    # Handle negative remainders by adding m
    Nx.select(Nx.less(hashes, 0), Nx.add(hashes, m), hashes)
  end

  @doc """
  MurmurHash3 implementation for 32-bit hash values.

  This is a fast, non-cryptographic hash function with good distribution properties.

  ## Parameters

    * `binary` - Binary data to hash

  ## Returns

  A 32-bit unsigned integer hash value.
  """
  def murmur3_hash(binary) when is_binary(binary) do
    seed = 0x9747B28C
    murmur3_32(binary, seed)
  end

  defp murmur3_32(binary, seed) do
    len = byte_size(binary)

    # Process 4-byte chunks
    {h1, rest} = process_chunks(binary, seed)

    # Process remaining bytes
    h1 = process_tail(rest, h1)

    # Finalization mix
    h1 = Bitwise.bxor(h1, len)
    fmix32(h1)
  end

  defp process_chunks(<<k1::little-unsigned-32, rest::binary>>, h1) do
    c1 = 0xCC9E2D51
    c2 = 0x1B873593

    k1 = Bitwise.band(k1 * c1, 0xFFFFFFFF)
    k1 = rotl32(k1, 15)
    k1 = Bitwise.band(k1 * c2, 0xFFFFFFFF)

    h1 = Bitwise.bxor(h1, k1)
    h1 = rotl32(h1, 13)
    h1 = Bitwise.band(h1 * 5 + 0xE6546B64, 0xFFFFFFFF)

    process_chunks(rest, h1)
  end

  defp process_chunks(rest, h1), do: {h1, rest}

  defp process_tail(<<>>, h1), do: h1

  defp process_tail(rest, h1) do
    c1 = 0xCC9E2D51
    c2 = 0x1B873593

    k1 = tail_to_int(rest)
    k1 = Bitwise.band(k1 * c1, 0xFFFFFFFF)
    k1 = rotl32(k1, 15)
    k1 = Bitwise.band(k1 * c2, 0xFFFFFFFF)

    Bitwise.bxor(h1, k1)
  end

  defp rotl32(x, r) do
    Bitwise.bor(
      Bitwise.band(Bitwise.bsl(x, r), 0xFFFFFFFF),
      Bitwise.bsr(x, 32 - r)
    )
  end

  defp tail_to_int(<<b1, b2, b3>>),
    do: Bitwise.bor(Bitwise.bor(b1, Bitwise.bsl(b2, 8)), Bitwise.bsl(b3, 16))

  defp tail_to_int(<<b1, b2>>), do: Bitwise.bor(b1, Bitwise.bsl(b2, 8))
  defp tail_to_int(<<b1>>), do: b1

  defp fmix32(h) do
    h = Bitwise.bxor(h, Bitwise.bsr(h, 16))
    h = Bitwise.band(h * 0x85EBCA6B, 0xFFFFFFFF)
    h = Bitwise.bxor(h, Bitwise.bsr(h, 13))
    h = Bitwise.band(h * 0xC2B2AE35, 0xFFFFFFFF)
    Bitwise.bxor(h, Bitwise.bsr(h, 16))
  end

  @doc """
  FNV-1a hash function for 32-bit hash values.

  A simple, fast hash function with good distribution for hash tables.

  ## Parameters

    * `binary` - Binary data to hash

  ## Returns

  A 32-bit unsigned integer hash value.
  """
  def fnv1a_hash(binary) when is_binary(binary) do
    offset_basis = 0x811C9DC5
    prime = 0x01000193

    fnv1a_32(binary, offset_basis, prime)
  end

  defp fnv1a_32(<<>>, hash, _prime), do: hash

  defp fnv1a_32(<<byte, rest::binary>>, hash, prime) do
    hash = Bitwise.bxor(hash, byte)
    hash = Bitwise.band(hash * prime, 0xFFFFFFFF)
    fnv1a_32(rest, hash, prime)
  end

  @doc """
  Convert any Elixir term to a type-tagged binary for collision-free hashing.

  Each Elixir type is prefixed with a distinct type tag byte so that values of
  different types (such as `:apple` and `"apple"`, or `0` and `<<0::64>>`) never
  hash to the same binary representation. Arbitrary-precision integers are
  preserved without truncation.

  ## Examples

      iex> Bloomy.Hash.to_binary("hello") != Bloomy.Hash.to_binary(:hello)
      true

      iex> is_binary(Bloomy.Hash.to_binary(123))
      true
  """
  def to_binary(term) when is_binary(term), do: <<0, term::binary>>
  def to_binary(term) when is_atom(term), do: <<1, Atom.to_string(term)::binary>>

  def to_binary(term) when is_integer(term) and term >= @int64_min and term <= @int64_max do
    <<2, term::signed-little-64>>
  end

  def to_binary(term) when is_integer(term) do
    <<5, :erlang.term_to_binary(term)::binary>>
  end

  def to_binary(term) when is_float(term) do
    # Normalize -0.0 to +0.0
    normalized = term + 0.0
    <<3, normalized::float-64>>
  end

  def to_binary(term), do: <<4, :erlang.term_to_binary(term)::binary>>

  @doc """
  Calculate optimal number of hash functions given bit array size and expected item count.

  Delegates to `Bloomy.Params.optimal_hash_functions/2`.

  ## Examples

      iex> Bloomy.Hash.optimal_k(1000, 100)
      7
  """
  def optimal_k(m, n) when m > 0 and n > 0 do
    Bloomy.Params.optimal_hash_functions(m, n)
  end
end
