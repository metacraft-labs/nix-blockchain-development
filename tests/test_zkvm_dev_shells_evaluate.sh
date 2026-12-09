#!/usr/bin/env bash
# Exercise the real flake and pinned packages, without mocks, foreign machines,
# or package builds. The export matrix is explicit: Nexus on both Linux hosts;
# Jolt, zkMIPS, SP1 and RISC Zero on x86_64 Linux (their guest toolchains are
# x86_64 Linux archives); no zkVM shell on Darwin; no broken zkWasm shell.
#
# Every exported shell must evaluate to a derivation, and contain the actual
# SDK package from self'.packages. This catches both the missing self' argument
# and shells that silently drop the SDK. Unexpected exports also fail.
#
# Crane/fenix read rust-toolchain files from fixed-output source derivations
# during evaluation. Realize those exact sources with the host's native pinned
# fetcher first: fixed-output source paths/hashes are architecture independent,
# so this permits Linux evaluation on a Mac without executing a Linux builder.
# Output equality is asserted; the target shell and SDK derivation graphs stay
# unchanged, and the native fetch produces the same hash-verified source bytes.
# Fenix also imports fixed-output Rust channel manifests. An unavailable foreign
# manifest fetch is prepared natively from its real derivation metadata, then
# the entire original assertion is evaluated again (native_eval, in
# tests/lib-native-fixed-outputs.sh). Only flat, hash-pinned Rust channel
# fetches and GitHub archive sources qualify; repeated prerequisites and all
# other errors fail. Success always requires every original assertion and
# drvPath evaluation.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
nix_args=(--option builders '' --no-write-lock-file --impure)
# Defines `bridge` (scripts/runquota-bridge.sh: each source realisation takes a
# RunQuota lease of one or two slots where the host has RunQuota, and runs
# unchanged where it does not) and native_eval.
# shellcheck source=tests/lib-native-fixed-outputs.sh
source "$REPO/tests/lib-native-fixed-outputs.sh"

for name in jolt nexus zkm sp1 risc0; do
  echo "Realizing pinned $name source on this host"
  "$bridge" run --width 1:2 -- nix build "${nix_args[@]}" --max-jobs 1 --cores 2 --no-link --expr "
    let
      flake = builtins.getFlake \"$REPO\";
      source = flake.packages.x86_64-linux.\"$name\".src;
      pkgs = flake.inputs.nixpkgs.legacyPackages.\${builtins.currentSystem};
      nativeSource = pkgs.fetchFromGitHub ({
        inherit (source) owner repo rev;
        hash = source.outputHash;
      } // pkgs.lib.optionalAttrs (source ? fetchSubmodules) {
        inherit (source) fetchSubmodules;
      });
    in assert source.outPath == nativeSource.outPath; nativeSource
  "
done

for system in x86_64-linux aarch64-linux aarch64-darwin x86_64-darwin; do
  echo "Checking zkVM shells for $system"
  if ! native_eval "$SCRATCH/result" "$SCRATCH/eval-error" "${nix_args[@]}" --json --expr "
    let
      flake = builtins.getFlake \"$REPO\";
      shells = flake.devShells.\"$system\";
      packages = flake.packages.\"$system\";
      names = [ \"jolt\" \"nexus\" \"zkm\" \"zkwasm\" \"sp1\" \"risc0\" ];
      expected = {
        x86_64-linux = [ \"jolt\" \"nexus\" \"zkm\" \"sp1\" \"risc0\" ];
        aarch64-linux = [ \"nexus\" ];
        aarch64-darwin = [ ];
        x86_64-darwin = [ ];
      }.\"$system\";
    in builtins.map (name:
      assert builtins.hasAttr name shells == builtins.elem name expected;
      if builtins.elem name expected then
        assert builtins.elem packages.\${name} shells.\${name}.nativeBuildInputs;
        shells.\${name}.drvPath
      else null
    ) names
  "; then
    cat "$SCRATCH/eval-error" >&2
    exit 1
  fi
  cat "$SCRATCH/result"
done
echo "PASS: zkVM shell export, SDK inclusion and evaluation contract"
