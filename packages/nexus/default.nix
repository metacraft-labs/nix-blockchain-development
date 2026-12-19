{
  fenix,
  rustFromToolchainFile,
  craneLib,
  fetchFromGitHub,
  installSourceAndCargo,
  pkg-config,
  openssl,
  cmake,
  runtimeShell,
  ...
}:
let
  commonArgs = {
    pname = "Nexus-zkVM";
    version = "unstable-2025-03-11";

    nativeBuildInputs = [
      pkg-config
      openssl
      cmake
    ];

    # https://crane.dev/faq/no-cargo-lock.html
    cargoLock = ./Cargo.lock;

    src = fetchFromGitHub {
      owner = "nexus-xyz";
      repo = "nexus-zkvm";
      rev = "56ab8e5b953de45903ae9dfde498e8413a9c611b";
      hash = "sha256-d5M3U3FtOA/Vuq/nXujhAmo9GOH5QYgLN2/2JmegaY8=";
    };

    # The SDK's legacy dependency (nexus-core from nexus-zkvm `releases/0.2.4`)
    # pulls `jolt-core`, `common` and `tracer` from
    # https://github.com/nexus-xyz/jolt at rev 8292b49. That repository has
    # been deleted, and crane fetched git dependencies at evaluation time, so
    # the dead URL broke evaluation of the flake's whole `checks` set. The very
    # same commit (8292b493ae4645696634b44e7c1208d7c5db8314, "Bump arkworks
    # version.", 2024-12-03) is still served by the repository it was forked
    # from, https://github.com/a16z/jolt, so the content is identical.
    #
    # The URL is named in a git dependency's Cargo.toml, not in this
    # workspace, so it is redirected with a workspace-level `[patch]` section,
    # and Cargo.lock records the patched source (a16z/jolt).
    # https://doc.rust-lang.org/cargo/reference/overriding-dependencies.html#the-patch-section
    # It is a `postPatch` of the common arguments rather than a patched `src`
    # so that `src` stays the fixed-output source: crane's dummy source for
    # `buildDepsOnly` keeps Cargo.toml as is and runs this hook too, and
    # tests/test_zkvm_dev_shells_evaluate.sh realises `src` natively.
    postPatch = ''
      cat >> Cargo.toml <<'EOF'

      [patch."https://github.com/nexus-xyz/jolt"]
      jolt-core = { git = "https://github.com/a16z/jolt", rev = "8292b493ae4645696634b44e7c1208d7c5db8314" }
      common = { git = "https://github.com/a16z/jolt", rev = "8292b493ae4645696634b44e7c1208d7c5db8314" }
      tracer = { git = "https://github.com/a16z/jolt", rev = "8292b493ae4645696634b44e7c1208d7c5db8314" }
      EOF
    '';

    # Fetch every git dependency as a fixed-output derivation (nixpkgs
    # `fetchgit`, which fetches the locked rev directly) instead of crane's
    # default `builtins.fetchGit` at evaluation time. Two reasons:
    # - a16z/jolt serves 8292b49 only by hash (it sits on a deleted fork's
    #   branch, not on any a16z ref), and `builtins.fetchGit` looks for the rev
    #   on the advertised refs, so it cannot fetch it;
    # - a git dependency that vanishes (as nexus-xyz/jolt did) then fails only
    #   this package's build when it is not cached, not the evaluation of
    #   every check in the flake.
    # crane warns for each git source missing here, so all of them are listed.
    # Keys are the `source` strings of Cargo.lock.
    # https://crane.dev/API.html#cranelibvendorgitdeps
    outputHashes = {
      "git+https://github.com/a16z/jolt?rev=8292b493ae4645696634b44e7c1208d7c5db8314#8292b493ae4645696634b44e7c1208d7c5db8314" =
        "sha256-8ERE2YnXrnoWeWcFeF+1xR0xPXMBTysR6Xbwk5vardU=";
      "git+https://github.com/GregAC/rrs/#b23afc16b4e6a1fb5c4a73eb1e337e9400816507" =
        "sha256-yqU5vPkESHTJjEF0fhRL3RVPhsSfcMl8FSXRPTgLujI=";
      "git+https://github.com/nexus-xyz/nexus-zkvm?branch=releases/0.2.4#0b787f2e5c8a7f165f905a53f8de44f562d7bbb2" =
        "sha256-dOGHnJbW0w4/wPuTtwdN1j/s4OFTzQcai7Vp4HFC58k=";
      "git+https://github.com/privacy-scaling-explorations/halo2curves.git?rev=8e4cb9f0c66c864e8ca25da07f50ae95f664a5b7#8e4cb9f0c66c864e8ca25da07f50ae95f664a5b7" =
        "sha256-YZXmi6qPDOmw5gj87f9rKtwNmggvocctXU1U6sw8kqw=";
      "git+https://github.com/privacy-scaling-explorations/halo2curves?tag=0.3.2#9f5c50810bbefe779ee5cf1d852b2fe85dc35d5e" =
        "sha256-Z/IAp+agQnP2C0uQlOmLN1sYXxTBw3VPu1ujo44xbe4=";
      "git+https://github.com/privacy-scaling-explorations/halo2.git?tag=v2023_04_20#be955686f86eb618f55d2320c0e042485b313d22" =
        "sha256-0PD3BGT48p3FPo/QobNsW6p80LsqrE+lxBi9UWMtNrk=";
      "git+https://github.com/starkware-libs/stwo?rev=a194fad#a194fad63ea75d93e5fe5a4ef50029dccadc51c1" =
        "sha256-lew5SNCSrgGzeltT4+QjAvYmwHj0sFpyRr4DHvUFavY=";
    };
  };

  rust-toolchain =
    let
      toolchain = {
        dir = commonArgs.src;
        sha256 = "sha256-J0fzDFBqvXT2dqbDdQ71yt2/IKTq4YvQs6QCSkmSdKY=";
      };
    in
    fenix.combine [
      (rustFromToolchainFile toolchain)
      (fenix.targets.riscv32i-unknown-none-elf.fromToolchainFile toolchain)
    ];
  crane = craneLib.overrideToolchain rust-toolchain;
  cargoArtifacts = crane.buildDepsOnly commonArgs;
in
crane.buildPackage (
  commonArgs
  // (installSourceAndCargo rust-toolchain)
  // rec {
    inherit cargoArtifacts;

    # `cargo nexus host` creates a host crate depending on `nexus-sdk` and a
    # guest crate depending on `nexus-rt`, both fetched from the nexus-zkvm
    # git repository. Point them at the sources this package installs
    # (`$out/sdk`, `$out/runtime`) instead, so the CLI and the crates it sets
    # up are the same revision. A patch rather than a sed script, so that an
    # upstream change to host.rs fails the build instead of being skipped.
    patches = [ ./cargo-nexus-host-local-sources.patch ];

    postPatch = commonArgs.postPatch + ''
      substituteInPlace cli/src/command/host.rs --subst-var out
    '';

    # crane's default `cargoExtraArgs` is `--locked`, which builds only the
    # workspace default members, and those leave out `cli` (package
    # `cargo-nexus`). Keep `--locked` and select `cargo-nexus`, so the install
    # phase links bin/cargo-nexus beside the source tree and the toolchain.
    cargoExtraArgs = "--locked -p cargo-nexus";

    # `checks.<system>.nexus` is this package, so the install check is the
    # flake check: bin/cargo-nexus must run, and `cargo nexus host` must
    # create crates that resolve against the installed sources. It runs
    # offline, on the vendored dependencies of the build. Cargo resolves
    # vendored git sources only from a lock file, so the `cargo` that
    # cargo-nexus runs (it honours $CARGO) gives the new host crate this
    # package's Cargo.lock before the first `cargo add`. Online, `cargo nexus
    # host` needs no lock file.
    doInstallCheck = true;
    installCheckPhase = ''
      runHook preInstallCheck

      "$out/bin/cargo-nexus" --help

      demo="$TMPDIR/cargo-nexus-host-check"
      cat > "$TMPDIR/cargo" <<EOF
      #!${runtimeShell}
      if [ "\$1" = add ] && [ "\$PWD" = "$demo" ] && [ ! -e Cargo.lock ]; then
        install -m 644 "$out/Cargo.lock" Cargo.lock
      fi
      exec "$out/bin/cargo" "\$@"
      EOF
      chmod +x "$TMPDIR/cargo"
      CARGO="$TMPDIR/cargo" CARGO_NET_OFFLINE=true \
        "$out/bin/cargo-nexus" nexus host "$demo"
      for crate in "sdk:$demo" "runtime:$demo/src/guest"; do
        dir="''${crate#*:}"
        "$out/bin/cargo" metadata --offline --format-version 1 \
          --manifest-path "$dir/Cargo.toml" > "$TMPDIR/metadata.json"
        if ! grep -qF "\"manifest_path\":\"$out/''${crate%%:*}/Cargo.toml\"" "$TMPDIR/metadata.json"; then
          echo "$dir does not depend on $out/''${crate%%:*}:" >&2
          cat "$dir/Cargo.toml" >&2
          exit 1
        fi
      done

      runHook postInstallCheck
    '';

    doCheck = false;
  }
)
