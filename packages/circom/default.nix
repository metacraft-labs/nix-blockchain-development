{
  stdenv,
  lib,
  darwin,
  rustPlatform,
  craneLib,
  fetchFromGitHub,
}:
let
  commonArgs = rec {
    pname = "circom";
    version = "2.3.0";

    buildInputs = [ ];
    nativeBuildInputs = [
      rustPlatform.bindgenHook
    ];

    src = fetchFromGitHub {
      owner = "iden3";
      repo = "circom";
      rev = "v${version}";
      hash = "sha256-ANYz4hmFvW56O6ZxKAU7GQ2Bsm1jRlikupj0MDYgvsM=";
    };
  };

  cargoArtifacts = craneLib.buildDepsOnly commonArgs;
in
craneLib.buildPackage (
  commonArgs
  // rec {
    inherit cargoArtifacts;

    doCheck = false;
  }
)
