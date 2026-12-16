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
    };

    crane.url = "github:ipetkov/crane";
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
        # Keep provider-owned inputs available to the composed flake modules.
        specialArgs.localInputs = inputs;
      }
      (
        { ... }:
        let
          inherit (inputs.nixpkgs) lib;
          # Use nix-devtools' public overlay so rust-bin has one shared owner.
          defaultOverlay = inputs.nix-devtools.overlays.default;
        in
        {
          systems = lib.systems.flakeExposed;
          imports = [
            inputs.treefmt-nix.flakeModule
            inputs.nix-devtools.flakeModule
          ];
          flake.overlays.default = defaultOverlay;

          perSystem =
            { system, ... }:
            let
              # Build checks and shells from one consistently extended package set.
              pkgs = inputs.nixpkgs.legacyPackages.${system}.extend inputs.self.overlays.default;
              rustToolchain = pkgs.rust-bin.stable.latest.default.override {
                extensions = [
                  "clippy"
                  "rust-src"
                  "rustfmt"
                ];
              };
              craneLib = (inputs.crane.mkLib pkgs).overrideToolchain rustToolchain;
              # Respect .gitignore while retaining all project files needed by Cargo.
              src = pkgs.projectSource { projectRoot = ./.; };
              commonArgs = {
                inherit src;
                pname = "tower-http-client";
                version = "0.6.1";
                strictDeps = true;
              };
              cargoArtifacts = craneLib.buildDepsOnly commonArgs;
              package = craneLib.buildPackage (commonArgs // { inherit cargoArtifacts; });
              # cargo-semver-checks 0.51 requires rustc >= 1.93; stay on the
              # oldest toolchain that satisfies it so its rustdoc format
              # stays within what the checker understands.
              semverToolchain = pkgs.rust-bin.stable."1.93.0".default;
              semverCheck = pkgs.writeNushellApplication {
                name = "check-cargo-semver";
                runtimeInputs = [
                  semverToolchain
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
              publishCheck = pkgs.writeNushellApplication {
                name = "check-cargo-publish";
                runtimeInputs = [
                  rustToolchain
                  # cargo publish --dry-run verifies the package by building it.
                  pkgs.stdenv.cc
                ];
                text = ''
                  def main [...args: string] {
                    ^cargo publish --workspace --dry-run --allow-dirty ...$args
                  }
                '';
              };
            in
            {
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
                    package = rustToolchain;
                  };
                  taplo.enable = true;
                };
              };
              packages = {
                default = package;
                check-cargo-semver = semverCheck;
                check-cargo-publish = publishCheck;
              };
              checks = {
                build = package;
                test = craneLib.cargoTest (
                  commonArgs
                  // {
                    inherit cargoArtifacts;
                    cargoTestExtraArgs = "--workspace --all-targets --all-features";
                  }
                );
                clippy = craneLib.cargoClippy (
                  commonArgs
                  // {
                    inherit cargoArtifacts;
                    cargoClippyExtraArgs = "--workspace --all-targets --all-features -- -D warnings";
                  }
                );
                doc = craneLib.cargoDoc (
                  commonArgs
                  // {
                    inherit cargoArtifacts;
                    cargoDocExtraArgs = "--workspace --all-features --no-deps";
                  }
                );
                audit = craneLib.cargoAudit {
                  inherit src;
                  advisory-db = inputs.rust-advisory-db;
                };
              };
              devShells.default = pkgs.mkShell {
                packages = [
                  rustToolchain
                  pkgs.cargo-audit
                  pkgs.cargo-nextest
                  pkgs.rust-analyzer
                ];
              };
            };
        }
      );
}
