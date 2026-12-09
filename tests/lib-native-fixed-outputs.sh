# shellcheck shell=bash
# Shared by the dev-shell evaluation tests (sourced, not run): evaluate a
# foreign system's flake outputs on this host, preparing on this host the
# fixed-output fetches that evaluation imports.
#
# Evaluating another system's dev shell is pure evaluation, except where the
# evaluation imports from a derivation: crane reads Cargo.toml/Cargo.lock out
# of a package's `src`, and fenix reads the Rust channel manifest. When that
# derivation is built for the foreign system, and builders are disabled
# (`--option builders ''`, so a test never dispatches work to another
# machine), Nix stops with "Cannot build '<drv>'", giving as its reason a
# platform mismatch, unless the output path is already in this host's
# store. Whether the test passed thus depended on what the store happened to
# hold.
#
# A fixed-output derivation's output path depends only on its name, its hash
# and its hash mode, never on the system that builds it, and Nix verifies the
# hash of whatever produces it. So the same path can be produced by this host's
# own pinned fetcher: `native_eval` runs an evaluation, and when it fails on
# such a foreign fixed-output derivation, `prepare_native_fixed_output` builds
# the identical output natively from the derivation's real metadata and the
# evaluation is retried in full. The evaluated derivations themselves are
# unchanged. Only two shapes qualify, each checked field by field:
#   - a GitHub archive source (nixpkgs `fetchFromGitHub` without submodules,
#     i.e. `fetchzip` of github.com/<owner>/<repo>/archive/<rev>.tar.gz, hash
#     mode recursive), rebuilt with this host's `fetchFromGitHub`;
#   - a Rust channel manifest (flat sha256 of
#     static.rust-lang.org/dist/[<date>/]channel-rust-*.toml), rebuilt with
#     this host's `fetchurl`.
# Anything else, a derivation that is still missing after it was prepared, and
# every other evaluation error, fails. Preparation is never a test outcome:
# success always requires the complete original evaluation to succeed.
#
# Callers set REPO (the flake), SCRATCH (a private scratch directory) and
# nix_args (which must disable builders), and source this file.
: "${REPO:?set REPO before sourcing lib-native-fixed-outputs.sh}"
: "${SCRATCH:?set SCRATCH before sourcing lib-native-fixed-outputs.sh}"
# shellcheck disable=SC2154 # nix_args is the caller's, as documented above
[ "${#nix_args[@]}" -gt 0 ] || { echo "lib-native-fixed-outputs.sh: set nix_args first" >&2; return 1; }

# Each preparation takes a RunQuota lease of one or two slots where the host
# has RunQuota and runs unchanged where it does not; the nix adapter lowers
# --cores to the grant (scripts/runquota-bridge.sh; RQ= turns it off).
bridge="$REPO/scripts/runquota-bridge.sh"
prepared_fixed_outputs=" "
# How Nix explains that it cannot build a derivation for another system: older
# releases say "required system or feature not available", Nix 2.34 says
# "platform mismatch" (followed by the required and current systems).
foreign_build_reason='Reason: (required system or feature not available|platform mismatch)'

# prepare_native_fixed_output <eval-error-file>
# Builds natively the foreign fixed-output derivation the failed evaluation
# could not build. Returns 1, after printing the error, when the failure is
# anything else.
prepare_native_fixed_output() {
  local err="$1" drv
  if ! grep -qE "$foreign_build_reason" "$err"; then
    cat "$err" >&2
    return 1
  fi
  drv="$(sed -n "s/.*error: Cannot build '\(\/nix\/store\/[^']*\.drv\)'.*/\1/p" "$err" | tail -1)"
  if [ -z "$drv" ]; then
    cat "$err" >&2
    return 1
  fi
  case "$prepared_fixed_outputs" in
    *" $drv "*)
      echo "FAIL: $drv is still unavailable after native preparation" >&2
      return 1
      ;;
  esac
  echo "Preparing fixed-output $drv on this host"
  nix derivation show "$drv" >"$SCRATCH/fixed-output.json" || return 1
  "$bridge" run --width 1:2 -- nix build "${nix_args[@]}" --max-jobs 1 --cores 2 --no-link --expr "
    let
      flake = builtins.getFlake \"$REPO\";
      pkgs = flake.inputs.nixpkgs.legacyPackages.\${builtins.currentSystem};
      metadata = builtins.fromJSON (builtins.readFile \"$SCRATCH/fixed-output.json\");
      derivations = if metadata ? derivations then metadata.derivations else metadata;
      drv = builtins.head (builtins.attrValues derivations);
      # A derivation with structured attributes keeps them apart from env.
      attrs = drv.structuredAttrs or drv.env;
      out = drv.env.out or drv.outputs.out.path;
      urls = if builtins.isList attrs.urls then attrs.urls else [ attrs.urls ];
      url = builtins.head urls;
      isGitHubArchive =
        (attrs.outputHashMode or \"\") == \"recursive\"
        && attrs ? owner && attrs ? repo && attrs ? rev
        && builtins.length urls == 1
        && url == \"https://github.com/\${attrs.owner}/\${attrs.repo}/archive/\${attrs.rev}.tar.gz\";
      isRustManifest =
        (attrs.outputHashMode or \"\") == \"flat\"
        && builtins.match \"channel-rust-.*[.]toml\" attrs.name != null
        && builtins.match \"https://static[.]rust-lang[.]org/dist/([0-9]{4}-[0-9]{2}-[0-9]{2}/)?channel-rust-[^ ]*[.]toml\" url != null;
      # An SRI hash names its algorithm; any other form needs outputHashAlgo.
      isSri = builtins.match \"sha256-.*\" (attrs.outputHash or \"\") != null;
      hashArgs = if isSri then { hash = attrs.outputHash; } else { sha256 = attrs.outputHash; };
      native =
        if isGitHubArchive then
          pkgs.fetchFromGitHub ({ inherit (attrs) name owner repo rev; } // hashArgs)
        else if isRustManifest then
          pkgs.fetchurl ({ inherit (attrs) name; inherit url; } // hashArgs)
        else
          throw \"$drv is neither a GitHub archive source nor a Rust channel manifest\";
    in
      assert builtins.length (builtins.attrValues derivations) == 1;
      assert (attrs.outputHash or \"\") != \"\"
        || throw \"$drv is not a fixed-output derivation\";
      assert isSri || (attrs.outputHashAlgo or \"\") == \"sha256\";
      assert out == native.outPath;
      native
  " || return 1
  prepared_fixed_outputs="$prepared_fixed_outputs$drv "
}

# native_eval <output-file> <error-file> <nix eval arguments...>
# Runs `nix eval <arguments>` until it succeeds, preparing each foreign
# fixed-output derivation it stops on. Returns 1 on any other failure, with
# the evaluation's error in <error-file>.
native_eval() {
  local out="$1" err="$2"
  shift 2
  while ! nix eval "$@" >"$out" 2>"$err"; do
    if ! grep -qE "$foreign_build_reason" "$err"; then
      return 1
    fi
    prepare_native_fixed_output "$err" || return 1
  done
}
