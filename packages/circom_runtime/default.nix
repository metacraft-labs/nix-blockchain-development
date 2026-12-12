{ pkgs }:
with pkgs;
buildNpmPackage rec {
  pname = "circom_runtime";
  version = "0.1.29";
  src = fetchFromGitHub {
    owner = "iden3";
    repo = "circom_runtime";
    rev = "v${version}";
    hash = "sha256-4y+wjNSsFYFRMMumtHKIugvBTvaaAqs80uLdp/Fh/PQ=";
  };

  npmDepsHash = "sha256-SozWLFVz/YwOhXZPaoF6EhzwrNG7Q/8VdzLkXNa2zxI=";

  nativeBuildInputs = with pkgs; [
    gtest
    nodejs
  ];

  buildInputs = with pkgs; [ ];

  meta = with lib; {
    homepage = "https://github.com/iden3/circom_runtime";
    platforms = with platforms; linux ++ darwin;
  };
}
