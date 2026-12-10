# Rust borrow-checker errors, translated to Zig

Each file takes one borrow-checker error from the
[rustc error index](https://doc.rust-lang.org/error_codes/error-index.html) and writes its
example, and close variants, in Zig. Each case is one of:

- **bug**: the same mistake is a memory bug in Zig (dangling pointer, use after free).
  The line where it goes wrong is marked `//? E0xxx`, and zint should report it.
- **ok**: Rust rejects it, but it's legal and safe in Zig (no moves, aliasing `*T` is
  allowed). zint should stay silent.

`nll_false_positives.zig` holds safe code that Rust also rejects (NLL's known false
positives, which Polonius accepts). Those are all **ok** cases.

`python scripts/rust_scorecard.py` runs zint on these files and prints, per error code,
what zint caught, missed, and reported wrongly. Misses are expected: this is a
scorecard, not a test that must pass.
