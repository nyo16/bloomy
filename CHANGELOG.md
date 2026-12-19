# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] - 2026-12-19

### Changed
- Upgraded required dependency `nx` from `~> 0.10.0` to `~> 1.1` and optional `exla` from `~> 0.10.0` to `~> 1.1`
- Removed unused optional `scholar` dependency and dead `Bloomy.Stats` module
- Vectorized `add_all/2` and `batch_member?/2` across all four filter types (`Standard`, `Counting`, `Scalable`, `Learned`)
- Updated `Bloomy.Hash.to_binary/1` to use type-tagged binary encoding to eliminate cross-type hash collisions and support arbitrary-precision integers
- Updated `Bloomy.Counting.union/2` to use saturating counter addition instead of `Nx.max` to preserve deletion semantics
- Updated `Bloomy.Scalable` to use Almeida et al. error tightening (`P_0 = P * (1 - r)`) and exact combined false positive rate calculation
- Updated `Bloomy.Learned` to follow Kraska et al. semantics (zero false negatives) with L2-normalized hashed byte n-gram features and `Nx.Defn` training/inference
- Updated `Bloomy.Standard.union/2` to estimate `items_count` from fill ratio and reported accurate `:u8` tensor `memory_bytes` across `info/1` and `Params.summary/1`

### Added
- Serialization support for `Bloomy.Learned` filters (`to_binary/2`, `from_binary/2`, `save/3`, `load/2`)
- `Bloomy.Hash.hash_batch/3` and `Bloomy.BitArray.batch_all_set?/2` for vectorized batch operations
- GitHub Actions CI/CD workflow with multi-OTP/Elixir matrix, Credo, Dialyzer, coverage ratchet, Hex/deps audit, ExDoc check, and tag-gated Hex publishing via the `hex` environment
- Expanded test suite (144 tests including 100 doctests, EXLA backend tests, and serialization error/security tests)

### Fixed
- **Nx 1.x compatibility**: Fixed `:s32` integer overflow errors in `Bloomy.Hash` and `Bloomy.Counting`
- **Security**: Hardened `Bloomy.Serialization.from_binary/2` with `:erlang.binary_to_term(..., [:safe])`, pinned size checks, guarded `:zlib.uncompress/1`, and tensor byte-length validation
- Fixed `Bloomy.Serialization.to_binary/2` compression for `Scalable` filters by packing slice tensors into top-level `tensor_data`
- Fixed `Bloomy.Learned.member?/2` crashing on `{1, 1}` tensor conversion to number
- Fixed `Bloomy.Counting.remove/2` blindly decrementing non-members and missing `Nx.backend_transfer/2` calls
- Fixed `Bloomy.Operations.from_list/2` crashing on empty lists, dropping options, and `compatible?/2` ignoring `counter_width`
- Fixed `Bloomy.Operations.batch_member?/2` failing on `Scalable` and `Learned` filters
- Fixed `Bloomy.Hash.double_hash/4` when `h2` is a multiple of `m`, and added 32-bit masking in MurmurHash3 rotations
- Fixed Elixir 1.21 compiler warnings, `README.md` license (`Apache-2.0`) and EXLA compiler docs, `examples/comprehensive_test.exs` syntax errors, and `benchmarks/serialization.exs` file setup

## [0.1.0] - 2025-11-16

### Added

#### Core Features
- **Standard Bloom Filter**: Classic space-efficient probabilistic set membership testing
- **Counting Bloom Filter**: Supports element deletion using counters (8/16/32-bit)
- **Scalable Bloom Filter**: Automatically grows capacity to maintain target false positive rate
- **Learned Bloom Filter**: ML-enhanced filtering with neural network for lower false positives

#### Performance
- Nx tensor-based operations for vectorized computing
- EXLA backend support for GPU/CPU acceleration (2-50x performance boost)
- Optimized batch operations for bulk processing
- Double hashing technique for efficient hash generation

#### Operations
- `add/2` and `add_all/2` for adding items
- `member?/2` for membership testing
- `remove/2` for deletion (counting filters only)
- `union/2` and `union_all/1` for merging filters
- `intersect_all/1` for filter intersection
- `batch_member?/2` for bulk membership testing
- `from_list/2` for creating filters from lists
- `jaccard_similarity/2` for similarity calculation
- `clear/1` for resetting filters

#### Persistence
- Binary serialization with `to_binary/2` and `from_binary/2`
- File I/O with `save/3` and `load/2`
- Optional compression support for reduced storage

#### Monitoring
- `info/1` returns comprehensive statistics:
  - Filter type, capacity, and size
  - Item count and fill ratio
  - Target and actual false positive rates
  - Backend information
  - Bits per item ratio

#### Testing & Quality
- Comprehensive test suite with 9 tests covering all filter types
- Standard bloom filter tests (create, add, batch ops, union, clear, from_list)
- Counting bloom filter deletion tests
- Scalable bloom filter auto-scaling tests
- Serialization tests

#### Documentation
- Extensive README with usage examples for all filter types
- API documentation with examples
- Performance comparison guidelines
- EXLA backend setup instructions
- Real-world use case examples

### Fixed
- **Critical**: Nx tensor backend mismatch in `BitArray` operations causing silent failures
  - Added `Nx.backend_transfer/2` calls in `set/2`, `all_set?/2`, and `get/2` functions
  - Ensures indices tensors match bit array backend before operations
  - Fixes issue where items couldn't be found after being added
- Fixed 5 compiler warnings:
  - Multi-clause function with default values (`train/3`)
  - Unused variables in `jaccard_similarity/2`
  - Dead code in `check_compatibility/1`
  - Unused alias in scalable filter module

### Dependencies
- **Required**: `nx ~> 0.10.0` - Numerical computing library
- **Optional**: `exla ~> 0.10.0` - Accelerated Linear Algebra (recommended for performance)
- **Optional**: `scholar ~> 0.4.0` - Machine learning (required for learned filters)
- **Development**: `ex_doc ~> 0.34` - Documentation generation
- **Development**: `benchee ~> 1.3` - Benchmarking

### Technical Details
- Elixir: ~> 1.18
- License: Apache 2.0
- Hash functions: MurmurHash3 + FNV-1a with double hashing
- Storage: Nx tensors (`:u8` for bits, `:u8/:u16/:u32` for counters)
- Optimal parameter calculation using bloom filter mathematics

[Unreleased]: https://github.com/nyo16/bloomy/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/nyo16/bloomy/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/nyo16/bloomy/releases/tag/v0.1.0
