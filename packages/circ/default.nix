{
  lib,
  rustPlatform,
  craneLib,
  fetchFromGitHub,
  pkg-config,
  zlib,
  gcc,
  openssl,
  cvc4,
  cbc,
  binutils,
  gnum4,
}:
let
  commonArgs = rec {
    pname = "circ";
    version = "0-unstable-2026-11-19";

    src = fetchFromGitHub {
      owner = "circify";
      repo = "circ";
      rev = "50f90c874de572b9939e8d98b02ccbf114864aea";
      hash = "sha256-zmVxYBGd8/hX0WXeszcff976X8o2WWp5ndX4Qacli6Y=";
    };

    # circ's crates set `#![deny(warnings)]`, so every lint a newer rustc adds
    # (e.g. mismatched_lifetime_syntaxes) fails the build. Lints are not
    # correctness checks for a packaged release: report them, do not fail.
    RUSTFLAGS = "--cap-lints warn";

    # gmp-mpfr-sys builds the bundled GMP 6.2 whose configure probes use K&R-style
    # C that GCC 15 (C23 by default) rejects, so no ABI is found ("could not find
    # a working compiler"). Build the C sources as C17. Drop once gmp-mpfr-sys
    # bundles a GMP that configures under C23.
    CFLAGS = "-std=gnu17";

    nativeBuildInputs = [
      rustPlatform.bindgenHook
      zlib
      gcc
      openssl
      cvc4
      (cbc.overrideAttrs (
        finalAttrs: previousAttrs: {
          configureFlags = [
            "-C"
            "--enable-static"
            "CXXFLAGS=-std=c++14"
          ];
        }
      ))
      binutils
      gnum4
    ];
  };

  cargoArtifacts = craneLib.buildDepsOnly commonArgs;
in
craneLib.buildPackage (
  commonArgs
  // rec {
    inherit cargoArtifacts;

    installPhase = ''
      runHook preInstall

      mkdir -p $out/bin
      mv target/release/examples/circ $out/bin

      runHook postInstall
    '';

    buildNoDefaultFeatures = true;
    buildFeatures = [
      "c"
      "zok"
      "datalog"
      "smt"
      "lp"
      "aby"
      "kahip"
      "kahypar"
      "r1cs"
      "poly"
      "spartan"
      "bellman"
    ];

    meta = with lib; {
      description = "Cir)cuit (C)ompiler. Compiling high-level languages to circuits for SMT, zero-knowledge proofs, and more";
      homepage = "https://github.com/circify/circ";
      license = with licenses; [
        asl20
        mit
      ];
      maintainers = with maintainers; [ ];
      platforms = with platforms; linux ++ darwin;
    };
  }
)
