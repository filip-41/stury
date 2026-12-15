{
  description = "stury — fast multi-format query, conversion, schema, and lossless editing CLI (jq, SQL, JSONPath)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      makefileLines = nixpkgs.lib.splitString "\n" (builtins.readFile ./Makefile);
      versionMatches = builtins.filter (m: m != null) (
        builtins.map
          (line: builtins.match "STURY_VERSION[[:space:]]*\\?=[[:space:]]*([0-9]+\\.[0-9]+\\.[0-9]+)[[:space:]]*" line)
          makefileLines
      );
      version =
        if versionMatches != [ ] then
          builtins.head (builtins.head versionMatches)
        else
          throw "flake.nix: could not parse STURY_VERSION from Makefile";
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system nixpkgs.legacyPackages.${system});

      # Builds stury from source using Odin (requires Odin dev-2026-12-bf8d7f893 on LLVM 22).
      # Override `odin` via `stury.override { odin = myOdin; }` if your nixpkgs channel
      # ships an older Odin release.
      mkStury = pkgs: { odin ? pkgs.odin }:
        let
          linkerFlags =
            if pkgs.stdenv.isDarwin then
              "-Wl,-dead_strip_dylibs -Wl,-dead_strip -Wl,-no_exported_symbols"
            else
              "-Wl,--as-needed -Wl,--gc-sections";
        in
        pkgs.stdenv.mkDerivation {
          pname = "stury";
          inherit version;

          src = pkgs.lib.cleanSource ./.;

          nativeBuildInputs =
            [ odin ]
            ++ pkgs.lib.optionals pkgs.stdenv.isDarwin [ pkgs.darwin.cctools ];

          dontConfigure = true;

          buildPhase = ''
            runHook preBuild
            mkdir -p build
            odin build src/cli \
              -collection:stury=src \
              -out:build/stury \
              -o:speed \
              -define:STURY_VERSION=${version} \
              -strict-style \
              -warnings-as-errors \
              -extra-linker-flags:"${linkerFlags}"
            ${pkgs.lib.optionalString pkgs.stdenv.isDarwin "strip -x build/stury"}
            runHook postBuild
          '';

          installPhase = ''
            runHook preInstall
            install -Dm755 build/stury "$out/bin/stury"
            install -Dm644 docs/stury.1 "$out/share/man/man1/stury.1"
            install -Dm644 LICENSE "$out/share/licenses/stury/LICENSE"
            install -Dm644 THIRD_PARTY_NOTICES "$out/share/licenses/stury/THIRD_PARTY_NOTICES"
            install -d \
              "$out/share/bash-completion/completions" \
              "$out/share/zsh/site-functions" \
              "$out/share/fish/vendor_completions.d"
            "$out/bin/stury" completions bash > "$out/share/bash-completion/completions/stury"
            "$out/bin/stury" completions zsh > "$out/share/zsh/site-functions/_stury"
            "$out/bin/stury" completions fish > "$out/share/fish/vendor_completions.d/stury.fish"
            runHook postInstall
          '';

          doInstallCheck = true;
          installCheckPhase = ''
            runHook preInstallCheck
            test "$("$out/bin/stury" --version)" = "stury-${version}"
            test "$(printf '{"a":2}' | "$out/bin/stury" '.a')" = "2"
            runHook postInstallCheck
          '';

          meta = with pkgs.lib; {
            description = "Query, schema, and lossless edit tool for 15+ formats (jq, SQL, JSONPath)";
            homepage = "https://github.com/filip-41/stury";
            changelog = "https://github.com/filip-41/stury/blob/v${version}/CHANGELOG.md";
            license = licenses.mit;
            mainProgram = "stury";
            platforms = systems;
          };
        };
    in
    {
      packages = forAllSystems (_system: pkgs:
        let
          stury = pkgs.callPackage (mkStury pkgs) { };
        in
        {
          inherit stury;
          default = stury;
        }
      );

      apps = forAllSystems (system: _pkgs: {
        stury = {
          type = "app";
          program = "${self.packages.${system}.stury}/bin/stury";
        };
        default = self.apps.${system}.stury;
      });

      devShells = forAllSystems (_system: pkgs:
        let
          llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages;
        in
        {
          default = pkgs.mkShell {
            packages = [
              pkgs.odin
              llvmPkgs.llvm
              llvmPkgs.lld
              pkgs.gnumake
              pkgs.python3
              pkgs.uv
              pkgs.jq
              pkgs.git
            ];
          };
        }
      );

      overlays.default = final: prev: {
        stury = self.packages.${prev.stdenv.hostPlatform.system}.stury;
      };
    };
}
