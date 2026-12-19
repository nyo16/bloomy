defmodule Bloomy.Learned do
  @moduledoc """
  Learned Bloom Filter combining a logistic classifier with a backup Bloom filter.

  Based on Kraska et al. (2018), "The Case for Learned Index Structures":

  1. **Model**: A single-layer logistic classifier (trained via gradient descent in Nx)
     on hashed character n-gram features predicts whether an item belongs to the set.
  2. **Backup Filter**: A standard Bloom filter stores any added items that the model
     scores below `confidence_threshold`, guaranteeing **zero false negatives**.
  3. **Query Process (`member?/2`)**:
     - If the model is untrained, delegates directly to the backup filter.
     - If trained and `prediction >= confidence_threshold`, returns `true` immediately.
     - Otherwise (`prediction < confidence_threshold`), checks the backup filter.

  ## Trade-offs

  - Guarantees zero false negatives (just like a standard Bloom filter)
  - Reduces backup filter utilization when positive items follow learnable patterns
  - Requires representative positive/negative training examples
  - Higher query latency than a standard filter due to feature extraction and inference

  ## Examples

      iex> training_data = %{
      ...>   positive: ["user_123", "user_456", "user_789"],
      ...>   negative: ["spam_000", "spam_111", "spam_222"]
      ...> }
      iex> filter =
      ...>   Bloomy.Learned.new(1000)
      ...>   |> Bloomy.Learned.train(training_data)
      ...>   |> Bloomy.Learned.add("user_123")
      iex> Bloomy.Learned.member?(filter, "user_123")
      true
  """

  @behaviour Bloomy.Behaviour

  import Nx.Defn

  alias Bloomy.{Hash, Standard}

  @type model :: %{
          weights: Nx.Tensor.t(),
          bias: Nx.Tensor.t(),
          feature_size: pos_integer()
        }

  @type t :: %__MODULE__{
          model: model(),
          backup_filter: Standard.t(),
          trained: boolean(),
          confidence_threshold: float(),
          items_count: non_neg_integer(),
          backend: atom() | {atom(), keyword()}
        }

  defstruct [
    :model,
    :backup_filter,
    :trained,
    :confidence_threshold,
    :items_count,
    :backend
  ]

  @feature_size 128
  @default_confidence_threshold 0.7

  @doc """
  Create a new learned bloom filter.

  ## Parameters

    * `capacity` - Expected number of items
    * `opts` - Keyword list of options:
      * `:false_positive_rate` - Desired false positive rate (default: 0.01)
      * `:confidence_threshold` - Model positive threshold in `(0, 1)` (default: 0.7)
      * `:feature_size` - Size of hashed n-gram feature vector (default: 128)
      * `:backend` - Nx backend to use (default: `Nx.default_backend()`)

  ## Returns

  A new `Bloomy.Learned` struct (untrained).

  ## Examples

      iex> filter = Bloomy.Learned.new(1000)
      iex> filter.trained
      false
  """
  @impl true
  def new(capacity, opts \\ []) when is_integer(capacity) and capacity > 0 do
    false_positive_rate = Keyword.get(opts, :false_positive_rate, 0.01)
    confidence_threshold = Keyword.get(opts, :confidence_threshold, @default_confidence_threshold)
    feature_size = Keyword.get(opts, :feature_size, @feature_size)
    backend = Keyword.get(opts, :backend, Nx.default_backend())

    unless is_float(confidence_threshold) and confidence_threshold > 0.0 and
             confidence_threshold < 1.0 do
      raise ArgumentError,
            "confidence_threshold must be a float between 0 and 1, got: #{inspect(confidence_threshold)}"
    end

    unless is_integer(feature_size) and feature_size > 0 do
      raise ArgumentError,
            "feature_size must be a positive integer, got: #{inspect(feature_size)}"
    end

    # Backup filter uses half the target FPR budget (remaining budget is for the model)
    backup_rate = max(false_positive_rate * 0.5, 1.0e-9)
    backup_filter = Standard.new(capacity, false_positive_rate: backup_rate, backend: backend)

    model = initialize_model(feature_size, backend)

    %__MODULE__{
      model: model,
      backup_filter: backup_filter,
      trained: false,
      confidence_threshold: confidence_threshold,
      items_count: 0,
      backend: backend
    }
  end

  @doc """
  Train the learned bloom filter's classifier on labeled data.

  ## Parameters

    * `filter` - The learned bloom filter struct
    * `training_data` - Map with non-empty `:positive` and `:negative` example lists
    * `opts` - Training options:
      * `:epochs` - Number of training epochs (default: 50)
      * `:learning_rate` - Learning rate (default: 0.1)

  ## Returns

  Updated filter with trained model.

  ## Examples

      iex> training_data = %{
      ...>   positive: ["item1", "item2", "item3"],
      ...>   negative: ["other1", "other2", "other3"]
      ...> }
      iex> filter = Bloomy.Learned.new(1000)
      iex> filter = Bloomy.Learned.train(filter, training_data)
      iex> filter.trained
      true
  """
  def train(%__MODULE__{} = filter, training_data, opts \\ []) do
    epochs = Keyword.get(opts, :epochs, 50)
    learning_rate = Keyword.get(opts, :learning_rate, 0.1)

    unless is_integer(epochs) and epochs > 0 do
      raise ArgumentError, "epochs must be a positive integer, got: #{inspect(epochs)}"
    end

    unless is_number(learning_rate) and learning_rate > 0 do
      raise ArgumentError, "learning_rate must be positive, got: #{inspect(learning_rate)}"
    end

    positive_items = Map.get(training_data, :positive, [])
    negative_items = Map.get(training_data, :negative, [])

    if positive_items == [] or negative_items == [] do
      raise ArgumentError, "Training data must include both positive and negative examples"
    end

    all_items = positive_items ++ negative_items
    all_features = Enum.map(all_items, &item_to_features(&1, filter.model.feature_size))

    all_labels =
      List.duplicate(1.0, length(positive_items)) ++ List.duplicate(0.0, length(negative_items))

    features_tensor =
      Nx.tensor(all_features, type: :f32) |> Nx.backend_transfer(filter.backend)

    labels_tensor =
      Nx.tensor(all_labels, type: :f32)
      |> Nx.reshape({length(all_labels), 1})
      |> Nx.backend_transfer(filter.backend)

    lr_tensor = Nx.tensor(learning_rate, type: :f32) |> Nx.backend_transfer(filter.backend)

    trained_model =
      train_model(filter.model, features_tensor, labels_tensor, epochs, lr_tensor)

    %{filter | model: trained_model, trained: true}
  end

  @doc """
  Add an item to the learned bloom filter.

  When untrained, adds the item to the backup filter. When trained, only inserts
  into the backup filter if the model's predicted probability is below
  `confidence_threshold` (items scoring at or above the threshold are already
  returned as `true` by the model, guaranteeing zero false negatives while saving
  backup filter capacity).

  ## Parameters

    * `filter` - The learned bloom filter struct
    * `item` - Item to add

  ## Returns

  Updated learned bloom filter struct.

  ## Examples

      iex> filter = Bloomy.Learned.new(1000)
      iex> filter = Bloomy.Learned.add(filter, "hello")
      iex> filter.items_count
      1
  """
  @impl true
  def add(%__MODULE__{trained: false} = filter, item) do
    backup_filter = Standard.add(filter.backup_filter, item)
    %{filter | backup_filter: backup_filter, items_count: filter.items_count + 1}
  end

  def add(%__MODULE__{trained: true} = filter, item) do
    score = score_item(filter, item)

    backup_filter =
      if score >= filter.confidence_threshold do
        filter.backup_filter
      else
        Standard.add(filter.backup_filter, item)
      end

    %{filter | backup_filter: backup_filter, items_count: filter.items_count + 1}
  end

  @doc """
  Add multiple items to the learned bloom filter in a vectorized batch.

  ## Parameters

    * `filter` - The learned bloom filter struct
    * `items` - List of items to add

  ## Returns

  Updated learned bloom filter struct.
  """
  def add_all(%__MODULE__{} = filter, []), do: filter

  def add_all(%__MODULE__{trained: false} = filter, items) when is_list(items) do
    backup_filter = Standard.add_all(filter.backup_filter, items)
    %{filter | backup_filter: backup_filter, items_count: filter.items_count + length(items)}
  end

  def add_all(%__MODULE__{trained: true} = filter, items) when is_list(items) do
    scores = score_items(filter, items)

    backup_items =
      Enum.zip(items, scores)
      |> Enum.reduce([], fn {item, score}, acc ->
        if score < filter.confidence_threshold, do: [item | acc], else: acc
      end)
      |> Enum.reverse()

    backup_filter = Standard.add_all(filter.backup_filter, backup_items)
    %{filter | backup_filter: backup_filter, items_count: filter.items_count + length(items)}
  end

  @doc """
  Check if an item might be in the learned bloom filter.

  Returns `true` immediately if the trained model predicts probability
  `>= confidence_threshold`, otherwise falls back to the backup Bloom filter.
  This guarantees zero false negatives for all added items.

  ## Parameters

    * `filter` - The learned bloom filter struct
    * `item` - Item to check

  ## Returns

  Boolean indicating possible membership.

  ## Examples

      iex> filter = Bloomy.Learned.new(1000)
      iex> filter = Bloomy.Learned.add(filter, "hello")
      iex> Bloomy.Learned.member?(filter, "hello")
      true
  """
  @impl true
  def member?(%__MODULE__{trained: false} = filter, item) do
    Standard.member?(filter.backup_filter, item)
  end

  def member?(%__MODULE__{trained: true} = filter, item) do
    score = score_item(filter, item)

    if score >= filter.confidence_threshold do
      true
    else
      Standard.member?(filter.backup_filter, item)
    end
  end

  @doc """
  Test multiple items for membership using a batched model forward pass
  and vectorized backup filter lookup.

  ## Parameters

    * `filter` - The learned bloom filter struct
    * `items` - List of items to test

  ## Returns

  Map with items as keys and boolean membership results as values.
  """
  def batch_member?(%__MODULE__{}, []), do: %{}

  def batch_member?(%__MODULE__{trained: false} = filter, items) when is_list(items) do
    Standard.batch_member?(filter.backup_filter, items)
  end

  def batch_member?(%__MODULE__{trained: true} = filter, items) when is_list(items) do
    scores = score_items(filter, items)

    {positive_map, uncertain} =
      Enum.zip(items, scores)
      |> Enum.reduce({%{}, []}, fn {item, score}, {pos_acc, unc_acc} ->
        if score >= filter.confidence_threshold do
          {Map.put(pos_acc, item, true), unc_acc}
        else
          {pos_acc, [item | unc_acc]}
        end
      end)

    backup_results = Standard.batch_member?(filter.backup_filter, Enum.reverse(uncertain))
    Map.merge(backup_results, positive_map)
  end

  @doc """
  Get information about the learned bloom filter.

  ## Parameters

    * `filter` - The learned bloom filter struct

  ## Returns

  Map with filter statistics.

  ## Examples

      iex> filter = Bloomy.Learned.new(1000)
      iex> info = Bloomy.Learned.info(filter)
      iex> info.type
      :learned
  """
  @impl true
  def info(%__MODULE__{} = filter) do
    backup_info = Standard.info(filter.backup_filter)

    %{
      type: :learned,
      trained: filter.trained,
      confidence_threshold: filter.confidence_threshold,
      items_count: filter.items_count,
      backup_filter: backup_info,
      model_feature_size: filter.model.feature_size,
      backend: filter.backend
    }
  end

  @doc """
  Clear the learned bloom filter.

  Clears the backup filter while retaining the trained model parameters.

  ## Parameters

    * `filter` - The learned bloom filter struct

  ## Returns

  Cleared learned bloom filter struct.
  """
  @impl true
  def clear(%__MODULE__{} = filter) do
    backup_filter = Standard.clear(filter.backup_filter)
    %{filter | backup_filter: backup_filter, items_count: 0}
  end

  # Private helper functions

  defp initialize_model(feature_size, backend) do
    seed = :erlang.phash2({System.system_time(:nanosecond), make_ref()})
    key = Nx.Random.key(seed)
    {weights, _new_key} = Nx.Random.normal(key, 0.0, 0.05, shape: {feature_size, 1}, type: :f32)
    bias = Nx.tensor([0.0], type: :f32)

    %{
      weights: Nx.backend_transfer(weights, backend),
      bias: Nx.backend_transfer(bias, backend),
      feature_size: feature_size
    }
  end

  defp score_item(filter, item) do
    features = item_to_features(item, filter.model.feature_size)

    features_tensor =
      Nx.tensor([features], type: :f32) |> Nx.backend_transfer(filter.backend)

    predict(features_tensor, filter.model.weights, filter.model.bias)
    |> Nx.squeeze()
    |> Nx.to_number()
  end

  defp score_items(filter, items) do
    features = Enum.map(items, &item_to_features(&1, filter.model.feature_size))

    features_tensor =
      Nx.tensor(features, type: :f32) |> Nx.backend_transfer(filter.backend)

    predict(features_tensor, filter.model.weights, filter.model.bias)
    |> Nx.to_flat_list()
  end

  # Feature hashing over byte 1-grams, 2-grams, 3-grams, and full binary
  # so the linear classifier can generalize across structured prefixes/patterns.
  defp item_to_features(item, feature_size) do
    binary = Hash.to_binary(item)
    len = byte_size(binary)

    counts = %{}
    counts = add_ngrams(binary, len, 1, feature_size, counts)
    counts = add_ngrams(binary, len, 2, feature_size, counts)
    counts = add_ngrams(binary, len, 3, feature_size, counts)
    counts = accumulate_feature(binary, feature_size, counts)

    norm =
      counts
      |> Map.values()
      |> Enum.reduce(0.0, fn v, acc -> acc + v * v end)
      |> :math.sqrt()

    scale = if norm > 0.0, do: 1.0 / norm, else: 1.0

    for i <- 0..(feature_size - 1) do
      Map.get(counts, i, 0.0) * scale
    end
  end

  defp add_ngrams(_binary, len, n, _feature_size, counts) when len < n, do: counts

  defp add_ngrams(binary, len, n, feature_size, counts) do
    Enum.reduce(0..(len - n), counts, fn offset, acc ->
      gram = binary_part(binary, offset, n)
      accumulate_feature(<<n, gram::binary>>, feature_size, acc)
    end)
  end

  defp accumulate_feature(token, feature_size, counts) do
    h1 = Hash.murmur3_hash(token)
    h2 = Hash.fnv1a_hash(token)
    bucket = rem(h1, feature_size)
    sign = if rem(h2, 2) == 0, do: 1.0, else: -1.0
    Map.update(counts, bucket, sign, &(&1 + sign))
  end

  defnp predict(features, weights, bias) do
    features
    |> Nx.dot(weights)
    |> Nx.add(bias)
    |> Nx.sigmoid()
  end

  defnp train_step(features, labels, weights, bias, learning_rate) do
    predictions = predict(features, weights, bias)
    errors = Nx.subtract(predictions, labels)
    n = Nx.axis_size(features, 0)

    weights_grad = Nx.dot(Nx.transpose(features), errors) |> Nx.divide(n)
    bias_grad = Nx.mean(errors)

    new_weights = Nx.subtract(weights, Nx.multiply(weights_grad, learning_rate))
    new_bias = Nx.subtract(bias, Nx.multiply(bias_grad, learning_rate))

    {new_weights, new_bias}
  end

  defp train_model(model, features, labels, epochs, learning_rate) do
    {weights, bias} =
      Enum.reduce(1..epochs, {model.weights, model.bias}, fn _epoch, {w, b} ->
        train_step(features, labels, w, b, learning_rate)
      end)

    %{model | weights: weights, bias: bias}
  end
end

# Implement the Bloomy.Protocol for Learned bloom filter
defimpl Bloomy.Protocol, for: Bloomy.Learned do
  def add(filter, item), do: Bloomy.Learned.add(filter, item)
  def member?(filter, item), do: Bloomy.Learned.member?(filter, item)
  def info(filter), do: Bloomy.Learned.info(filter)
  def clear(filter), do: Bloomy.Learned.clear(filter)
end
