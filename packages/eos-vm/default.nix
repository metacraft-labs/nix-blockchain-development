{
  clangStdenv,
  nodejs,
  fetchgit,
  pkgs,
  lib,
}:
clangStdenv.mkDerivation rec {
  name = "eos-vm";
  version = "0-unstable-2026-12-18";
  buildInputs = with pkgs; [
    llvm
    curl.dev
    gmp.dev
    openssl.dev
    libusb1.dev
    bzip2.dev
    (boost.override {
      enableShared = false;
      enabledStatic = true;
    })
  ];
  nativeBuildInputs = with pkgs; [
    pkg-config
    cmake
    clang
    git
    python3
  ];

  src = fetchgit {
    url = "https://github.com/AntelopeIO/eos-vm";
    rev = "7d075e705d1d5e20e88d8ac5cd3e32a0b2e70563";
    sha256 = "sha256-HVpdi5gj8jHB/sctCf7HAaMZ7FKL3ufmdDOgw9fPKrI=";
  };
}
