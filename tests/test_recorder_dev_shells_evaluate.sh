#!/usr/bin/env bash
# The `miden`, `fuel` and `solana` dev shells are exported only where their SDK
# exists, and the `default` shell evaluates on Darwin.
#
# `shells/miden.nix`, `shells/fuel.nix` and `shells/solana.nix` list
# `self'.packages.miden`, `self'.packages.forc` and
# `self'.packages.cargo-build-sbf`. These packages are defined only on Linux
# (packages/all-packages.nix), yet the shells were exported on every system, so
# on a Mac they failed at evaluation with "attribute 'miden' missing" /
# "attribute 'forc' missing" / "attribute 'cargo-build-sbf' missing".
# codetracer-miden-recorder, codetracer-fuel-recorder and
# codetracer-solana-recorder take these shells through `inputsFrom`, so their
# own dev shells inherited the failure and their macOS CI legs could not start.
# `shells/all.nix` (the `default` shell) likewise listed the Linux-only
# `polkadot` packages unconditionally.
#
# The contract, the same one test_zkvm_dev_shells_evaluate.sh enforces for the
# zkVM shells: a shell is exported exactly where its SDK package is, so a
# consumer can ask `devShells.<system> ? miden` instead of discovering the gap
# at evaluation. Asserted for all four systems, whatever host this runs on:
#   1. `miden`, `fuel` and `solana` are exported on Linux and absent on Darwin.
#   2. The SDK package is present exactly where the shell is, so the two cannot
#      drift apart again.
#   3. On the Darwin systems, the recorder shells that are exported at all
#      (`move`, `polkavm`, `cairo`, `leo`, `circom-recorder`) evaluate to a
#      derivation, and so does `default` on aarch64-darwin. `default` is not
#      evaluated for x86_64-darwin: its Cardano packages (x86-only) import
#      haskell.nix derivations at evaluation time, which needs an Intel Darwin
#      builder. Linux shells are not evaluated: their crane/fenix packages
#      import from derivations, which needs a Linux builder (see
#      test_zkvm_dev_shells_evaluate.sh); builders are disabled here so the test
#      never dispatches work to another machine, and the export checks above
#      force only attribute names.
#
# Evaluating a Darwin shell on another host still imports from fixed-output
# derivations built for Darwin (crane reads circ's Cargo.lock out of its
# GitHub source, for one), which this host cannot build. Each evaluation
# therefore runs through native_eval (tests/lib-native-fixed-outputs.sh): it
# produces those exact, hash-verified outputs with this host's own fetcher and
# evaluates again, so the result no longer depends on whether this host's
# store already held them. Nothing else is prepared, and the evaluated
# derivations are unchanged.
#
#   bash tests/test_recorder_dev_shells_evaluate.sh
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
LOG="$SCRATCH/eval-error"
nix_args=(--no-write-lock-file --impure --option builders '')
# shellcheck source=tests/lib-native-fixed-outputs.sh
source "$REPO/tests/lib-native-fixed-outputs.sh"

for system in x86_64-linux aarch64-linux aarch64-darwin x86_64-darwin; do
  echo "Checking recorder shell exports for $system"
  case "$system" in
    *-linux) want=true ;;
    *) want=false ;;
  esac
  native_eval "$SCRATCH/result" "$LOG" "${nix_args[@]}" --json --expr "
    let
      flake = builtins.getFlake \"$REPO\";
      shells = flake.devShells.\"$system\";
      packages = flake.packages.\"$system\";
      sdk = { miden = \"miden\"; fuel = \"forc\"; solana = \"cargo-build-sbf\"; };
      want = $want;
      yn = b: if b then \"exported\" else \"absent\";
    in builtins.mapAttrs (shell: package:
      assert (builtins.hasAttr shell shells == want)
        || throw \"devShells.$system.\${shell} is \${yn (builtins.hasAttr shell shells)}, want \${yn want}\";
      assert (builtins.hasAttr package packages == want)
        || throw \"packages.$system.\${package} is \${yn (builtins.hasAttr package packages)}, want \${yn want}\";
      true
    ) sdk
  " || fail "$system: $(grep 'error: ' "$LOG" | tail -1 | sed 's/^ *//')"
done

for system in aarch64-darwin x86_64-darwin; do
  for shell in move polkavm cairo leo circom-recorder; do
    echo "Evaluating devShells.$system.$shell"
    native_eval "$SCRATCH/result" "$LOG" "${nix_args[@]}" --raw "$REPO#devShells.$system.$shell.drvPath" \
      || fail "devShells.$system.$shell does not evaluate: $(grep 'error: ' "$LOG" | tail -1 | sed 's/^ *//')"
  done
done
echo "Evaluating devShells.aarch64-darwin.default"
native_eval "$SCRATCH/result" "$LOG" "${nix_args[@]}" --raw "$REPO#devShells.aarch64-darwin.default.drvPath" \
  || fail "devShells.aarch64-darwin.default does not evaluate: $(grep 'error: ' "$LOG" | tail -1 | sed 's/^ *//')"
echo "PASS: recorder shells are exported where their SDK exists, and the Darwin ones evaluate"
