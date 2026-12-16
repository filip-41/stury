{
  description = "stury — fast multi-format query, conversion, schema, and lossless editing CLI (jq, SQL, JSONPath)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    odin-src = {
      url = "github:odin-lang/Odin/bf8d7f8930418a4dffa2c93ef05a3a5fa37869c6";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, odin-src }:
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

      odinCommit = "bf8d7f8930418a4dffa2c93ef05a3a5fa37869c6";
      odinShortCommit = builtins.substring 0 9 odinCommit;

      llvmPkgsOf = pkgs:
        pkgs.llvmPackages_22
          or (throw "flake.nix: nixpkgs must provide llvmPackages_22 (LLVM 22 is required for Odin ${odinShortCommit} and stury)");

      # Pinned Odin (dev-2026-12 commit bf8d7f893) built from source against nixpkgs LLVM 22,
      # matching .github/actions/setup-odin/action.yml instead of relying on pkgs.odin.
      mkOdin = pkgs:
        let
          llvmPkgs = llvmPkgsOf pkgs;
          isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
        in
        llvmPkgs.stdenv.mkDerivation {
          pname = "odin";
          version = "dev-2026-12-${odinShortCommit}";
          src = odin-src;

          nativeBuildInputs = [
            pkgs.makeWrapper
            llvmPkgs.llvm.dev
          ];

          buildInputs = [
            llvmPkgs.libllvm
          ] ++ pkgs.lib.optionals isDarwin [
            pkgs.libiconv
          ];

          dontConfigure = true;

          buildPhase = ''
            runHook preBuild
            llvm_config="${pkgs.lib.getDev llvmPkgs.llvm}/bin/llvm-config"
            cppflags="-DODIN_VERSION_RAW=\"dev-2026-12\" -DGIT_SHA=\"${odinShortCommit}\""
            cxxflags="-std=c++14 -Wno-switch -Wno-macro-redefined -Wno-unused-value $($llvm_config --cxxflags --ldflags)"
            ldflags="-pthread -lm -L${pkgs.lib.getLib llvmPkgs.libllvm}/lib -Wl,-rpath,${pkgs.lib.getLib llvmPkgs.libllvm}/lib"
            ${if isDarwin then ''
              ldflags="$ldflags -liconv -ldl -lLLVM"
            '' else ''
              ldflags="$ldflags -lstdc++ -ldl $($llvm_config --libs core native passes arm aarch64 x86 webassembly riscv --system-libs --libfiles)"
            ''}
            "$CXX" src/main.cpp src/libtommath.cpp $cppflags $cxxflags -O3 $ldflags -o odin
            runHook postBuild
          '';

          installPhase = ''
            runHook preInstall
            mkdir -p "$out/libexec/odin" "$out/bin"
            install -Dm755 odin "$out/libexec/odin/odin"
            cp -R base core vendor shared "$out/libexec/odin/"
            makeWrapper "$out/libexec/odin/odin" "$out/bin/odin" \
              --set-default ODIN_ROOT "$out/libexec/odin" \
              --suffix PATH : "${pkgs.lib.makeBinPath [ llvmPkgs.clang llvmPkgs.lld ]}"
            runHook postInstall
          '';

          meta = with pkgs.lib; {
            description = "The Odin programming language (pinned commit ${odinShortCommit} on LLVM 22)";
            homepage = "https://odin-lang.org/";
            license = licenses.zlib;
            mainProgram = "odin";
            platforms = systems;
          };
        };

      # Builds stury from source using the pinned Odin compiler on LLVM 22.
      # Override `odin` via `stury.override { odin = myOdin; }` to supply another build.
      mkStury = pkgs: { odin ? mkOdin pkgs }:
        let
          llvmPkgs = llvmPkgsOf pkgs;
          isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
          linkerFlags =
            if isDarwin then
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
            ++ pkgs.lib.optionals (!isDarwin) [ llvmPkgs.lld ]
            ++ pkgs.lib.optionals isDarwin [ pkgs.darwin.cctools ];

          dontConfigure = true;

          buildPhase = ''
            runHook preBuild
            mkdir -p build
            odin build src/cli \
              -collection:stury=src \
              -out:build/stury \
              -o:speed \
              -source-code-locations:none \
              -define:STURY_VERSION=${version} \
              -strict-style \
              -warnings-as-errors \
              ${pkgs.lib.optionalString (!isDarwin) "-linker:lld"} \
              -extra-linker-flags:"${linkerFlags}"
            ${pkgs.lib.optionalString isDarwin "strip -x build/stury"}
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
          odin = mkOdin pkgs;
          stury = pkgs.callPackage (mkStury pkgs) { inherit odin; };
        in
        {
          inherit stury odin;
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
          llvmPkgs = llvmPkgsOf pkgs;
          odin = mkOdin pkgs;
        in
        {
          default = pkgs.mkShell {
            packages = [
              odin
              llvmPkgs.llvm
              llvmPkgs.lld
              llvmPkgs.clang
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
