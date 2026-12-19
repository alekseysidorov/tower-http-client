{
  description = "Tower middleware and utilities for HTTP clients.";

  inputs = {
    # Keep the compiler and Nix package set on the same stable channel.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    flake-parts.url = "github:hercules-ci/flake-parts";

    # Reuse the shared Rust overlay and project-source helper.
    nix-devtools = {
      url = "github:alekseysidorov/nix-devtools";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-parts.follows = "flake-parts";
      inputs.treefmt-nix.follows = "treefmt-nix";
      inputs.rust-advisory-db.follows = "rust-advisory-db";
    };

    rust-advisory-db = {
      url = "github:rustsec/advisory-db";
      flake = false;
    };
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs:
    inputs.flake-parts.lib.mkFlake
      {
        inherit inputs;
      }
      (
        { ... }:
        let
          inherit (inputs.nixpkgs) lib;
        in
        {
          systems = lib.systems.flakeExposed;
          imports = [
            inputs.treefmt-nix.flakeModule
            inputs.nix-devtools.flakeModule
          ];

          perSystem =
            { system, ... }:
            let
              # Extend this flake's package set locally; rust-bin is an implementation detail.
              pkgs = inputs.nixpkgs.legacyPackages.${system}.extend inputs.nix-devtools.overlays.default;

              # Keep the minimum compiler explicit while following the current stable channel.
              rustVersions = {
                msrv = "1.92.0";
                semver = "1.93.0";
                stable = "1.100.1";
              };

              # Checks use MSRV; development follows stable, and nightly covers docs.rs plus formatting.
              rustToolchains = {
                stable = pkgs.rust-bin.stable.${rustVersions.stable}.default.override {
                  extensions = [
                    "clippy"
                    "llvm-tools-preview"
                    "rust-src"
                    "rustfmt"
                  ];
                };
                msrv = pkgs.rust-bin.stable.${rustVersions.msrv}.default;
                semver = pkgs.rust-bin.stable.${rustVersions.semver}.default;
                nightly = (pkgs.rust-bin.selectLatestNightlyWith (toolchain: toolchain.default)).override {
                  extensions = [ "rustfmt" ];
                };
              };

              # Respect .gitignore while retaining all project files needed by Cargo.
              src = pkgs.projectSource { projectRoot = ./.; };

              # Reuse nix-devtools' vendoring and shared Crane artifacts for project checks.
              rustDev = pkgs.mkRustDevHelpers {
                inherit pkgs src;
                toolchain = rustToolchains.msrv;
              };

              # Keep the docs.rs-specific rustdoc configuration testable locally.
              rustDevNightly = pkgs.mkRustDevHelpers {
                inherit pkgs src;
                toolchain = rustToolchains.nightly;
              };
            in
            {
              packages = {
                # Reuse the shared dependency artifacts and vendored sources when building the crate.
                default = rustDev.craneLib.buildPackage {
                  inherit src;

                  strictDeps = true;
                  cargoVendorDir = rustDev.craneLib.vendorCargoDeps { inherit src; };
                  cargoArtifacts = rustDev.cargoArtifacts;
                };

                # Keep registry-backed release checks runnable on demand, outside the default flake checks.
                # Use the actual Cargo executable and preserve flags supplied to the wrapper.
                check-cargo-semver = pkgs.writeNushellApplication {
                  name = "check-cargo-semver";
                  runtimeInputs = [
                    # cargo-semver-checks 0.51 requires rustc >= 1.93; stay on the
                    # oldest toolchain that satisfies it so its rustdoc format
                    # stays within what the checker understands.
                    rustToolchains.semver
                    pkgs.cargo-semver-checks
                    # Building rustdoc for the crate links dependency build
                    # scripts, which needs a C compiler in PATH.
                    pkgs.stdenv.cc
                  ];
                  text = ''
                    def main [...args: string] {
                      # Remove rustdoc artifacts from previous toolchain/check runs.
                      ^cargo clean
                      ^cargo semver-checks --workspace ...$args
                    }
                  '';
                };
                # Validate packageability without releasing; --allow-dirty supports local iteration.
                check-cargo-publish = pkgs.writeNushellApplication {
                  name = "check-cargo-publish";
                  runtimeInputs = [
                    rustToolchains.stable
                    # cargo publish --dry-run verifies the package by building it.
                    pkgs.stdenv.cc
                  ];
                  text = ''
                    def main [...args: string] {
                      ^cargo publish --workspace --dry-run --allow-dirty ...$args
                    }
                  '';
                };
              };

              checks = {
                # Keep the default-feature and all-feature test surfaces independently visible in CI.
                test = rustDev.checks.nextest "--workspace --all-targets --no-default-features";
                test-all-features = rustDev.checks.nextest "--workspace --all-targets --all-features";

                clippy = rustDev.checks.clippy "--workspace --all-targets --all-features -- -D warnings";
                # Document this crate only; dependency docs are out of scope for the check.
                doc = rustDev.checks.doc "--workspace --all-features --no-deps";
                # docs.rs builds published crates with nightly rustdoc and sets
                # DOCS_RS=1 and --cfg docsrs itself. This check reproduces that
                # setup, so documentation failures surface here instead of on the
                # docs.rs page after a release.
                docs-rs = rustDevNightly.craneLib.cargoDoc {
                  inherit (rustDevNightly) cargoArtifacts;

                  inherit src;
                  cargoVendorDir = rustDevNightly.craneLib.vendorCargoDeps { inherit src; };
                  cargoDocExtraArgs = "--package tower-http-client --lib --all-features --offline --no-deps -Zrustdoc-scrape-examples";
                  env = {
                    DOCS_RS = "1";
                    # -Zrustdoc-map is a docs.rs runner flag and is rejected by current nightly rustdoc.
                    RUSTDOCFLAGS = "--cfg docsrs -Zunstable-options";
                  };
                };
                doctest = rustDev.checks.test "--doc --workspace --all-features";
                audit = rustDev.checks.audit "";
              };

              devShells.default = pkgs.mkShell {
                packages = [
                  rustToolchains.stable
                  pkgs.cargo-audit
                  pkgs.cargo-llvm-cov
                  pkgs.cargo-nextest
                ];
              };

              treefmt = {
                projectRootFile = "flake.nix";
                programs = {
                  nixfmt = {
                    enable = true;
                    # The Haskell nixfmt cannot be bootstrapped on riscv64.
                    package = pkgs.nixfmt-rs;
                  };
                  rustfmt = {
                    enable = true;
                    # Nightly is used only for rustfmt's unstable formatting options.
                    package = rustToolchains.nightly;
                  };
                  taplo.enable = true;
                };
              };

              # Install explicitly with nix run .#install-git-hooks.
              gitHooks = {
                # Reject format drift rather than rewriting the checkout during a commit.
                pre-commit = pkgs.writeNushellScript "pre-commit" ''
                  print "⚡️ Running pre-commit checks..."
                  nix fmt -- --fail-on-change
                '';
                # Run validation before pushing; the publish check below is deliberately a dry-run.
                pre-push = pkgs.writeNushellScript "pre-push" ''
                  print "⚡️ Running flake checks..."
                  nix flake check -L
                  print "⚡️ Running semver checks..."
                  nix run .#check-cargo-semver -L
                  print "⚡️ Running cargo publish compatibility checks..."
                  nix run .#check-cargo-publish -L
                '';
              };
            };
        }
      );
}
